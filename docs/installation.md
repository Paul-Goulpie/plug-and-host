# Installation on the Orange Pi Zero 3

Target: **Armbian minimal, Debian 13 (Trixie) userspace, `current`
(mainline) kernel**. Commands prefixed with `pi$` run on the Pi, `ws$` on
the admin workstation.

## 1. Hardware

- Orange Pi Zero 3, 2 GB RAM minimum (4 GB recommended).
- microSD card, A2 class, 16 GB or more (boot and, at first, system).
- USB SSD (system and data: databases must not live on the SD card).
- 5 V / 3 A USB-C power supply.
- Ethernet cable (Wi-Fi is not zero-config and its driver is less reliable).

## 2. Flash the image

1. Download the **Minimal / IOT** image for *Orange Pi Zero 3*, *Trixie*,
   kernel *current* from <https://www.armbian.com/orange-pi-zero-3/>.
   Check the board's support status on that page.
2. Verify it against the published SHA256 (and GPG signature):
   ```sh
   ws$ sha256sum -c Armbian_*.img.xz.sha
   ```
3. Write it to the SD card (Armbian Imager, balenaEtcher, or `dd`):
   ```sh
   ws$ xz -dc Armbian_*.img.xz | sudo dd of=/dev/sdX bs=4M conv=fsync status=progress
   ```
   The image already contains the bootloader (U-Boot) at the start of the
   card: nothing else to install for booting.

To build the image yourself instead (e.g. btrfs root filesystem), see
`system/armbian/README.md`: it lists the build customisations this board
needs.

## 3. First boot

1. Insert the card, plug Ethernet, then power on. First boot resizes the
   filesystem: wait 2-3 minutes.
2. Find the Pi's address in the router's DHCP lease list, and **create a
   DHCP reservation** for it right away (the front Apache and the firewall
   rules rely on a fixed LAN address).
3. Log in and go through the Armbian first-login wizard (default
   credentials `root` / `1234`): set a strong root password, create the
   admin user (same name as below), pick locale and timezone.
   ```sh
   ws$ ssh root@<pi-ip>
   ```

## 4. System update and base packages

```sh
pi$ sudo apt-mark hold linux-u-boot-orangepizero3-current   # self-built image only
pi$ sudo apt update && sudo apt full-upgrade -y
pi$ sudo apt install -y curl jq miniupnpc nftables rsync git unattended-upgrades
pi$ sudo dpkg-reconfigure -plow unattended-upgrades    # answer "Yes"
pi$ sudo hostnamectl set-hostname plug-and-host
pi$ sudo reboot
```

With a self-built image, hold the U-Boot package **before** the first
upgrade (see `system/armbian/README.md`): the stock one lacks the board
fixes.

## 5. Move the system to the USB SSD

With the SSD plugged in, run `armbian-install` and choose to boot from the
SD card with the system on the USB SSD. The H618 boot ROM cannot start
from USB, so the bootloader stays on the SD card (which then sees almost
no writes); everything else, including Docker data, ends up on the SSD.

```sh
pi$ sudo armbian-install
pi$ sudo reboot
pi$ findmnt /          # must show the SSD (/dev/sda*)
```

### Without an SSD (system and data on the SD card)

Large discards make the SD card stall the MMC host for minutes, and the
kernel then panics (`hung_task` on `mmc_rescan`), typically while copying
gigabytes. After deploying the repository (step 6):

```sh
pi$ sudo sed -i 's#\( / btrfs [^ ]*\)#\1,nodiscard#' /etc/fstab   # no online discard
pi$ sudo mount -o remount,nodiscard /
pi$ sudo cp /opt/plug-and-host/system/udev/*.rules /etc/udev/rules.d/
pi$ sudo udevadm control --reload && sudo udevadm trigger --action=change --subsystem-match=block
```

`fstrim.timer` (weekly) still trims, in chunks capped by the udev rule.

## 6. Deploy the repository

The scripts are run as root by systemd, so the tree must be owned by root
and not writable by the admin user.

