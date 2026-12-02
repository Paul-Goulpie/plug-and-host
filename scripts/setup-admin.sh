#!/usr/bin/env bash
# Create the non-root administration account and restrict SSH to key-only
# authentication.
#
# Usage: sudo scripts/setup-admin.sh <username> <authorized_keys_file>
#
# The account gets no usable password: it can only log in with one of the
# given SSH keys, and uses passwordless sudo. Password authentication is
# disabled only after the keys are installed, to avoid locking you out.
set -euo pipefail

SSH_GROUP=ssh-users
REPO_DIR=$(cd "$(dirname "$0")/.." && pwd)
SSHD_DROPIN_SRC="$REPO_DIR/system/ssh/00-plug-and-host.conf"
SSHD_DROPIN_DST=/etc/ssh/sshd_config.d/00-plug-and-host.conf

die() { echo "error: $*" >&2; exit 1; }

[[ $# -eq 2 ]] || die "usage: $0 <username> <authorized_keys_file>"
user=$1
keys_file=$2

[[ $EUID -eq 0 ]] || die "must be run as root"
[[ $user =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "invalid username: $user"
[[ $user != root ]] || die "the admin account must not be root"
[[ -r $keys_file ]] || die "cannot read $keys_file"

# Keep only valid public keys; refuse to continue without at least one.
valid_keys=$(mktemp)
trap 'rm -f "$valid_keys"' EXIT
while IFS= read -r line; do
    [[ -z $line || $line == \#* ]] && continue
    if ssh-keygen -l -f /dev/stdin <<<"$line" >/dev/null 2>&1; then
        echo "$line" >>"$valid_keys"
    else
        echo "warning: skipping invalid key line" >&2
    fi
done <"$keys_file"
[[ -s $valid_keys ]] || die "no valid SSH public key in $keys_file"

# Account and groups.
getent group "$SSH_GROUP" >/dev/null || groupadd --system "$SSH_GROUP"
if id "$user" >/dev/null 2>&1; then
    usermod -aG "sudo,$SSH_GROUP" "$user"
else
    useradd --create-home --shell /bin/bash --groups "sudo,$SSH_GROUP" "$user"
fi
# '*' = no valid password (no console or SSH password login), without the
# '!' lock marker that would make sshd refuse key logins on some setups.
usermod -p '*' "$user"

# Passwordless sudo, since the account has no password.
sudoers=/etc/sudoers.d/90-plug-and-host-$user
echo "$user ALL=(ALL) NOPASSWD:ALL" >"$sudoers.tmp"
chmod 440 "$sudoers.tmp"
visudo -cf "$sudoers.tmp" >/dev/null || die "generated sudoers file is invalid"
mv "$sudoers.tmp" "$sudoers"

# Authorized keys.
home=$(getent passwd "$user" | cut -d: -f6)
install -d -m 700 -o "$user" -g "$user" "$home/.ssh"
install -m 600 -o "$user" -g "$user" "$valid_keys" "$home/.ssh/authorized_keys"

# SSH hardening: validate before reloading.
install -D -m 644 "$SSHD_DROPIN_SRC" "$SSHD_DROPIN_DST"
if ! sshd -t; then
    rm -f "$SSHD_DROPIN_DST"
    die "sshd configuration test failed; hardening not applied"
fi
systemctl reload ssh 2>/dev/null || systemctl reload sshd

echo "Admin account '$user' ready ($(wc -l <"$valid_keys") key(s))."
echo "Test a new SSH session as '$user' BEFORE closing this one."
