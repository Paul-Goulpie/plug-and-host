#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2029  # remote commands and SQL/awk use literal $ on purpose
# Copy the three sites (files + databases) from the old VPS to this host.
#
# Usage: sudo --preserve-env=SSH_AUTH_SOCK scripts/migrate-from-vps.sh \
#            [--files-only | --db-only] [site...]
#   site          agora1 | agora2 | blog (default: all three)
#   --files-only  only synchronise the web roots
#   --db-only     only dump and import the databases
#
# The VPS is only READ: files are pulled with rsync, databases are dumped
# with mariadb-dump / mysqldump streamed over SSH (the VPS disk is almost
# full, nothing is written there). Running it again resynchronises: web
# roots are mirrored (--delete) and each database is dropped and imported
# again. Network cuts are retried (MIGRATE_RETRIES, default 20, every
# MIGRATE_RETRY_DELAY s) and partial files resumed, like rsync -P. For the final sync, stop writes on the VPS first (maintenance).
#
# Needs root (file ownership is kept, uid 33 = www-data on both sides) and
# SSH access to MIGRATE_SOURCE_SSH, e.g. through an agent forwarded with
# `ssh -A` and kept across sudo with --preserve-env=SSH_AUTH_SOCK.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib/common.sh
source "$(dirname "$0")/lib/common.sh"

load_env
require_cmd ssh rsync docker gzip awk

SRC=${MIGRATE_SOURCE_SSH:-}
DATA_DIR=${DATA_DIR:-/srv/plug-and-host}
DUMP_DIR=$DATA_DIR/migration
[[ -n $SRC ]] || die "MIGRATE_SOURCE_SSH is not set (e.g. debian@203.0.113.10)"
(( EUID == 0 )) || die "run as root (sudo --preserve-env=SSH_AUTH_SOCK $0)"
[[ $DATA_DIR == /?* && $DATA_DIR != / ]] || die "DATA_DIR must be an absolute path other than /"

do_files=yes do_db=yes
sites=()
for arg in "$@"; do
    case $arg in
        --files-only) do_db=no ;;
        --db-only)    do_files=no ;;
        agora1|agora2|blog) sites+=("$arg") ;;
        *) die "unknown argument: $arg" ;;
    esac
done
(( ${#sites[@]} )) || sites=(agora1 agora2 blog)

# Keep the invoking user's known_hosts when running under sudo.
ssh_opts=(-o BatchMode=yes -o ServerAliveInterval=30)
if [[ -n ${SUDO_USER:-} ]]; then
    user_home=$(getent passwd "$SUDO_USER" | cut -d: -f6)
    [[ -r $user_home/.ssh/known_hosts ]] && ssh_opts+=(-o "UserKnownHostsFile=$user_home/.ssh/known_hosts")
fi
remote() { ssh "${ssh_opts[@]}" "$SRC" "$@"; }

compose() { docker compose --project-directory "$REPO_DIR" "$@"; }

# Source layout on the VPS, per site:
#   kind  source container (Agora: app + MariaDB in one; WordPress: the db)
#   path  web root on the VPS host      db  database name (same on both sides)
site_def() {
    case $1 in
        agora1)
            kind=agora
            src_db=www.agora1.example.org
            src_path=/home/debian/$src_db/$src_db/
            db=agora1_db ;;
        agora2)
            kind=agora
            src_db=agora2.example.org
            src_path=/home/debian/$src_db/$src_db/
            db=agora2_example_org ;;
        blog)
            kind=wordpress
            src_db=wwwblogexampleorg_db_1
            src_path=/var/lib/docker/volumes/wwwblogexampleorg_wordpress/_data/
            db=www_blog_example_org ;;
    esac
    local var=${1^^}_DB_PASSWORD
    db_password=${!var:-}
    [[ -n $db_password && $db_password != change-me ]] || die "$var is not set in $ENV_FILE"
    www=$DATA_DIR/$1/www
}

# rsync exit codes worth retrying: connection lost, I/O on the socket,
# timeout, ssh failure.
RETRYABLE_RSYNC=" 10 12 30 35 255 "
RETRIES=${MIGRATE_RETRIES:-20}
RETRY_DELAY=${MIGRATE_RETRY_DELAY:-30}

# Like `rsync -P`: partially transferred files are kept (in a hidden
# directory, so a half file never sits in the web root) and resumed on the
# next attempt. On a network failure the transfer is retried
# automatically; files already copied are skipped.
sync_files() {
    local site=$1 attempt=1 rc
    log "$site: syncing $SRC:$src_path -> $www"
    mkdir -p "$www"
    while :; do
        rc=0
        rsync -a --numeric-ids --delete --timeout=300 \
            --partial --partial-dir=.rsync-partial --info=stats1,progress2 \
            -e "ssh ${ssh_opts[*]}" --rsync-path="sudo rsync" \
            "$SRC:$src_path" "$www/" || rc=$?
        (( rc == 0 )) && return 0
        [[ $RETRYABLE_RSYNC == *" $rc "* ]] || die "$site: rsync failed (exit $rc)"
        (( attempt < RETRIES )) || die "$site: rsync still failing after $attempt attempts"
        warn "$site: transfer interrupted (rsync exit $rc), retry $((attempt + 1))/$RETRIES in ${RETRY_DELAY}s"
        sleep "$RETRY_DELAY"
        attempt=$((attempt + 1))
    done
}

