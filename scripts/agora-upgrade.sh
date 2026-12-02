#!/usr/bin/env bash
# shellcheck disable=SC2016  # sh -c snippets expand $VARS inside the containers
# Test an Agora-Project upgrade on a disposable copy of a site, then apply
# it on explicit acknowledgement, with automatic rollback.
#
# Usage: sudo scripts/agora-upgrade.sh <command> [options]
#
#   check [--notify] [--force]
#         Compare the deployed versions with the latest upstream release.
#         --notify mails AGORA_UPDATE_NOTIFY_EMAIL once per new version
#         (--force: mail again); with AGORA_UPDATE_AUTO_STAGE=yes the new
#         version is also staged and tested first, results in the mail.
#   stage <site> [--ref REF] [--webdav-ref REF] [--no-test]
#         Build the staging copy of <site>: upstream code at REF (default
#         AGORA_REF) + WebDAV plugin, a copy of DATAS (btrfs reflink: no
#         extra space) and of the database, on http://127.0.0.1:<port>.
#         Agora migrates the copied database on the first request. Then
#         runs `test`.
#   test <site> [--target staging|prod] [--quick]
#         Automated validation (scripts/agora-test.py): login, upload with
#         mail notification to the test account, deletion, WebDAV listing
#         compared with Agora's file tree. --quick: login + WebDAV only.
#   promote <site> [--yes] [--force] [--no-rollback] [--quick]
#         The acknowledgement: put the tested staging code in production.
#         Refused unless the last staging test passed (--force overrides).
#         Backs up the code and the database, swaps the code (DATAS is
#         moved, not copied), lets Agora migrate the database, then tests
#         production and rolls back automatically on failure.
#   rollback <site> [backup]
#         Restore the code and the database saved by a promote (default:
#         the latest). Changes made on the site since are lost.
#   status    Versions deployed, staged and available.
#   clean <site>   Stop and delete the staging copy.
#
# Configuration (.env): AGORA_SITES, AGORA_REPO, AGORA_REF,
# AGORA_WEBDAV_REPO, AGORA_WEBDAV_REF, AGORA_UPDATE_NOTIFY_EMAIL,
# AGORA_UPDATE_NOTIFY_VIA, AGORA_UPDATE_AUTO_STAGE, <SITE>_TEST_AGORA_USER,
# <SITE>_TEST_AGORA_PASSWORD. Work files: ${DATA_DIR}/agora-upgrade.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib/common.sh
source "$(dirname "$0")/lib/common.sh"

load_env
require_cmd docker git tar python3 gzip curl

