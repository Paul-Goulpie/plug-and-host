#!/usr/bin/env bash
# Maintain the router port mappings (UPnP IGD) needed by the appliance.
#
# standalone mode : map 443/tcp, 443/udp (HTTP/3), 80/tcp and
#                   SSH_PUBLIC_PORT/tcp -> 22 to this host, with a lease
#                   renewed by the systemd timer.
# behind-proxy    : remove the mappings this script created, map nothing.
#
# Usage: upnp-ports.sh [--remove-all]
# Only mappings tagged with our description are ever deleted.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib/common.sh
source "$(dirname "$0")/lib/common.sh"

DESCRIPTION=plug-and-host
STATE_FILE=$STATE_DIR/upnp-mappings   # "ext_port proto" lines we created

load_env
require_cmd upnpc
ensure_state_dir

DEPLOY_MODE=${DEPLOY_MODE:-standalone}
UPNP_LEASE=${UPNP_LEASE:-3600}
SSH_PUBLIC_PORT=${SSH_PUBLIC_PORT:-}

# Desired mappings as "ext_port int_port proto".
desired=()
if [[ ${1:-} != --remove-all && $DEPLOY_MODE == standalone ]]; then
    desired+=("443 443 TCP" "443 443 UDP" "80 80 TCP")
    if [[ -n $SSH_PUBLIC_PORT ]]; then
        if ! [[ $SSH_PUBLIC_PORT =~ ^[0-9]+$ ]] || (( SSH_PUBLIC_PORT < 1 || SSH_PUBLIC_PORT > 65535 )); then
            die "invalid SSH_PUBLIC_PORT: $SSH_PUBLIC_PORT"
        fi
        if (( SSH_PUBLIC_PORT == 80 || SSH_PUBLIC_PORT == 443 )); then
            die "SSH_PUBLIC_PORT must not be 80 or 443"
        fi
        desired+=("$SSH_PUBLIC_PORT 22 TCP")
    fi
elif [[ $DEPLOY_MODE != standalone && $DEPLOY_MODE != behind-proxy ]]; then
    die "invalid DEPLOY_MODE: $DEPLOY_MODE"
fi

read -r lan_ip ext_ip < <(upnp_status) || die "no UPnP IGD found (UPnP disabled on the router?)"
log "IGD found: LAN IP $lan_ip, external IP ${ext_ip:-unknown}"
if [[ -n $ext_ip ]] && is_ipv4 "$ext_ip" && is_non_public_ipv4 "$ext_ip"; then
    warn "router WAN address $ext_ip is not public (CGNAT or double NAT): port mappings will not make the Pi reachable from the Internet"
fi

# Return 0 if the given upnpc output reports a failure.
upnpc_failed() { grep -qiE 'failed|error' <<<"$1"; }

# Return 0 if the router lists ext/proto as one of our own mappings
# (upnpc -l line: " 0 TCP   443->192.168.1.20:443  'plug-and-host' '' 3600").
owned_by_us() {
    local ext=$1 proto=$2
    upnpc -l 2>/dev/null | grep -qE "^ *[0-9]+ +$proto +$ext->[0-9.]+:[0-9]+ +'$DESCRIPTION'"
}

try_add() {
    local ext=$1 int=$2 proto=$3 lease=$4
    upnpc -e "$DESCRIPTION" -a "$lan_ip" "$int" "$ext" "$proto" "$lease" 2>&1 || true
}

add_mapping() {
    local ext=$1 int=$2 proto=$3 out
    out=$(try_add "$ext" "$int" "$proto" "$UPNP_LEASE")
    # 725 OnlyPermanentLeasesSupported: some routers refuse timed leases.
    if upnpc_failed "$out" && grep -q '725' <<<"$out"; then
        out=$(try_add "$ext" "$int" "$proto" 0)
    fi
    # 718 ConflictInMappingEntry: if the entry is ours (our LAN IP changed),
    # replace it; never take over another device's mapping.
    if upnpc_failed "$out" && grep -q '718' <<<"$out" && owned_by_us "$ext" "$proto"; then
        log "replacing our stale mapping $ext/$proto (LAN IP changed?)"
        upnpc -d "$ext" "$proto" >/dev/null 2>&1 || true
        out=$(try_add "$ext" "$int" "$proto" "$UPNP_LEASE")
        if upnpc_failed "$out" && grep -q '725' <<<"$out"; then
            out=$(try_add "$ext" "$int" "$proto" 0)
        fi
    fi
    if upnpc_failed "$out"; then
        if grep -q '718' <<<"$out"; then
            warn "$ext/$proto is already mapped to another device on the LAN; not taking it over"
        else
            warn "mapping $ext/$proto -> $lan_ip:$int failed: $(grep -iE 'failed|error' <<<"$out" | head -n1)"
        fi
        return 1
    fi
    log "mapped $ext/$proto -> $lan_ip:$int"
}

delete_mapping() {
    local ext=$1 proto=$2 out
    out=$(upnpc -d "$ext" "$proto" 2>&1) || true
    if upnpc_failed "$out" && ! grep -q '714' <<<"$out"; then   # 714 NoSuchEntryInArray
        warn "removing $ext/$proto failed: $(grep -iE 'failed|error' <<<"$out" | head -n1)"
        return 1
    fi
    log "removed mapping $ext/$proto"
}

# Remove mappings we created earlier but no longer want (mode or port change).
declare -A wanted=()
for m in "${desired[@]}"; do read -r e _ p <<<"$m"; wanted["$e $p"]=1; done
if [[ -r $STATE_FILE ]]; then
    while read -r e p; do
        if [[ -n $e && -z ${wanted["$e $p"]:-} ]]; then
            delete_mapping "$e" "$p" || true
        fi
    done <"$STATE_FILE"
fi

failures=0
new_state=$(mktemp "$STATE_DIR/.upnp.XXXXXX")
trap 'rm -f "$new_state"' EXIT
for m in "${desired[@]}"; do
    read -r e i p <<<"$m"
    if add_mapping "$e" "$i" "$p"; then
        echo "$e $p" >>"$new_state"
    else
        failures=$((failures + 1))
    fi
done
mv "$new_state" "$STATE_FILE"
trap - EXIT

if (( ${#desired[@]} == 0 )); then
    log "mode $DEPLOY_MODE: no port mapping requested"
fi
(( failures == 0 )) || exit 1
