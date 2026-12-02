# Host firewall

`scripts/firewall.sh` generates an nftables ruleset from `.env` and loads
it as a single table, `inet plug_and_host` (IPv4 + IPv6). The ruleset is
never flushed, so the tables Docker maintains are left alone.

## Rules

| Traffic | standalone | behind-proxy |
|---------|-----------|--------------|
| 80/tcp, 443/tcp, 443/udp (Caddy) | anyone | only `FRONTEND_PROXY_IPS` |
| SSH from private addresses (LAN, VPN, ULA, link-local) | yes | yes |
| SSH from the Internet | only if `SSH_PUBLIC_PORT` is set, rate-limited per source (`SSH_RATE_LIMIT`, default `10/minute`, burst 5) | no |
| ICMP errors, ping (rate-limited), ICMPv6 (PMTU, NDP, RA, MLD), DHCPv6, SSDP replies (UPnP) | yes | yes |
| Anything else inbound | dropped (counted) | dropped (counted) |

"Private" means 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, fc00::/7 and
fe80::/10. A VPN that hands out such addresses (or NATs its clients into
the LAN) reaches SSH in both modes. SSH from a global IPv6 address of the
LAN counts as "Internet".

### Docker

Ports published by Docker never reach the `input` chain over IPv4: Docker
DNATs them to the container in `prerouting` and they go through `forward`.
The web rule is therefore enforced in a `prerouting` chain at priority
-150, **before** Docker's DNAT (-100), on the original destination port.
Over IPv6 the default bridge networks have no IPv6, so Docker's userland
proxy receives the traffic on the host: same `prerouting` check, then
accepted in `input`. Traffic from Docker bridges (`docker0`, `br-*`) and
loopback is not filtered.

Docker's own isolation (no access to unpublished container ports, internal
networks for the databases) stays as is.

## Usage

```sh
sudo scripts/firewall.sh render       # show the generated rules
sudo scripts/firewall.sh check        # validate without loading
sudo scripts/firewall.sh try          # load; removed again unless you type "yes" within 60 s
sudo scripts/firewall.sh apply        # load
sudo scripts/firewall.sh status       # loaded rules and counters
sudo scripts/firewall.sh remove       # delete the table (host fully open)
```

Use `try` from an SSH session after any change of mode or rules: if the
new rules cut your session, they are removed after 60 s.

At boot, `plug-and-host-firewall.service` loads the rules before the
network and before Docker. After editing `.env`:
`sudo systemctl reload plug-and-host-firewall`.

**Do not enable Debian's `nftables.service`** with its default
`/etc/nftables.conf`: it starts with `flush ruleset`, which would wipe
Docker's rules too.

## Tests

Checked on Debian 13 (nftables 1.1.3) in a privileged container with
network namespaces simulating the front proxy, a LAN host, an Internet
host and a container behind a Docker-like bridge and DNAT: 22 cases
(both modes, IPv4 and IPv6, DNAT and userland paths, SSH rate limit,
ping and NDP, `try` rollback, other tables kept).
