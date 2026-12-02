#!/usr/bin/env python3
"""Automated validation of an Agora-Project site and its WebDAV plugin.

Run by scripts/agora-upgrade.sh (``test`` command) against a staging copy
or production. Python standard library only (runs on the bare host).

Checks, with an existing account of the site:
  1. login through Agora's form;
  2. upload of a small file in the root folder of the file module, with a
     mail notification to the test account only, then the mail is checked
     in the web container's log (msmtp / mail-guard lines);
  3. deletion of that file;
  4. WebDAV: authentication, then the listing of each folder is compared
     with the file tree shown by Agora (folders and files, names).
--quick runs 1 and 4 only (no write).

The password is read from the AGORA_TEST_PASSWORD environment variable.
Exit status: 0 when every check passed.
"""

import argparse
import html
import html.parser
import http.cookiejar
import os
import re
import socket
import ssl
import subprocess
import sys
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
import uuid
import xml.etree.ElementTree as ET
from base64 import b64encode

UA = "plug-and-host-agora-test/1"


class Failure(Exception):
    pass


# --- HTTP ---------------------------------------------------------------------

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class LoopbackCookiePolicy(http.cookiejar.DefaultCookiePolicy):
    """Send "secure" cookies over plain HTTP to the loopback staging copy
    (Agora marks its session cookie secure; browsers do the same for
    localhost)."""

    def return_ok_secure(self, cookie, request):
        host = urllib.parse.urlparse(request.get_full_url()).hostname
        return host in ("127.0.0.1", "localhost", "::1") or super().return_ok_secure(cookie, request)


class Client:
    """Cookie-keeping HTTP client; redirects are followed manually."""

    def __init__(self, base, insecure=False):
        self.base = base.rstrip("/")
        self.origin = self.base
        ctx = ssl.create_default_context()
        if insecure:
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
        self.jar = http.cookiejar.CookieJar(policy=LoopbackCookiePolicy())
        self.opener = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(self.jar),
            urllib.request.HTTPSHandler(context=ctx),
            NoRedirect,
        )

    def url(self, path):
        return path if path.startswith("http") else f"{self.base}/{path.lstrip('/')}"

    def request(self, path, data=None, headers=None, method=None, follow=True):
        url = self.url(path)
        for _ in range(10):
            hdrs = {"User-Agent": UA}
            if data is not None:
                hdrs["Origin"] = self.origin
            hdrs.update(headers or {})
            req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
            try:
                resp = self.opener.open(req, timeout=120)
                return resp.status, resp.headers, resp.read()
            except urllib.error.HTTPError as err:
                if follow and err.code in (301, 302, 303, 307) and err.headers.get("Location"):
                    url = urllib.parse.urljoin(url, err.headers["Location"])
                    data, method = None, None
                    continue
                return err.code, err.headers, err.read()
        raise Failure(f"too many redirects from {path}")

    def get(self, path):
        status, _, body = self.request(path)
        if status != 200:
            raise Failure(f"GET {path}: HTTP {status}")
        return body.decode("utf-8", "replace")

    def post_form(self, path, fields, files=()):
        """multipart/form-data POST. fields: list of (name, value)."""
        boundary = uuid.uuid4().hex
        parts = []
        for name, value in fields:
            parts.append(
                f'--{boundary}\r\nContent-Disposition: form-data; name="{name}"\r\n\r\n'.encode()
                + str(value).encode() + b"\r\n")
        for name, filename, content in files:
            parts.append(
                f'--{boundary}\r\nContent-Disposition: form-data; name="{name}"; '
                f'filename="{filename}"\r\nContent-Type: application/octet-stream\r\n\r\n'.encode()
                + content + b"\r\n")
        body = b"".join(parts) + f"--{boundary}--\r\n".encode()
        status, _, resp = self.request(
            path, data=body,
            headers={"Content-Type": f"multipart/form-data; boundary={boundary}"})
        if status != 200:
            raise Failure(f"POST {path}: HTTP {status}")
        return resp.decode("utf-8", "replace")