DATA_DIR=${DATA_DIR:-/srv/plug-and-host}
AGORA_SITES=${AGORA_SITES:-agora1 agora2}
AGORA_REPO=${AGORA_REPO:-https://github.com/xech/agora-project.git}
AGORA_REF=${AGORA_REF:-master}
AGORA_WEBDAV_REPO=${AGORA_WEBDAV_REPO:-https://github.com/Paul-Goulpie/agora-project-webdav.git}
AGORA_WEBDAV_REF=${AGORA_WEBDAV_REF:-master}
AGORA_UPDATE_NOTIFY_EMAIL=${AGORA_UPDATE_NOTIFY_EMAIL:-}
AGORA_UPDATE_NOTIFY_VIA=${AGORA_UPDATE_NOTIFY_VIA:-${AGORA_SITES%% *}}
AGORA_UPDATE_AUTO_STAGE=${AGORA_UPDATE_AUTO_STAGE:-no}
# Tests of production: connect to this address instead of resolving the
# site name (e.g. 127.0.0.1 on a workstation copy), and skip TLS checks.
AGORA_PROD_RESOLVE=${AGORA_PROD_RESOLVE:-}
AGORA_TEST_INSECURE=${AGORA_TEST_INSECURE:-no}
WORK=$DATA_DIR/agora-upgrade
MIRROR=$WORK/mirror
WWW_UID=33   # www-data in the php images
STAGING_COMPOSE=$REPO_DIR/compose/agora-staging.yaml

(( EUID == 0 )) || die "run as root (sudo $0 $*)"
[[ $DATA_DIR == /?* && $DATA_DIR != / ]] || die "DATA_DIR must be an absolute path other than /"

compose() { docker compose --project-directory "$REPO_DIR" "$@"; }

# --- Sites -------------------------------------------------------------------

check_site() {
    local s
    for s in $AGORA_SITES; do [[ $s == "$1" ]] && return 0; done
    die "unknown Agora site '$1' (AGORA_SITES: $AGORA_SITES)"
}

site_index() {
    local s i=0
    for s in $AGORA_SITES; do
        [[ $s == "$1" ]] && { echo "$i"; return; }
        i=$((i + 1))
    done
}

prod_www()       { echo "$DATA_DIR/$1/www"; }
staging_dir()    { echo "$WORK/$1/staging"; }
staging_port()   { echo $((8091 + $(site_index "$1"))); }
staging_project() { echo "plug-and-host-staging-$1"; }
upper()          { tr 'a-z-' 'A-Z_' <<<"$1"; }

# Value of an environment variable of a running production container.
container_env() {
    local cid
    cid=$(compose ps -q "$1")
    [[ -n $cid ]] || die "service $1 is not running"
    docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$cid" | sed -n "s/^$2=//p" | head -n1
}

# Version of a code tree (Agora writes it in app/VERSION.txt).
tree_version() { tr -d '[:space:]' <"$1/app/VERSION.txt" 2>/dev/null || echo unknown; }

# --- Upstream ------------------------------------------------------------------

fetch_mirror() {   # <name> <url>
    local dir=$MIRROR/$1.git
    if [[ ! -d $dir ]]; then
        mkdir -p "$MIRROR"
        git clone -q --bare "$2" "$dir"
    fi
    git -C "$dir" remote set-url origin "$2"
    git -C "$dir" fetch -q --prune --tags origin '+refs/heads/*:refs/heads/*'
}

resolve() {   # <name> <ref> -> commit
    git -C "$MIRROR/$1.git" rev-parse --verify -q "$2^{commit}" \
        || die "$1: unknown ref '$2'"
}

upstream_version() {   # <commit>
    git -C "$MIRROR/agora.git" show "$1:app/VERSION.txt" | tr -d '[:space:]'
}

# Changelog entries between two versions (newest first).
changelog_since() {   # <commit> <old version>
    # awk reads everything (no early exit): no SIGPIPE under pipefail.
    git -C "$MIRROR/agora.git" show "$1:docs/CHANGELOG.txt" 2>/dev/null \
        | awk -v old="VERSION $2" '$0 == old { stop = 1 } /^VERSION / { p = 1 } p && !stop && n++ < 200'
}

# --- Databases -----------------------------------------------------------------

# Run a client command in a MariaDB container with the site's credentials.
db_exec() {   # <container> <client> [args...]
    local cid=$1 client=$2; shift 2
    docker exec -i "$cid" sh -c 'MYSQL_PWD="$MARIADB_PASSWORD" exec '"$client"' -u"$MARIADB_USER" "$@"' sh "$@"
}

db_dump() {   # <container> -> stdout
    db_exec "$1" mariadb-dump --single-transaction --default-character-set=binary \
        --routines --triggers --databases "$(docker exec "$1" printenv MARIADB_DATABASE)"
}

# Drop every table of the site's database, then import a dump into it.
db_restore() {   # <container> <dump.sql.gz>
    local cid=$1 dump=$2 db drops
    db=$(docker exec "$cid" printenv MARIADB_DATABASE)
    drops=$(db_exec "$cid" mariadb -N "$db" -e \
        "SELECT CONCAT('DROP TABLE IF EXISTS \`', table_name, '\`;') FROM information_schema.tables WHERE table_schema = DATABASE()")
    { echo 'SET FOREIGN_KEY_CHECKS=0;'; echo "$drops"; } | db_exec "$cid" mariadb "$db"
    gzip -dc "$dump" | db_exec "$cid" mariadb --default-character-set=binary
}

db_query() {   # <container> <sql>
    db_exec "$1" mariadb -N "$(docker exec "$1" printenv MARIADB_DATABASE)" -e "$2"
}

sql_quote() { local v=${1//\\/\\\\}; printf "'%s'" "${v//\'/\'\'}"; }

# --- Staging -------------------------------------------------------------------

staging() {   # <site> compose args...
    local site=$1; shift
    local dir; dir=$(staging_dir "$site")
    local up; up=$(upper "$site")
    STAGING_SITE=$site STAGING_DIR=$dir STAGING_PORT=$(staging_port "$site") \
    STAGING_DB_NAME=${STAGING_DB_NAME:-unset} STAGING_DB_USER=${STAGING_DB_USER:-unset} \
    STAGING_DB_PASSWORD=${STAGING_DB_PASSWORD:-unset} \
    STAGING_MAIL_ALLOWED_RCPTS=${STAGING_MAIL_ALLOWED_RCPTS:-nobody@invalid} \
    STAGING_SMTP_USER=$(printenv "${up}_SMTP_USER" || true) \
    STAGING_SMTP_PASSWORD=$(printenv "${up}_SMTP_PASSWORD" || true) \
    STAGING_SMTP_FROM=$(printenv "${up}_SMTP_FROM" || true) \
        docker compose -p "$(staging_project "$site")" -f "$STAGING_COMPOSE" \
            --project-directory "$REPO_DIR" "$@"
}

staging_cid() { staging "$1" ps -q "$2"; }

# Settings of the last staging build / test, as KEY=VALUE lines.
state_file() { echo "$WORK/$1/staging.env"; }
state_get() { sed -n "s/^$2=//p" "$(state_file "$1")" 2>/dev/null | tail -n1; }
state_set() { mkdir -p "$WORK/$1"; echo "$2=$3" >>"$(state_file "$1")"; }

# Export the staging DB settings, copied from the production database
# container (DATAS/config.inc.php is copied as is, so they must match).
load_db_settings() {
    local site=$1
    STAGING_DB_NAME=$(container_env "$site-db" MARIADB_DATABASE)
    STAGING_DB_USER=$(container_env "$site-db" MARIADB_USER)
    STAGING_DB_PASSWORD=$(container_env "$site-db" MARIADB_PASSWORD)
    export STAGING_DB_NAME STAGING_DB_USER STAGING_DB_PASSWORD
}

# Mail address of the test account (only recipient allowed in staging).
test_mail() {   # <site> <db container>
    local login
    login=$(printenv "$(upper "$1")_TEST_AGORA_USER" || true)
    [[ -n $login ]] || return 0
    db_query "$2" "SELECT mail FROM ap_user WHERE login = $(sql_quote "$login")" | head -n1
}

# Build the code tree: Agora at <commit> + the WebDAV plugin, no DATAS.
build_code() {   # <dest> <agora commit> <webdav commit>
    local dest=$1
    rm -rf "$dest"
    mkdir -p "$dest/webdav"
    git -C "$MIRROR/agora.git" archive "$2" | tar -x -C "$dest"
    git -C "$MIRROR/webdav.git" archive "$3" | tar -x -C "$dest/webdav"
    rm -rf "$dest/DATAS"
    mkdir "$dest/DATAS"
    chown -R "$WWW_UID:$WWW_UID" "$dest"
}

# First request: Agora applies its database updates (DbUpdate).
warm_up() {   # <url> [curl args...]
    local url=$1 i code; shift
    for i in $(seq 30); do
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 120 "$@" "$url/index.php" || true)
        [[ $code == 200 ]] && return 0
        sleep 2
    done
    warn "$url: no HTTP 200 (last code: $code)"
    return 1
}

cmd_stage() {
    local site=$1; shift
    local ref=$AGORA_REF wref=$AGORA_WEBDAV_REF run_test=yes
    while (( $# )); do
        case $1 in
            --ref) ref=$2; shift ;;
            --webdav-ref) wref=$2; shift ;;
            --no-test) run_test=no ;;
            *) die "stage: unknown option $1" ;;
        esac
        shift
    done
    check_site "$site"
    local www dir commit wcommit version port db_cid stg_db
    www=$(prod_www "$site")
    dir=$(staging_dir "$site")
    port=$(staging_port "$site")
    [[ -d $www/DATAS ]] || die "$www/DATAS not found"

    log "$site: fetching $AGORA_REPO and $AGORA_WEBDAV_REPO"
    fetch_mirror agora "$AGORA_REPO"
    fetch_mirror webdav "$AGORA_WEBDAV_REPO"
    commit=$(resolve agora "$ref")
    wcommit=$(resolve webdav "$wref")
    version=$(upstream_version "$commit")
    log "$site: staging Agora $version (${commit:0:12}) + webdav ${wcommit:0:12}," \
        "production runs $(tree_version "$www")"

    load_db_settings "$site"
    db_cid=$(compose ps -q "$site-db")
    STAGING_MAIL_ALLOWED_RCPTS=$(test_mail "$site" "$db_cid")
    [[ -n $STAGING_MAIL_ALLOWED_RCPTS ]] \
        || warn "$site: no test account ($(upper "$site")_TEST_AGORA_USER): staging mail is dropped"
    export STAGING_MAIL_ALLOWED_RCPTS

    staging "$site" down --remove-orphans >/dev/null 2>&1 || true
    rm -rf "$dir" "$(state_file "$site")"
    mkdir -p "$dir/db"

    build_code "$dir/code" "$commit" "$wcommit"
    log "$site: copying DATAS ($(du -sh "$www/DATAS" | cut -f1), reflink when possible)"
    cp -a --reflink=auto "$www/DATAS" "$dir/DATAS"

    log "$site: copying the database"
    staging "$site" up -d --wait db >/dev/null 2>&1 || die "$site: staging database did not start"
    stg_db=$(staging_cid "$site" db)
    db_dump "$db_cid" | db_exec "$stg_db" mariadb --default-character-set=binary
    # Mail goes through PHP mail() (mail-guard), never a direct SMTP server.
    db_query "$stg_db" "UPDATE ap_agora SET smtpHost = NULL" >/dev/null

    staging "$site" up -d --wait web >/dev/null 2>&1 || die "$site: staging web server did not start"
    warm_up "http://127.0.0.1:$port" || die "$site: the staging copy does not answer"
    local dbv; dbv=$(db_query "$stg_db" "SELECT version_agora FROM ap_agora" | head -n1)
    [[ $dbv == "$version" ]] || die "$site: staging database still at $dbv after warm-up (expected $version)"

    {
        echo "AGORA_COMMIT=$commit"
        echo "AGORA_VERSION=$version"
        echo "WEBDAV_COMMIT=$wcommit"
        echo "STAGED_FROM=$(tree_version "$www")"
        echo "STAGED_AT=$(date -Is)"
    } >"$(state_file "$site")"
    log "$site: staging ready on http://127.0.0.1:$port (database migrated to $version)"
    log "$site: browse it through an SSH tunnel: ssh -L $port:127.0.0.1:$port <pi>, then http://localhost:$port/"
    [[ $run_test == yes ]] && cmd_test "$site" --target staging
    return 0
}

# --- Tests ---------------------------------------------------------------------

cmd_test() {
    local site=$1; shift
    local target=staging quick=()
    while (( $# )); do
        case $1 in
            --target) target=$2; shift ;;
            --quick) quick=(--quick) ;;
            *) die "test: unknown option $1" ;;
        esac
        shift
    done
    check_site "$site"
    local up url logs_cid db_cid hostname
    up=$(upper "$site")
    local user pass
    user=$(printenv "${up}_TEST_AGORA_USER" || true)
    pass=$(printenv "${up}_TEST_AGORA_PASSWORD" || true)
    [[ -n $user && -n $pass ]] || die "$site: set ${up}_TEST_AGORA_USER and ${up}_TEST_AGORA_PASSWORD in .env"
    case $target in
        staging)
            [[ -f $(state_file "$site") ]] || die "$site: no staging copy (run: $0 stage $site)"
            url=http://127.0.0.1:$(staging_port "$site")
            logs_cid=$(staging_cid "$site" web)
            db_cid=$(staging_cid "$site" db) ;;
        prod)
            hostname=$(container_env "$site" SITE_HOSTNAME)
            url=https://$hostname
            logs_cid=$(compose ps -q "$site")
            db_cid=$(compose ps -q "$site-db") ;;
        *) die "test: --target staging|prod" ;;
    esac
    [[ -n $logs_cid && -n $db_cid ]] || die "$site: $target containers are not running"
    local uid umail
    read -r uid umail < <(db_query "$db_cid" "SELECT _id, mail FROM ap_user WHERE login = $(sql_quote "$user")") || true
    [[ -n ${uid:-} ]] || die "$site: test account '$user' not found in the $target database"

    log "$site: testing $target ($url)"
    local extra=()
    if [[ $target == prod && -n $AGORA_PROD_RESOLVE ]]; then extra+=(--resolve "$AGORA_PROD_RESOLVE"); fi
    if [[ $AGORA_TEST_INSECURE == yes ]]; then extra+=(--insecure); fi
    local rc=0
    AGORA_TEST_PASSWORD=$pass python3 "$REPO_DIR/scripts/agora-test.py" \
        --url "$url" --user "$user" --user-id "$uid" --user-mail "${umail:-}" --site "$site" \
        --mail-log-cmd "docker logs --since {since} $logs_cid" \
        "${quick[@]}" "${extra[@]}" || rc=$?
    if [[ $target == staging ]]; then
        state_set "$site" TEST_RESULT "$([[ $rc == 0 ]] && echo pass || echo fail)"
        state_set "$site" TESTED_AT "$(date -Is)"
    fi
    if (( rc == 0 )); then log "$site: $target tests passed"; else warn "$site: $target tests FAILED"; fi
    return "$rc"
}

