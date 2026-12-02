#!/usr/bin/env bash
# Keep the A (and optionally AAAA) records of the hosted sites pointing to
# the current public address, through the Gandi LiveDNS API.
#
# Usage: ddns-gandi.sh [--force]
#   --force   ignore the local cache and push the records again.
#
# Does nothing unless DDNS_ENABLED=yes and DEPLOY_MODE=standalone, so that
# running it can never move DNS away from the current server by accident
# (VPS before migration, front proxy at home).
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib/common.sh
source "$(dirname "$0")/lib/common.sh"

load_env
require_cmd curl jq ip
ensure_state_dir

DEPLOY_MODE=${DEPLOY_MODE:-standalone}
DDNS_ENABLED=${DDNS_ENABLED:-no}
DDNS_IPV6=${DDNS_IPV6:-no}            # yes | no (leave AAAA alone) | remove
DNS_TTL=${DNS_TTL:-300}
GANDI_API_URL=${GANDI_API_URL:-https://api.gandi.net/v5/livedns}
PUBLIC_IPV4_URLS=${PUBLIC_IPV4_URLS:-https://api.ipify.org https://ipv4.icanhazip.com}
DDNS_HOSTNAMES=${DDNS_HOSTNAMES:-}
CACHE_FILE=$STATE_DIR/ddns-cache       # "fqdn type value" lines last pushed

force=no
[[ ${1:-} == --force ]] && force=yes

if [[ $DEPLOY_MODE != standalone ]]; then
    log "mode $DEPLOY_MODE: DNS is managed elsewhere, nothing to do"
    exit 0
fi
if [[ $DDNS_ENABLED != yes ]]; then
    log "DDNS_ENABLED is not 'yes': nothing to do"
    exit 0
fi
[[ -n ${GANDI_BEARER_TOKEN:-} && $GANDI_BEARER_TOKEN != change-me ]] || die "GANDI_BEARER_TOKEN is not set"
[[ -n $DDNS_HOSTNAMES ]] || die "DDNS_HOSTNAMES is not set"
[[ -n ${GANDI_DOMAIN:-} ]] || die "GANDI_DOMAIN (DNS zone, e.g. example.org) is not set"
case $DDNS_IPV6 in yes|no|remove) ;; *) die "invalid DDNS_IPV6: $DDNS_IPV6" ;; esac

# --- Address discovery -------------------------------------------------------

public_ipv4() {
    local url ip
    for url in $PUBLIC_IPV4_URLS; do
        ip=$(curl -4 -fsS --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]') || continue
        if is_ipv4 "$ip"; then echo "$ip"; return 0; fi
    done
    return 1
}

# Stable global IPv6 of this host: no temporary (privacy) addresses, no
# deprecated ones, no ULA (fc00::/7). The router's IPv6 firewall rule is
# bound to this address, so it must not rotate.
stable_ipv6() {
    local dev_args=()
    [[ -n ${DDNS_IPV6_IFACE:-} ]] && dev_args=(dev "$DDNS_IPV6_IFACE")
    ip -6 -o addr show "${dev_args[@]}" scope global -temporary -deprecated -tentative \
        | awk '{ split($4, a, "/"); print a[1] }' \
        | grep -viE '^f[cd]' | head -n1
}

ipv4=$(public_ipv4) || die "cannot determine the public IPv4 address"
if command -v upnpc >/dev/null 2>&1 && read -r _ upnp_ext < <(upnp_status) && [[ -n ${upnp_ext:-} ]]; then
    if [[ $upnp_ext != "$ipv4" ]]; then
        warn "router WAN address ($upnp_ext) differs from the address seen from the Internet ($ipv4): CGNAT or double NAT, the sites are probably unreachable"
    fi
fi
log "public IPv4: $ipv4"