# --- HTML ---------------------------------------------------------------------

class FormParser(html.parser.HTMLParser):
    """Fields of one form (by id): inputs, selects, textareas."""

    def __init__(self, form_id):
        super().__init__(convert_charrefs=True)
        self.form_id = form_id
        self.inside = False
        self.action = None
        self.fields = []          # dicts: name, type, value, checked
        self._select = None
        self._textarea = None

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if tag == "form":
            self.inside = a.get("id") == self.form_id
            if self.inside:
                self.action = a.get("action")
            return
        if not self.inside:
            return
        if tag == "input" and a.get("name"):
            self.fields.append({"name": a["name"], "type": (a.get("type") or "text").lower(),
                                "value": a.get("value") or "", "checked": "checked" in a})
        elif tag == "select" and a.get("name"):
            self._select = {"name": a["name"], "type": "select", "value": None, "first": None}
            self.fields.append(self._select)
        elif tag == "option" and self._select is not None:
            val = a.get("value", "")
            if self._select["first"] is None:
                self._select["first"] = val
            if "selected" in a:
                self._select["value"] = val
        elif tag == "textarea" and a.get("name"):
            self._textarea = {"name": a["name"], "type": "textarea", "value": ""}
            self.fields.append(self._textarea)

    def handle_endtag(self, tag):
        if tag == "form":
            self.inside = False
        elif tag == "select" and self._select is not None:
            if self._select["value"] is None:
                self._select["value"] = self._select["first"] or ""
            self._select = None
        elif tag == "textarea":
            self._textarea = None

    def handle_data(self, data):
        if self._textarea is not None:
            self._textarea["value"] += data


def parse_form(page, form_id):
    p = FormParser(form_id)
    p.feed(page)
    if p.action is None:
        raise Failure(f"form #{form_id} not found")
    return p


TYPEID_RE = re.compile(r"\b(fileFolder|file)-(\d+)\b")
VOID_TAGS = {"area", "base", "br", "col", "embed", "hr", "img", "input", "link",
             "meta", "source", "track", "wbr"}


class ListingParser(html.parser.HTMLParser):
    """Folders and files shown by Agora's file module (one folder page).

    Each object is an element of class "objContainer"; its type and id
    ("fileFolder-N" / "file-N") come from the first attribute of the
    container or its descendants that holds one (data-typeid in v26,
    data-urlEdit / onclick in v24). Its name is the text of its
    "objLabel" element (Agora may shorten it with "...")."""

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.objects = {}         # "fileFolder-N" / "file-N" -> label
        self._depth = 0
        self._container = None    # [depth, typeId, label]
        self._label_depth = 0

    def handle_starttag(self, tag, attrs):
        if tag in VOID_TAGS:
            self._scan(attrs)
            return
        self._depth += 1
        classes = (dict(attrs).get("class") or "").split()
        if "objContainer" in classes and self._container is None:
            self._container = [self._depth, None, ""]
        self._scan(attrs)
        if self._container and "objLabel" in classes and not self._label_depth:
            self._label_depth = self._depth

    def _scan(self, attrs):
        if self._container and self._container[1] is None:
            for _, value in attrs:
                m = TYPEID_RE.search(value or "")
                if m:
                    self._container[1] = m.group(0)
                    break

    def handle_startendtag(self, tag, attrs):
        self._scan(attrs)

    def handle_endtag(self, tag):
        if tag in VOID_TAGS:
            return
        if self._label_depth == self._depth:
            self._label_depth = 0
        if self._container and self._container[0] == self._depth:
            _, tid, label = self._container
            if tid:
                self.objects[tid] = label
            self._container = None
        self._depth -= 1

    def handle_data(self, data):
        if self._label_depth and self._container:
            self._container[2] += data


def agora_listing(client, folder_id):
    page = client.get(f"index.php?ctrl=file&typeId=fileFolder-{folder_id}")
    p = ListingParser()
    p.feed(page)
    folders, files = {}, {}
    for tid, label in p.objects.items():
        kind, oid = tid.split("-")
        label = " ".join(label.split())
        if kind == "fileFolder":
            if int(oid) != folder_id:
                folders[int(oid)] = label
        else:
            files[int(oid)] = label
    return folders, files