# --- Promote / rollback --------------------------------------------------------

confirm() {
    local answer
    [[ -t 0 ]] || die "not a terminal: pass --yes to confirm"
    read -r -p "$1 Type 'yes' to continue: " answer
    [[ $answer == yes ]] || die "aborted"
}

cmd_promote() {
    local site=$1; shift
    local yes=no force=no auto_rollback=yes quick=()
    while (( $# )); do
        case $1 in
            --yes) yes=yes ;;
            --quick) quick=(--quick) ;;
            --force) force=yes ;;
            --no-rollback) auto_rollback=no ;;
            *) die "promote: unknown option $1" ;;
        esac
        shift
    done
    check_site "$site"
    local dir www version result commit wcommit current
    dir=$(staging_dir "$site")
    www=$(prod_www "$site")
    [[ -f $(state_file "$site") && -d $dir/code ]] || die "$site: nothing staged (run: $0 stage $site)"
    version=$(state_get "$site" AGORA_VERSION)
    commit=$(state_get "$site" AGORA_COMMIT)
    wcommit=$(state_get "$site" WEBDAV_COMMIT)
    result=$(state_get "$site" TEST_RESULT)
    current=$(tree_version "$www")
    if [[ $result != pass ]]; then
        [[ $force == yes ]] || die "$site: staging tests did not pass (${result:-not run}); fix, re-stage, or --force"
        warn "$site: promoting despite staging tests: ${result:-not run}"
    fi
    [[ $yes == yes ]] || confirm "$site: replace Agora $current by $version (webdav ${wcommit:0:12}) in production?"

    local stamp backup db_cid
    stamp=$(date +%Y%m%d-%H%M%S)
    backup=$WORK/$site/backups/$stamp
    mkdir -p "$backup"
    chmod 700 "$WORK/$site/backups"
    db_cid=$(compose ps -q "$site-db")
    [[ -n $db_cid ]] || die "$site-db is not running"

    log "$site: stopping the site"
    compose stop "$site" >/dev/null 2>&1
    log "$site: saving the database -> $backup/db.sql.gz"
    db_dump "$db_cid" | gzip >"$backup/db.sql.gz"
    gzip -dc "$backup/db.sql.gz" | tail -n1 | grep -q '^-- Dump completed' \
        || { compose start "$site" >/dev/null 2>&1; die "$site: database dump incomplete, nothing changed"; }
    {
        echo "PREVIOUS_VERSION=$current"
        echo "NEW_VERSION=$version"
        echo "AGORA_COMMIT=$commit"
        echo "WEBDAV_COMMIT=$wcommit"
    } >"$backup/release.env"

    log "$site: switching the code ($current -> $version), DATAS moved"
    local new=$WORK/$site/www-new
    rm -rf "$new"
    cp -a --reflink=auto "$dir/code" "$new"
    rmdir "$new/DATAS"
    mv "$www/DATAS" "$new/DATAS"
    mv "$www" "$backup/www"
    mv "$new" "$www"

    # up, not start: recreates the container when its image changed.
    compose up -d --no-deps "$site" >/dev/null 2>&1
    local hostname; hostname=$(container_env "$site" SITE_HOSTNAME)
    local curl_opts=()
    if [[ -n $AGORA_PROD_RESOLVE ]]; then curl_opts+=(--resolve "$hostname:443:$AGORA_PROD_RESOLVE"); fi
    if [[ $AGORA_TEST_INSECURE == yes ]]; then curl_opts+=(-k); fi
    if ! warm_up "https://$hostname" "${curl_opts[@]}" || ! cmd_test "$site" --target prod "${quick[@]}"; then
        if [[ $auto_rollback == yes ]]; then
            warn "$site: production checks failed, rolling back"
            cmd_rollback "$site" "$stamp"
            die "$site: upgrade to $version rolled back"
        fi
        die "$site: production checks failed (no rollback requested): $0 rollback $site $stamp"
    fi
    log "$site: Agora $version in production. Backup: $backup ($0 rollback $site $stamp)"
    log "$site: the staging copy is kept for comparison; free it with: $0 clean $site"
}

