# Migrating the sites from the old VPS

`scripts/migrate-from-vps.sh` copies the three sites from the VPS
to the Pi. It only **reads** from the VPS:

| What | How |
|------|-----|
| Web roots (code, `DATAS/`, `wp-content/`) | `rsync -a --numeric-ids --delete` pulled over SSH (`sudo rsync` on the VPS) into `${DATA_DIR}/<site>/www` |
| Databases | `mariadb-dump` / `mysqldump --single-transaction` streamed over SSH (nothing is written on the VPS, whose disk is almost full), kept gzipped in `${DATA_DIR}/migration/` (mode 700), then imported into the site's database container |
| Agora config | `DATAS/config.inc.php`: `db_host` becomes `db`, `db_password` the one from `.env` |
| WordPress config | `wp-config.php`: the old block copying `X-Forwarded-For` into `REMOTE_ADDR` is removed (Apache `mod_remoteip` does it, for trusted proxies only); DB settings come from `WORDPRESS_DB_*` |

Dumps use the `binary` character set, so bytes are copied untouched
whatever the column encoding (the agora1 database is latin1 / MyISAM).
The script checks that each dump is complete and that both sides have
the same number of tables.

Running it again is a resynchronisation: web roots are mirrored and each
database is dropped and imported again.

## Prerequisites

- The Pi is installed (`docs/installation.md`), `.env` filled in, with
  `MIGRATE_SOURCE_SSH` (the VPS by **IP address**, since the names move)
  and the three `*_DB_PASSWORD` (no `'` or `\`).
- SSH access to the VPS from the Pi: forward your agent
  (`ssh -A admin@<pi>`); the script runs as root and keeps the agent with
  `--preserve-env`.
- About 8 GB free under `DATA_DIR` (6.1 GB for agora1 alone).

## 1. Dry run (sites stay on the VPS)

```sh
cd /opt/plug-and-host
sudo --preserve-env=SSH_AUTH_SOCK scripts/migrate-from-vps.sh
docker compose up -d --build
```

Options: a list of sites (`agora1 agora2 blog`), `--files-only`,
`--db-only`.

Test the Pi before touching DNS, by forcing the name resolution on your
machine (Caddy gets real certificates through DNS-01, so HTTPS is valid):

```sh
curl -I --resolve www.blog.example.org:443:<pi-ip> https://www.blog.example.org/
```

or add the seven names to `/etc/hosts` and browse: log in to both Agora
spaces, open a few files from `DATAS`, send a test mail, check the
WordPress admin.

## 2. Cut-over

1. **At least 3 hours before** (current TTL 10800 s): lower the TTL of
   the seven records to 300 s in Gandi.
2. Put the VPS sites in maintenance, or stop them, so that nothing is
   written there any more (this changes the VPS: do it yourself or
   explicitly approve it).
3. Final sync: run the script again, then `docker compose up -d`.
4. Switch DNS:
   - **standalone**: `DDNS_ENABLED=yes` in `.env` and
     `DDNS_IPV6=remove` (removes the AAAA still pointing to the VPS)
     until inbound IPv6 is open, then
     `sudo systemctl start plug-and-host-ddns.service`;
   - **behind the home Apache**: see `docs/behind-reverse-proxy.md`
     (CNAME to the front server's name, AAAA removed, local DNS).
5. Check the seven names from outside (mobile data), in IPv4 and IPv6.

## 3. After the cut-over

- Keep the VPS (stopped sites, data intact) for a few weeks as a fallback.
- Delete the dumps in `${DATA_DIR}/migration/` once the backups run.
- Update WordPress (6.5.2) and its plugins from the admin.