ipv6=
if [[ $DDNS_IPV6 == yes ]]; then
    ipv6=$(stable_ipv6) || true
    if [[ -n $ipv6 ]]; then log "stable IPv6: $ipv6"; else warn "no stable global IPv6 address found; AAAA left unchanged"; fi
fi

# --- Gandi LiveDNS -----------------------------------------------------------

# gandi_api METHOD PATH [JSON_BODY]: prints the HTTP status code and leaves
# the response body in $api_body_file. The token is passed to curl on stdin
# so that it does not show up in the process list.
api_body_file=$(mktemp "$STATE_DIR/.ddns-body.XXXXXX")
trap 'rm -f "$api_body_file"' EXIT
gandi_api() {
    local method=$1 path=$2 data=${3:-}
    local args=(-sS --max-time 20 -X "$method" -H "Content-Type: application/json"
                -o "$api_body_file" -w '%{http_code}' --config -)
    [[ -n $data ]] && args+=(--data "$data")
    printf 'header = "Authorization: Bearer %s"\n' "$GANDI_BEARER_TOKEN" \
        | curl "${args[@]}" "$GANDI_API_URL$path" || true   # curl prints 000 on network errors
}

api_error() { jq -r '.message? // empty' "$api_body_file" 2>/dev/null || true; }

# Record name relative to the zone ("@" for the apex).
record_name() {
    local fqdn=${1%.}
    if [[ $fqdn == "$GANDI_DOMAIN" ]]; then echo "@"
    elif [[ $fqdn == *".$GANDI_DOMAIN" ]]; then echo "${fqdn%."$GANDI_DOMAIN"}"
    else return 1
    fi
}

declare -A cache=()
if [[ -r $CACHE_FILE && $force == no ]]; then
    while read -r h t v; do [[ -n $h ]] && cache["$h $t"]=$v; done <"$CACHE_FILE"
fi

failures=0

put_record() {
    local fqdn=$1 type=$2 value=$3 name code body
    [[ ${cache["$fqdn $type"]:-} == "$value" ]] && return 0
    name=$(record_name "$fqdn") || { warn "$fqdn is not in zone $GANDI_DOMAIN"; return 1; }
    body=$(jq -cn --arg v "$value" --argjson ttl "$DNS_TTL" '{rrset_values: [$v], rrset_ttl: $ttl}')
    code=$(gandi_api PUT "/domains/$GANDI_DOMAIN/records/$name/$type" "$body")
    case $code in
        200|201) log "$fqdn $type -> $value"; cache["$fqdn $type"]=$value ;;
        *) warn "updating $fqdn $type failed (HTTP $code): $(api_error)"; return 1 ;;
    esac
}

delete_record() {
    local fqdn=$1 type=$2 name code
    [[ ${cache["$fqdn $type"]:-} == "-" ]] && return 0
    name=$(record_name "$fqdn") || { warn "$fqdn is not in zone $GANDI_DOMAIN"; return 1; }
    code=$(gandi_api DELETE "/domains/$GANDI_DOMAIN/records/$name/$type")
    case $code in
        204|404) log "$fqdn $type removed"; cache["$fqdn $type"]="-" ;;
        *) warn "removing $fqdn $type failed (HTTP $code): $(api_error)"; return 1 ;;
    esac
}

for fqdn in $DDNS_HOSTNAMES; do
    put_record "$fqdn" A "$ipv4" || failures=$((failures + 1))
    case $DDNS_IPV6 in
        yes)    if [[ -n $ipv6 ]]; then put_record "$fqdn" AAAA "$ipv6" || failures=$((failures + 1)); fi ;;
        remove) delete_record "$fqdn" AAAA || failures=$((failures + 1)) ;;
    esac
done

tmp=$(mktemp "$STATE_DIR/.ddns.XXXXXX")
for k in "${!cache[@]}"; do echo "$k ${cache[$k]}"; done | sort >"$tmp"
mv "$tmp" "$CACHE_FILE"

(( failures == 0 )) || exit 1