cmd_rollback() {
    local site=$1 stamp=${2:-}
    check_site "$site"
    local backups=$WORK/$site/backups www db_cid backup
    www=$(prod_www "$site")
    if [[ -z $stamp ]]; then
        local d
        for d in "$backups"/*/; do
            d=$(basename "$d")
            [[ $d == *-restored || $d == '*' ]] || stamp=$d
        done
    fi
    backup=$backups/$stamp
    [[ -n $stamp && -d $backup/www && -f $backup/db.sql.gz ]] || die "$site: no usable backup '$stamp' in $backups"
    db_cid=$(compose ps -q "$site-db")

    log "$site: rolling back to $(sed -n 's/^PREVIOUS_VERSION=//p' "$backup/release.env") ($stamp)"
    compose stop "$site" >/dev/null 2>&1
    db_dump "$db_cid" | gzip >"$backup/db-before-rollback.sql.gz" || warn "could not save the current database"
    local failed
    failed=$WORK/$site/www-failed-$(date +%Y%m%d-%H%M%S)
    mv "$www/DATAS" "$backup/www/DATAS"
    mv "$www" "$failed"
    mv "$backup/www" "$www"
    db_restore "$db_cid" "$backup/db.sql.gz"
    compose up -d --no-deps "$site" >/dev/null 2>&1
    log "$site: restored; the rejected code is in $failed (delete it when done)"
    # The backup is consumed: its code tree is back in production.
    mv "$backup" "$backups/$stamp-restored"
}

cmd_clean() {
    local site=$1
    check_site "$site"
    staging "$site" down --remove-orphans >/dev/null 2>&1 || true
    rm -rf "$(staging_dir "$site")" "$(state_file "$site")"
    log "$site: staging copy removed"
}

# --- Check / status ------------------------------------------------------------

send_mail() {   # <subject> < body
    local to=$AGORA_UPDATE_NOTIFY_EMAIL from
    [[ -n $to ]] || { warn "AGORA_UPDATE_NOTIFY_EMAIL is empty: no mail sent"; return 0; }
    from=$(printenv "$(upper "$AGORA_UPDATE_NOTIFY_VIA")_SMTP_FROM" || true)
    {
        echo "To: $to"
        [[ -n $from ]] && echo "From: plug-and-host <$from>"
        echo "Subject: $1"
        echo "Content-Type: text/plain; charset=UTF-8"
        echo
        cat
    } | compose exec -T "$AGORA_UPDATE_NOTIFY_VIA" msmtp -t
}

cmd_check() {
    local notify=no force=no
    while (( $# )); do
        case $1 in
            --notify) notify=yes ;;
            --force) force=yes ;;
            *) die "check: unknown option $1" ;;
        esac
        shift
    done
    fetch_mirror agora "$AGORA_REPO"
    local commit latest site current outdated=() report=
    commit=$(resolve agora "$AGORA_REF")
    latest=$(upstream_version "$commit")
    for site in $AGORA_SITES; do
        current=$(tree_version "$(prod_www "$site")")
        printf '%-10s deployed %-10s latest %s\n' "$site" "$current" "$latest"
        [[ $current != "$latest" ]] && outdated+=("$site")
    done
    (( ${#outdated[@]} )) || return 0
    [[ $notify == yes ]] || return 0

    ensure_state_dir
    local stamp=$STATE_DIR/agora-notified-version
    if [[ $force == no && -f $stamp && $(cat "$stamp") == "$latest" ]]; then
        log "Agora $latest already notified"
        return 0
    fi

    if [[ $AGORA_UPDATE_AUTO_STAGE == yes ]]; then
        for site in "${outdated[@]}"; do
            if cmd_stage "$site" --ref "$commit" >"$WORK/$site-autostage.log" 2>&1; then
                report+="$site: staged and tested OK -> sudo /opt/plug-and-host/scripts/agora-upgrade.sh promote $site"$'\n'
            else
                report+="$site: staging or tests FAILED, see $WORK/$site-autostage.log"$'\n'
            fi
        done
    fi

    local oldest; oldest=$(for site in "${outdated[@]}"; do tree_version "$(prod_www "$site")"; done | sort -V | head -n1)
    {
        echo "A new Agora-Project version is available: $latest"
        echo "($AGORA_REPO, ${commit:0:12})"
        echo
        for site in $AGORA_SITES; do
            echo "  $site: $(tree_version "$(prod_www "$site")")"
        done
        echo
        if [[ -n $report ]]; then
            echo "Automatic staging:"
            echo "$report"
        else
            echo "To test it on a copy of a site, on the Pi:"
            echo "  sudo /opt/plug-and-host/scripts/agora-upgrade.sh stage <site>"
            echo "then, if the tests pass and the copy looks right:"
            echo "  sudo /opt/plug-and-host/scripts/agora-upgrade.sh promote <site>"
            echo
        fi
        echo "Changes since $oldest:"
        echo
        changelog_since "$commit" "$oldest"
    } | send_mail "[plug-and-host] Agora-Project $latest available" \
        && echo "$latest" >"$stamp" && log "notification sent for Agora $latest"
}

cmd_status() {
    local site
    if [[ -d $MIRROR/agora.git ]]; then
        fetch_mirror agora "$AGORA_REPO" 2>/dev/null || warn "cannot fetch $AGORA_REPO"
        echo "upstream ($AGORA_REF): $(upstream_version "$(resolve agora "$AGORA_REF")")"
    fi
    for site in $AGORA_SITES; do
        echo "$site: production $(tree_version "$(prod_www "$site")")"
        if [[ -f $(state_file "$site") ]]; then
            echo "  staging $(state_get "$site" AGORA_VERSION), tests: $(state_get "$site" TEST_RESULT || true)" \
                "(http://127.0.0.1:$(staging_port "$site"))"
        fi
        local d
        for d in "$WORK/$site/backups"/*/; do
            if [[ -d $d ]]; then echo "  backup $(basename "$d")"; fi
        done
    done
}

# --- Main ----------------------------------------------------------------------

cmd=${1:-}
shift || true
case $cmd in
    check)    cmd_check "$@" ;;
    stage)    [[ $# -ge 1 ]] || die "usage: $0 stage <site>"; cmd_stage "$@" ;;
    test)     [[ $# -ge 1 ]] || die "usage: $0 test <site>"; cmd_test "$@" ;;
    promote)  [[ $# -ge 1 ]] || die "usage: $0 promote <site>"; cmd_promote "$@" ;;
    rollback) [[ $# -ge 1 ]] || die "usage: $0 rollback <site> [backup]"; cmd_rollback "$@" ;;
    clean)    [[ $# -ge 1 ]] || die "usage: $0 clean <site>"; cmd_clean "$@" ;;
    status)   cmd_status ;;
    *) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2 ;;
esac
