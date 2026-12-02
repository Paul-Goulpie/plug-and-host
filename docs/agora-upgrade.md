# Agora-Project upgrades

Agora-Project has no packaged releases: every upstream commit on
[xech/agora-project](https://github.com/xech/agora-project) `master` is a
version (`app/VERSION.txt`, also stored in the database as
`ap_agora.version_agora`). Agora migrates its own database on the first
request served by newer code (`app/Common/DbUpdate.php`).

Our sites also run the WebDAV plugin
([agora-project-webdav](https://github.com/Paul-Goulpie/agora-project-webdav),
in `webdav/` of the web root), which reads Agora's database directly and can
break when Agora changes.

`scripts/agora-upgrade.sh` replaces the `make upgrade` of the old VPS
(clone, swap, no test, no way back) with: test on a copy, acknowledge,
switch, check, roll back automatically if needed.

## Workflow

```
daily timer ──► check --notify ──► mail "Agora X available" (once per version)
                                       │
you, on the Pi:  stage <site> ─────────┘  copy of the site with version X,
                                           automated tests (pass / fail)
                 [look at the copy: SSH tunnel]
                 promote <site>   ◄── the acknowledgement
                     backup code + database, switch, test production,
                     automatic rollback on failure
                 rollback <site>  ◄── later, if something is wrong
```

```sh
pi$ sudo /opt/plug-and-host/scripts/agora-upgrade.sh status
pi$ sudo /opt/plug-and-host/scripts/agora-upgrade.sh stage agora1
ws$ ssh -L 8091:127.0.0.1:8091 192.168.1.50     # then http://localhost:8091/
pi$ sudo /opt/plug-and-host/scripts/agora-upgrade.sh promote agora1
pi$ sudo /opt/plug-and-host/scripts/agora-upgrade.sh clean agora1
```

Staging ports: 8091 for the first site of `AGORA_SITES`, 8092 for the next.

## Staging copy (`stage`)

- Code: upstream `AGORA_REF` (or `--ref`) and the plugin `AGORA_WEBDAV_REF`
  (or `--webdav-ref`), exported with `git archive` (no `.git` in the web
  root). Mirrors in `${DATA_DIR}/agora-upgrade/mirror/`.
- `DATAS`: copied with `cp --reflink`: on btrfs (our SD card) the 5.7 GB
  of agora1 cost no space and take seconds.
- Database: dumped from production (`--single-transaction`) into a separate
  MariaDB container. `config.inc.php` is copied unchanged, so the staging
  database uses the same name, user and password.
- Compose project `plug-and-host-staging-<site>`
  (`compose/agora-staging.yaml`), Apache on `127.0.0.1:<port>` only.
- Mail: the copy holds real member addresses. `mail-guard` (image
  `images/common/`) relays a message only when **all** its recipients are
  the test account, and drops the others (logged
  `mail-guard: message dropped`). Agora's own SMTP setting is cleared in
  the copy so that everything goes through it.

## Automated tests (`test`, `scripts/agora-test.py`)

With the account `<SITE>_TEST_AGORA_USER` / `_PASSWORD` (`.env`):

1. login through Agora's form;
2. upload of a small text file in the root folder of the file module, with
   a mail notification **to the test account only** (explicit recipient: by
   default Agora notifies everyone who can see the folder), download and
   comparison of the content, mail checked in the container log (msmtp
   `exitcode=EX_OK` for the test address, and no `mail-guard` drop: a drop
   means Agora tried to notify someone else);
3. deletion of the file;
4. WebDAV: 401 without credentials, login, then for the first 60 folders
   (`--max-folders`) of the space, the WebDAV listing is compared with the
   folders and files Agora shows (count and names; Agora shortens long
   names and drops accents, the comparison allows for both); one file is
   downloaded.

5. Nextcloud-style access (MobileSheets and other Nextcloud clients):
   `status.php` and `remote.php/dav/files/<login>/` answer from the site
   root (Apache aliases of the image, `images/agora-project/webdav-nextcloud.conf`)
   and from `webdav/`, list the same spaces, and refuse another login in the
   URL (404). The PROPFIND is the one MobileSheets sends; every entry must
   have `getetag`, `getlastmodified`, `oc:permissions`, `oc:fileid`, and
   folders `getcontenttype` (MobileSheets lists nothing otherwise).

`--quick`: 1, 4 and 5 only, nothing written. Works against Agora 24.11 and 26.11
(both HTML layouts).

`test <site> --target prod` runs it against production through the real
URL. On a workstation copy, set `AGORA_PROD_RESOLVE=127.0.0.1` and
`AGORA_TEST_INSECURE=yes` so that "production" is the local stack.

## Switch (`promote`)

Refused unless the last staging test passed (`--force` overrides), asks
for `yes` (`--yes` for scripts). Then:

1. stop the site container (about a minute of 502 for visitors);
2. dump the database to `${DATA_DIR}/agora-upgrade/<site>/backups/<stamp>/db.sql.gz`;
3. new web root = the tested staging code; `DATAS` is **moved** from the
   old web root (same file system, instant, nothing lost since staging);
   the old web root goes to the backup directory;
4. start (`compose up`: the container is recreated if its image changed),
   first request (Agora migrates the database), full test of
   production (`--quick` without the upload);
5. failure: automatic `rollback` (`--no-rollback` to keep the new version
   for diagnosis).

## Rollback (`rollback <site> [stamp]`)

Puts back the code and the database of a backup (default: the latest).
Changes made on the site since the promote are lost (the database dump is
restored; the database just before the rollback is kept as
`db-before-rollback.sql.gz`). The rejected code tree is kept in
`www-failed-<stamp>`, to delete by hand.

## Daily check (`check --notify`)

`plug-and-host-agora-check.timer` (07:00, random delay 30 min) compares the
deployed versions with upstream and mails `AGORA_UPDATE_NOTIFY_EMAIL`
through the mail relay of `AGORA_UPDATE_NOTIFY_VIA`, once per new version
(`/var/lib/plug-and-host/agora-notified-version`; `check --notify --force`
mails again). The mail lists the changelog entries since the oldest
deployed version. With `AGORA_UPDATE_AUTO_STAGE=yes`, the outdated sites
are staged and tested first and the mail gives the results.

## When an upgrade breaks the WebDAV plugin

The staging test fails on step 4. Fix the plugin in its repository, push,
and `stage` again (or test a branch first: `stage <site> --webdav-ref
<branch>`, `AGORA_WEBDAV_REPO=/path/to/clone` for an unpushed one). Note
the compatible Agora version in the plugin's README.

Example, 2026-12-01 (Agora 24.11.1 → 26.11.3): the plugin connected
without `db_host` (broken since the move to Docker, `db` is another
container) and loaded `app/Common/MdlObjectMisc.php` and
`MdlUser::passwordSha1()`, both removed in Agora 25/26. Fixed in
agora-project-webdav `79adde5`. The same staging also showed that Agora 26
needs PHP `intl` (file module) and `mysqldump` (backup before DbUpdate),
added to the image.