# --- Names --------------------------------------------------------------------

def norm(name):
    """Comparison key: Agora's labels drop accents (names are often stored
    decomposed, NFD) and some punctuation, WebDAV keeps the exact name.
    Keep letters and digits only, without accents, case-folded."""
    name = unicodedata.normalize("NFKD", name)
    name = "".join(c for c in name if not unicodedata.combining(c))
    return re.sub(r"[\W_]+", "", name.casefold())


def name_keys(name):
    """Keys of a WebDAV name: itself, and without the " (n)" suffix the
    plugin adds to siblings whose names collide."""
    keys = {norm(name)}
    base = re.sub(r" \(\d+\)(\.[^.]*)?$", r"\1", name)
    keys.add(norm(base))
    return keys


def label_matches(label, names):
    """An Agora label (maybe shortened with '...') matches one of the raw
    WebDAV names."""
    label = html.unescape(label).strip()
    key = norm(label)
    keys = set().union(*(name_keys(n) for n in names)) if names else set()
    if label.endswith(("...", "…")):
        return any(k.startswith(key) for k in keys)
    return key in keys


# --- WebDAV -------------------------------------------------------------------

def propfind(client, auth, path):
    status, _, body = client.request(
        path, method="PROPFIND", data=b"",
        headers={"Depth": "1", "Authorization": auth, "Content-Type": "application/xml"},
        follow=False)
    if status != 207:
        raise Failure(f"WebDAV PROPFIND {urllib.parse.unquote(path)}: HTTP {status}")
    ns = {"d": "DAV:"}
    root = ET.fromstring(body)
    base = urllib.parse.unquote(urllib.parse.urlparse(client.url(path)).path).rstrip("/")
    dirs, files = [], []
    for resp in root.findall("d:response", ns):
        href = urllib.parse.unquote(resp.find("d:href", ns).text).rstrip("/")
        if href == base:
            continue
        name = href.rsplit("/", 1)[-1]
        is_dir = resp.find(".//d:resourcetype/d:collection", ns) is not None
        (dirs if is_dir else files).append(name)
    return dirs, files


# --- Checks -------------------------------------------------------------------

def check_login(client, user, password):
    client.get("index.php")
    page = client.request("index.php", data=urllib.parse.urlencode({
        "connectLogin": user, "connectPassword": password}).encode(),
        headers={"Content-Type": "application/x-www-form-urlencoded"})[2].decode("utf-8", "replace")
    if 'name="connectPassword"' in page:
        raise Failure("login refused (the login form is shown again)")
    page = client.get("index.php?ctrl=file")
    if 'name="connectPassword"' in page:
        raise Failure("not logged in on the file module")
    if "introuvable" in page or "not found" in page.lower() and "pageContent" not in page:
        raise Failure("the file module shows an error page")
    folders, files = agora_listing(client, 1)
    if not folders and not files:
        raise Failure("the root folder of the file module is empty or not parsed")
    return folders, files