```sh
ws$ rsync -a --exclude .env ./ <admin>@<pi-ip>:plug-and-host/
pi$ sudo mv ~/plug-and-host /opt/plug-and-host
pi$ sudo chown -R root:root /opt/plug-and-host
pi$ sudo chmod -R go-w /opt/plug-and-host
```

Reboot automatically after a kernel panic (unattended box):

```sh
pi$ sudo cp /opt/plug-and-host/system/sysctl/*.conf /etc/sysctl.d/
pi$ sudo systemctl restart systemd-sysctl
```

## 7. Admin account: SSH keys only

Copy your **public** key(s) to the Pi, then lock SSH down. Keep the
current session open and check a new key-based login before closing it.

```sh
ws$ scp ~/.ssh/id_ed25519.pub <admin>@<pi-ip>:keys.pub
pi$ sudo /opt/plug-and-host/scripts/setup-admin.sh <admin> ~/keys.pub
ws$ ssh <admin>@<pi-ip> sudo -n true && echo OK    # from a new terminal
```

From then on password logins and root logins are refused (see
`docs/remote-access.md`).

## 8. Docker

Official Docker repository for Debian (ARM64):

```sh
pi$ sudo install -m 0755 -d /etc/apt/keyrings
pi$ sudo curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
pi$ sudo chmod a+r /etc/apt/keyrings/docker.asc
pi$ echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] \
https://download.docker.com/linux/debian $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
    | sudo tee /etc/apt/sources.list.d/docker.list
pi$ sudo apt update
pi$ sudo apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
pi$ sudo docker run --rm hello-world
```

The admin user is deliberately **not** added to the `docker` group (that
group is root-equivalent); use `sudo docker …`.

## 9. Configuration

```sh
pi$ cd /opt/plug-and-host
pi$ sudo cp .env.example .env && sudo chmod 600 .env
pi$ sudo editor .env
```

At the owner's home (behind the existing Apache front server):

```sh
DEPLOY_MODE=behind-proxy
FRONTEND_PROXY_IPS=192.168.1.10/32
DDNS_ENABLED=no
```

Until the Gandi token exists, `CADDY_TLS=internal` serves the sites with
certificates from Caddy's local CA (browser warning); switch back to
`gandi` and `sudo docker compose up -d --force-recreate caddy` once
`GANDI_BEARER_TOKEN` is set.

Elsewhere: `DEPLOY_MODE=standalone`, and `DDNS_ENABLED=yes` only once the
sites are ready to receive traffic (see the migration plan).

## 10. Start the services

Firewall first, tested from your SSH session (rolled back after 60 s
unless you type `yes`), see `docs/firewall.md`:

```sh
pi$ sudo scripts/firewall.sh try
pi$ sudo cp system/systemd/plug-and-host-*.{service,timer} /etc/systemd/system/
pi$ sudo systemctl daemon-reload
pi$ sudo systemctl enable --now plug-and-host-firewall.service
pi$ sudo docker compose up -d --build
pi$ sudo systemctl enable --now plug-and-host-upnp.timer plug-and-host-ddns.timer
pi$ sudo systemctl enable --now plug-and-host-agora-check.timer
```

The last timer mails `AGORA_UPDATE_NOTIFY_EMAIL` when a new Agora-Project
version is out; upgrades are then tested and applied with
`scripts/agora-upgrade.sh` (`docs/agora-upgrade.md`).

Leave Debian's `nftables.service` disabled: its `flush ruleset` would
also wipe Docker's rules.

## 11. Checks

```sh
pi$ sudo docker compose ps
pi$ sudo docker compose logs caddy | grep -i certificate
pi$ systemctl list-timers 'plug-and-host-*'
pi$ journalctl -u 'plug-and-host-*' -n 50
```

## 12. Data

Fresh install: the Agora and WordPress installers run on first visit.
Migration from the old VPS: see `docs/migration.md`.

## Still to come

- Stable IPv6 address (no privacy addresses) for the router's IPv6 rule.
- Backups.
