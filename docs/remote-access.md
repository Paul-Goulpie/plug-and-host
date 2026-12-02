# Remote SSH access

## Authentication policy

- Login with a dedicated **non-root** account, using **SSH keys only**:
  no password authentication, no root login (`system/ssh/00-plug-and-host.conf`).
- The account has no usable password and uses passwordless `sudo`.
- Only members of the `ssh-users` group may log in.

Setup, from a console or an existing session on the Pi:

```sh
sudo scripts/setup-admin.sh <username> /path/to/authorized_keys
```

The script installs the keys **before** disabling password
authentication, and checks the sshd configuration (`sshd -t`) before
reloading. Always open a second session to check access before closing
the first one.

## Network exposure

| Where the Pi is hosted | How to reach SSH |
|------------------------|------------------|
| Owner's home (`behind-proxy`) | Owner's existing VPN, then the Pi's LAN IP (fixed by a DHCP reservation). No UPnP mapping. |
| Any other location (`standalone`) | UPnP maps `SSH_PUBLIC_PORT` (WAN) to port 22 on the Pi, like 443. Reach it via the site domain name, kept up to date by DDNS. |

Since SSH is then exposed on the Internet, the following protections apply:

- key-only authentication, no root login (above): password brute force is
  pointless;
- nftables rate limiting of new SSH connections per source address
  (`docs/firewall.md`); from private addresses (LAN, VPN) SSH is always
  allowed and never rate-limited;
- `SSH_PUBLIC_PORT` can be set to a non-standard port (e.g. `2222`) to cut
  most automated scanning; the Pi itself keeps listening on 22;
- the mapping is removed when `SSH_PUBLIC_PORT` is empty.

### Limits

- **CGNAT** (no public IPv4, e.g. 4G/5G boxes): UPnP mappings are useless,
  SSH is then unreachable from outside, like the websites. The CGNAT
  fallback (relay tunnel) would cover both.
- **IPv6**: consumer routers do not open their IPv6 firewall via UPnP;
  on a Livebox it must be opened by hand for the Pi's stable IPv6 address.
- **UPnP disabled** on the router: the mapping fails; the self-test
  reports it.