def check_upload_delete(client, user_id, mail, mail_log_cmd):
    name = f"plug-and-host-test-{time.strftime('%Y%m%d-%H%M%S')}.txt"
    content = f"plug-and-host upgrade test file {uuid.uuid4()}\n".encode()
    since = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(time.time() - 5))

    form_page = client.get("index.php?ctrl=file&action=AddEditFiles&typeId=file&_idContainer=1")
    form = parse_form(form_page, "mainForm")
    names = {f["name"] for f in form.fields}
    for required in ("addFileSimple", "notifMail", "notifMailUsers[]", "formToken"):
        if required not in names:
            raise Failure(f"upload form: field {required} missing (Agora changed its form)")
    if str(user_id) not in {f["value"] for f in form.fields if f["name"] == "notifMailUsers[]"}:
        raise Failure(f"upload form: the test account (id {user_id}) is not a notification recipient choice")

    fields = []
    for f in form.fields:
        n, t = f["name"], f["type"]
        if n in ("addFileSimple", "addFileMultiple", "addFileVersion", "notifMail",
                 "notifMailSelect", "notifMailUsers[]", "notifMailAddFiles", "uploadForm"):
            continue
        if t in ("checkbox", "radio"):
            if f["checked"]:
                fields.append((n, f["value"]))
        elif t in ("submit", "button", "file", "image", "reset"):
            continue
        else:
            fields.append((n, f["value"]))
    # Notify the test account only: an explicit recipient list, otherwise
    # Agora notifies every user who can see the folder.
    fields += [("uploadForm", "uploadSimple"), ("notifMail", "1"),
               ("notifMailSelect", "1"), ("notifMailUsers[]", str(user_id))]
    action = form.action or "index.php"
    if "action=" not in action:
        action = "index.php?ctrl=file&action=AddEditFiles&typeId=file&_idContainer=1"
    client.post_form(action, fields, files=[("addFileSimple", name, content)])

    _, files = agora_listing(client, 1)
    ids = [fid for fid, label in files.items() if label_matches(label, [name])]
    if len(ids) != 1:
        raise Failure(f"uploaded file {name} not found in the root folder")
    file_id = ids[0]
    print(f"  upload: {name} -> file-{file_id}")

    # Content must come back unchanged.
    status, _, body = client.request(f"index.php?ctrl=file&action=FileDownload&typeId=file-{file_id}")
    if status != 200 or body != content:
        raise Failure(f"download of file-{file_id}: HTTP {status}, content {'differs' if status == 200 else 'missing'}")

    try:
        mail_ok = check_mail(mail_log_cmd, since, mail) if mail_log_cmd else None
    finally:
        delete_file(client, file_id)
    _, files = agora_listing(client, 1)
    if file_id in files:
        raise Failure(f"file-{file_id} still listed after deletion")
    print(f"  delete: file-{file_id} removed")
    return mail_ok


def delete_file(client, file_id):
    page = client.get(f"index.php?ctrl=file&typeId=fileFolder-1")
    # Use the delete link Agora renders (it may carry a CSRF token).
    m = re.search(r"index\.php\?ctrl=object(?:&amp;|&)action=delete(?:&amp;|&)typeId=file-%d\b[^'\"]*" % file_id, page)
    url = html.unescape(m.group(0)) if m else f"index.php?ctrl=object&action=delete&typeId=file-{file_id}"
    client.request(url)


def check_mail(cmd, since, mail):
    """Look for the notification in the web container's log."""
    deadline = time.time() + 60
    while True:
        proc = subprocess.run(cmd.format(since=since), shell=True, capture_output=True, text=True)
        out = proc.stdout + proc.stderr
        dropped = [l for l in out.splitlines() if "mail-guard:" in l and "dropped" in l]
        if dropped:
            raise Failure("a notification was addressed to other users (dropped by mail-guard): "
                          + dropped[0].split("allowed:", 1)[-1].strip())
        sent = [l for l in out.splitlines()
                if "msmtp" in l and mail.lower() in l.lower() and "exitcode=EX_OK" in l]
        if sent:
            print(f"  mail: notification sent to {mail}")
            return True
        failed = [l for l in out.splitlines()
                  if ("msmtp" in l and "exitcode=" in l) or l.startswith("msmtp:")]
        if failed:
            raise Failure("notification mail not sent: " + failed[-1][-200:])
        if time.time() > deadline:
            raise Failure("no notification mail in the container log after 60 s")
        time.sleep(3)


def check_webdav(client, user, password, max_folders):
    auth = "Basic " + b64encode(f"{user}:{password}".encode()).decode()
    root = "webdav/index.php/"
    status, _, _ = client.request(root, method="PROPFIND", headers={"Depth": "0"}, follow=False)
    if status != 401:
        raise Failure(f"WebDAV without credentials: HTTP {status} (expected 401)")
    spaces, _ = propfind(client, auth, root)
    if not spaces:
        raise Failure("WebDAV: no space listed for the test account")
    print(f"  webdav: {len(spaces)} space(s): {', '.join(spaces)}")
    return auth, spaces


