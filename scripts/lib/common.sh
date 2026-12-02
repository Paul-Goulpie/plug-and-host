# Shared helpers for plug-and-host scripts. Source this file, do not run it.
# shellcheck shell=bash

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
ENV_FILE=${PLUG_AND_HOST_ENV:-$REPO_DIR/.env}
STATE_DIR=${PLUG_AND_HOST_STATE:-/var/lib/plug-and-host}
SCRIPT_NAME=$(basename "$0" .sh)

log()  { printf '[%s] %s\n' "$SCRIPT_NAME" "$*" >&2; }
warn() { printf '[%s] WARNING: %s\n' "$SCRIPT_NAME" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 1; }

# Load KEY=VALUE lines from the env file without executing it as shell code
# (the file is shared with docker compose, whose syntax is not shell).
# Variables already set in the environment take precedence.
load_env() {
    [[ -r $ENV_FILE ]] || die "cannot read config file $ENV_FILE"
    local line key value
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
        [[ $line =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
        key=${BASH_REMATCH[1]}
        value=${BASH_REMATCH[2]}
        # Strip one pair of surrounding quotes.
        if [[ $value =~ ^\"(.*)\"$ || $value =~ ^\'(.*)\'$ ]]; then
            value=${BASH_REMATCH[1]}
        fi
        [[ -v $key ]] || export "$key=$value"
    done <"$ENV_FILE"
}

require_cmd() {
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || die "missing command: $cmd"
    done
}

ensure_state_dir() {
    mkdir -p "$STATE_DIR" || die "cannot create state directory $STATE_DIR"
}

is_ipv4() {
    local ip=$1 o
    [[ $ip =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for o in "${BASH_REMATCH[@]:1}"; do (( 10#$o <= 255 )) || return 1; done
}

# True for addresses that cannot be reached from the Internet: RFC 1918,
# CGNAT shared space (100.64.0.0/10), loopback and link-local.
is_non_public_ipv4() {
    local a b
    IFS=. read -r a b _ _ <<<"$1"
    (( a == 10 || a == 127 )) && return 0
    (( a == 172 && b >= 16 && b <= 31 )) && return 0
    (( a == 192 && b == 168 )) && return 0
    (( a == 100 && b >= 64 && b <= 127 )) && return 0
    (( a == 169 && b == 254 )) && return 0
    return 1
}

# Print "<LAN IP> <external IPv4>" as reported by the router's UPnP IGD.
upnp_status() {
    local out lan ext
    out=$(upnpc -s 2>&1) || true
    lan=$(sed -n 's/^Local LAN ip address *: *//p' <<<"$out" | head -n1)
    ext=$(sed -n 's/^ExternalIPAddress *= *//p' <<<"$out" | head -n1)
    [[ -n $lan ]] || return 1
    printf '%s %s\n' "$lan" "${ext:-}"
}