# Logical dump, streamed over SSH. "binary" charset: bytes go through
# untouched, whatever the column encoding (agora1 is latin1/MyISAM).
dump_db() {
    local out=$1
    local common="--single-transaction --quick --default-character-set=binary --add-drop-table --databases $db"
    if [[ $kind == agora ]]; then
        # MariaDB root through the unix socket, inside the source container.
        remote "sudo docker exec -u root $src_db mariadb-dump $common"
    else
        # MySQL 8.0: the site account has full rights on its database.
        remote "sudo docker exec $src_db sh -c 'MYSQL_PWD=\"\$MYSQL_PASSWORD\" exec mysqldump -u\"\$MYSQL_USER\" --no-tablespaces --set-gtid-purged=OFF $common'"
    fi | gzip >"$out"
}

# Run a SQL client inside the target database container, as the site
# account (its password never appears on a command line).
target_sql() {
    local svc=$1; shift
    if [[ $kind == agora ]]; then
        compose exec -T "$svc" sh -c 'MYSQL_PWD="$MARIADB_PASSWORD" exec mariadb -u"$MARIADB_USER" "$@"' sh "$@"
    else
        compose exec -T "$svc" sh -c 'MYSQL_PWD="$MYSQL_PASSWORD" exec mysql -u"$MYSQL_USER" "$@"' sh "$@"
    fi
}

table_count() {
    printf "select count(*) from information_schema.tables where table_schema='%s';\n" "$db"
}

migrate_db() {
    local site=$1 svc=$1-db dump src_tables dst_tables
    mkdir -p "$DUMP_DIR"
    chmod 700 "$DUMP_DIR"
    dump=$DUMP_DIR/$site-$(date +%Y%m%d-%H%M%S).sql.gz
    # Dumps are small: on a cut, start the dump again.
    local attempt=1
    while :; do
        log "$site: dumping $db from the VPS -> $dump"
        if dump_db "$dump" && gzip -dc "$dump" | tail -n1 | grep -q '^-- Dump completed'; then
            break
        fi
        (( attempt < RETRIES )) || die "$site: dump still failing after $attempt attempts"
        warn "$site: dump interrupted or incomplete, retry $((attempt + 1))/$RETRIES in ${RETRY_DELAY}s"
        sleep "$RETRY_DELAY"
        attempt=$((attempt + 1))
    done

    log "$site: starting $svc"
    compose up -d --wait "$svc"
    log "$site: importing into $svc"
    printf 'DROP DATABASE IF EXISTS `%s`;\n' "$db" | target_sql "$svc"
    gzip -dc "$dump" | target_sql "$svc" --default-character-set=binary

    # Quick consistency check: same number of tables on both sides.
    if [[ $kind == agora ]]; then
        src_tables=$(table_count | remote "sudo docker exec -i -u root $src_db mariadb -N")
    else
        src_tables=$(table_count | remote "sudo docker exec -i $src_db sh -c 'MYSQL_PWD=\"\$MYSQL_PASSWORD\" exec mysql -N -u\"\$MYSQL_USER\"'")
    fi
    dst_tables=$(table_count | target_sql "$svc" -N)
    [[ $src_tables == "$dst_tables" ]] || die "$site: $src_tables tables on the VPS, $dst_tables here"
    log "$site: database imported ($dst_tables tables)"
}

# Rewrite a file in place, keeping its owner and mode.
rewrite_file() {
    local file=$1 tmp; shift
    tmp=$(mktemp)
    "$@" <"$file" >"$tmp"
    cat "$tmp" >"$file"
    rm -f "$tmp"
}

# Agora: the database is now the "db" container, with a new password.
patch_agora() {
    local cfg=$www/DATAS/config.inc.php
    [[ -f $cfg ]] || die "missing $cfg"
    [[ $db_password != *[\'\\]* ]] || die "the database password must not contain ' or \\"
    log "$1: pointing $cfg to host db"
    # The single quote is passed as a variable: portable across awk flavours.
    NEWPW=$db_password rewrite_file "$cfg" awk -v q="'" '
        function is_define(name) {
            return $0 ~ ("^[[:space:]]*define\\([[:space:]]*[\"" q "]" name "[\"" q "]")
        }
        is_define("db_host")     { print "define(\"db_host\", \"db\");"; next }
        is_define("db_password") { print "define(\"db_password\", " q ENVIRON["NEWPW"] q ");"; next }
        { print }'
    grep -q '^define("db_host", "db");' "$cfg" || die "db_host not found in $cfg"
}

# WordPress: drop the old proxy patch that copied X-Forwarded-For into
# REMOTE_ADDR (mod_remoteip in the image now does it, for trusted proxies
# only). DB settings come from the environment (WORDPRESS_DB_*).
patch_wordpress() {
    local cfg=$www/wp-config.php
    [[ -f $cfg ]] || die "missing $cfg"
    if grep -q "REMOTE_ADDR'\] = \$_SERVER\['HTTP_X_FORWARDED_FOR'\]" "$cfg"; then
        log "$1: removing the X-Forwarded-For override from wp-config.php"
        rewrite_file "$cfg" awk '
            skip && /^}/ { skip = 0; next }
            skip { next }
            /^if \( *! *empty\( *\$_SERVER\[.HTTP_X_FORWARDED_FOR.\] *\) *\) *\{/ { skip = 1; next }
            { print }'
    fi
}

for site in "${sites[@]}"; do
    site_def "$site"
    if [[ $do_files == yes ]]; then
        sync_files "$site"
        "patch_$kind" "$site"
    fi
    if [[ $do_db == yes ]]; then
        migrate_db "$site"
    fi
done

log "done; start or restart the sites with: docker compose up -d"