def compare_tree(client, auth, space, max_folders):
    """Breadth-first walk of the current space's tree, Agora vs WebDAV."""
    queue = [(1, f"webdav/index.php/{urllib.parse.quote(space)}/")]
    checked = 0
    errors = []
    while queue and checked < max_folders:
        folder_id, dav_path = queue.pop(0)
        a_folders, a_files = agora_listing(client, folder_id)
        d_dirs, d_files = propfind(client, auth, dav_path)
        where = urllib.parse.unquote(dav_path.split("index.php", 1)[1])
        if len(a_folders) != len(d_dirs):
            errors.append(f"{where}: {len(a_folders)} folders in Agora, {len(d_dirs)} in WebDAV")
        if len(a_files) != len(d_files):
            errors.append(f"{where}: {len(a_files)} files in Agora, {len(d_files)} in WebDAV")
        for label in a_folders.values():
            if not label_matches(label, d_dirs):
                errors.append(f"{where}: folder '{label}' missing in WebDAV")
        for label in a_files.values():
            if not label_matches(label, d_files):
                errors.append(f"{where}: file '{label}' missing in WebDAV")
        # Map Agora sub-folders to their WebDAV names to go down.
        for fid, label in sorted(a_folders.items()):
            match = [n for n in d_dirs if label_matches(label, [n])]
            if len(match) == 1:
                queue.append((fid, dav_path + urllib.parse.quote(match[0]) + "/"))
        checked += 1
    return checked, errors


def check_dav_download(client, auth, space):
    """Download the first file found in WebDAV and check it is not empty."""
    queue = [f"webdav/index.php/{urllib.parse.quote(space)}/"]
    for _ in range(200):
        if not queue:
            break
        path = queue.pop(0)
        dirs, files = propfind(client, auth, path)
        if files:
            fpath = path + urllib.parse.quote(files[0])
            status, _, body = client.request(fpath, headers={"Authorization": auth}, follow=False)
            if status != 200:
                raise Failure(f"WebDAV GET {urllib.parse.unquote(fpath)}: HTTP {status}")
            print(f"  webdav: downloaded {files[0]} ({len(body)} bytes)")
            return
        queue += [path + urllib.parse.quote(d) + "/" for d in dirs]
    raise Failure(f"WebDAV: no file found in '{space}' to download")


