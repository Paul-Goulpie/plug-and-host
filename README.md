# plug-and-host

Plug-and-play self-hosting appliance based on an **Orange Pi Zero 3**.
Plug it into a home router (Ethernet, Wi-Fi optional), power it on, and the
hosted websites become reachable over HTTPS on their own domain names,
over IPv4 and IPv6, with no manual intervention.

Initial sites: two Agora-Project (Omnispace) instances and one WordPress,
each isolated in its own Docker containers with its own database.

## Repository layout

```
.env.example              configuration template (domains, Gandi token…)
compose.yaml              reverse proxy + sites (run from the repo root)
compose/
  caddy/Caddyfile         reverse proxy configuration
  sites/<site>/site.caddy per-site hostnames, redirects, upstream
images/
  caddy/Dockerfile        Caddy with the Gandi LiveDNS module (DNS-01)
  agora-project/          Agora-Project runtime (PHP 8.2 + Apache)
  wordpress/              WordPress (official image + msmtp)
  common/                 shared bits: msmtp setup, reverse proxy config
system/
  systemd/                ddns / upnp / selftest units and timers
  network/                stable IPv6, first-setup hotspot
scripts/                  ddns-gandi.sh, upnp-ports.sh, firewall.sh, setup-admin.sh,
                          migrate-from-vps.sh (one-off VPS -> Pi copy)
docs/
```

## Quick start (development)

```sh
cp .env.example .env && chmod 600 .env   # then edit .env
docker compose up -d --build
```

## Host services

Run on the host (they need the host network), from `/opt/plug-and-host`,
driven by systemd timers. Dependencies: `curl`, `jq`, `miniupnpc`, `iproute2`.

| Script | Timer | Role |
|--------|-------|------|
| `scripts/firewall.sh` | at boot (`plug-and-host-firewall.service`) | nftables rules, IPv4 + IPv6: web ports open to all (standalone) or to the front proxy only (behind-proxy), SSH from LAN/VPN, and from the Internet only with `SSH_PUBLIC_PORT`, rate-limited. Docker-aware, see `docs/firewall.md`. |
| `scripts/upnp-ports.sh` | every 15 min | Maps 443/tcp, 443/udp, 80/tcp and `SSH_PUBLIC_PORT` -> 22 on the router (standalone mode); removes its own mappings in behind-proxy mode. Never takes over another device's mapping. |
| `scripts/ddns-gandi.sh` | every 5 min | Points the A (and optionally AAAA) records of the sites to the current public IP via Gandi LiveDNS. Only calls the API when an address changed. Disabled until `DDNS_ENABLED=yes`. |

```sh
sudo cp system/systemd/plug-and-host-*.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now plug-and-host-upnp.timer plug-and-host-ddns.timer
journalctl -u 'plug-and-host-*'      # logs
```

Both scripts read `.env` (override with `PLUG_AND_HOST_ENV`) and keep their
state in `/var/lib/plug-and-host` (override with `PLUG_AND_HOST_STATE`).

## Sites

| Site | Hostnames | App | Database |
|------|-----------|-----|----------|
| `agora1` | `www.agora1.example.org` (+ 3 redirected aliases) | Agora-Project | MariaDB 10.11 |
| `agora2` | `agora2.example.org` | Agora-Project | MariaDB 10.11 |
| `blog` | `www.blog.example.org` (+ `blog.example.org` redirected) | WordPress | MySQL 8.4 |

Each site has a front network shared with Caddy and an internal back
network shared with its own database only (reachable as host `db`).
Web roots and databases are bind mounts under `DATA_DIR`
(`<site>/www`, `<site>/db`). Outgoing mail goes through `msmtp`
(PHP `mail()`), configured from `.env` at container start.

## Key design choices

- **Reverse proxy: Caddy**, built with the `caddy-dns/gandi` module.
  Certificates are obtained through the ACME **DNS-01** challenge using the
  Gandi LiveDNS API: no need for port 80, works when the public IP changes.
- Only the reverse proxy publishes ports; each site lives on its own
  Docker network.
- Secrets live in `.env` (mode 600, git-ignored).