def check_nextcloud(client, auth, user, spaces):
    """Nextcloud-style access (e.g. MobileSheets): status.php and
    remote.php/dav/files/<login>/, with the site root or webdav/ as server
    address; same spaces as index.php, ETag and oc:fileid on each entry."""
    for server in ("", "webdav/"):
        status, _, body = client.request(f"{server}status.php", follow=False)
        if status != 200 or b'"installed"' not in body:
            raise Failure(f"{server}status.php: HTTP {status}")
        path = f"{server}remote.php/dav/files/{urllib.parse.quote(user)}/"
        dirs, _ = propfind(client, auth, path)
        if sorted(dirs) != sorted(spaces):
            raise Failure(f"{path}: spaces {dirs} instead of {spaces}")
        # The properties MobileSheets requests (captured 2026-12-02), plus
        # oc:fileid (not part of allprop).
        query = (b'<?xml version="1.0"?><d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">'
                 b'<d:prop><d:getlastmodified/><d:getcontentlength/><d:getcontenttype/><d:getetag/>'
                 b'<d:resourcetype/><oc:permissions/><oc:fileid/></d:prop></d:propfind>')
        status, _, body = client.request(path, method="PROPFIND", data=query, follow=False, headers={
            "Depth": "1", "Authorization": auth, "Content-Type": "application/xml"})
        if status != 207:
            raise Failure(f"{path}: HTTP {status} for the Nextcloud properties")
        root = ET.fromstring(body)
        ns = {"d": "DAV:", "oc": "http://owncloud.org/ns"}
        for resp in root.findall("d:response", ns):
            href = resp.find("d:href", ns).text
            ok = [p.find("d:prop", ns) for p in resp.findall("d:propstat", ns)
                  if "200" in (p.findtext("d:status", "", ns))]
            found = lambda tag: any(x is not None and x.find(tag, ns) is not None for x in ok)
            # MobileSheets shows nothing when an entry lacks one of these.
            needed = ["d:getetag", "oc:fileid", "d:getlastmodified", "oc:permissions"]
            if found("d:resourcetype/d:collection"):
                needed.append("d:getcontenttype")
            missing = [t for t in needed if not found(t)]
            if missing:
                raise Failure(f"{href}: {', '.join(missing)} missing")
        other = f"{server}remote.php/dav/files/someone-else/"
        status, _, _ = client.request(other, method="PROPFIND", data=b"", follow=False,
                                      headers={"Depth": "0", "Authorization": auth})
        if status != 404:
            raise Failure(f"{other}: HTTP {status} (expected 404)")
        print(f"  nextcloud: {path} OK ({len(dirs)} spaces, properties of Nextcloud clients)")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--url", required=True, help="site base URL")
    ap.add_argument("--user", required=True, help="Agora login of the test account")
    ap.add_argument("--user-id", type=int, help="its ap_user._id (notification recipient)")
    ap.add_argument("--user-mail", help="its mail address (notification check)")
    ap.add_argument("--site", default="", help="label for messages")
    ap.add_argument("--mail-log-cmd", help="command printing the web container log; {since} is replaced")
    ap.add_argument("--max-folders", type=int, default=60, help="folders compared (default 60)")
    ap.add_argument("--quick", action="store_true", help="login + WebDAV only, no write")
    ap.add_argument("--insecure", action="store_true", help="do not verify TLS certificates")
    ap.add_argument("--resolve", metavar="IP",
                    help="connect to IP instead of the URL's host (Host and SNI unchanged)")
    args = ap.parse_args()
    if args.resolve:
        target = urllib.parse.urlparse(args.url).hostname
        create = socket.create_connection

        def create_connection(address, *a, **kw):
            host, port = address
            return create((args.resolve if host == target else host, port), *a, **kw)
        socket.create_connection = create_connection
    password = os.environ.get("AGORA_TEST_PASSWORD")
    if not password:
        ap.error("AGORA_TEST_PASSWORD is not set")

    client = Client(args.url, args.insecure)
    results = []

    def step(label, fn, *a):
        print(f"- {label}")
        try:
            value = fn(*a)
            results.append((label, True, ""))
            return value
        except (Failure, urllib.error.URLError, OSError, ET.ParseError) as err:
            print(f"  FAILED: {err}")
            results.append((label, False, str(err)))
            return None

    if step("login", check_login, client, args.user, password) is not None:
        if not args.quick:
            if args.user_id is None or not args.user_mail:
                results.append(("upload", False, "--user-id and --user-mail are required"))
            else:
                step("upload + mail notification + delete", check_upload_delete,
                     client, args.user_id, args.user_mail, args.mail_log_cmd)
    found = step("webdav login", check_webdav, client, args.user, password, args.max_folders)
    if found:
        auth, spaces = found
        # Agora shows the current space; WebDAV lists all of them. Compare
        # the space Agora opened (single-space accounts: the only one).
        def compare():
            errors = []
            for space in spaces:
                c, e = compare_tree(client, auth, space, args.max_folders)
                if not e:
                    print(f"  tree: '{space}' matches Agora ({c} folders compared)")
                    return space
                errors = e
            raise Failure("; ".join(errors[:10]) + (f" (+{len(errors) - 10})" if len(errors) > 10 else ""))
        space = step("webdav listing vs Agora tree", compare)
        step("webdav download", check_dav_download, client, auth, space or spaces[0])
        step("nextcloud-style access (remote.php)", check_nextcloud, client, auth, args.user, spaces)

    print()
    failed = [r for r in results if not r[1]]
    for label, ok, msg in results:
        print(f"{'PASS' if ok else 'FAIL'}  {label}{'' if ok else ': ' + msg}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
