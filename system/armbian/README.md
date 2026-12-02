# Armbian build customisations

Files to copy into the `userpatches/` directory of an
[Armbian build framework](https://github.com/armbian/build) checkout to
build the Orange Pi Zero 3 image ourselves. Built with armbian/build
`73dae9a27` (trunk, 2026-11-30): U-Boot v2026.10, TF-A lts-v2.14.11.
All three fixes are confirmed on the board (30/11/2026, image 6.18.66):
U-Boot starts, reads `boot.scr` and `armbianEnv.txt` from btrfs, and the
system boots with its root on the `@` subvolume.
U-Boot reads the default subvolume (`@`), so `/boot/` is found as is.

| File | Why |
|------|-----|
| `userpatches/config/sources/families/sun50iw9.conf` | 1. Builds TF-A without the native H616 CPU_SUSPEND / SYSTEM_SUSPEND code added to trunk on 2026-11-20: on our board BL31 panics at setup (`PSCI: core 1 did not power down`, `PANIC in EL3`). A server never suspends. 2. Enables btrfs in U-Boot (`CONFIG_FS_BTRFS`, `CONFIG_CMD_BTRFS`) for a btrfs root filesystem. |
| `userpatches/u-boot/v2026.10-sunxi64/plug-and-host-btrfs-zstd-inline-padded.patch` | Recent kernels (7.3 on the build host) compress the whole zero-padded block of small files: the zstd frame of the 157-byte `armbianEnv.txt` declares 4096 bytes, and U-Boot fails with `zstd_decompress: failed to decompress: 70`. Without `armbianEnv.txt` the boot script falls back to `rootfstype=ext4 rootdev=/dev/mmcblk0p1 verbosity=1`: the root fs is not found and the kernel stays silent on the serial console. The patch decompresses inline extents into a full-sector buffer. |

All of this only matters for a self-built image, the btrfs parts only
for `ROOTFS_TYPE=btrfs`. The patch is tied to the U-Boot patch directory of
the family (`BOOTPATCHDIR`, here `v2026.10-sunxi64`): move it when
Armbian bumps U-Boot.

## Build

The Armbian build framework is the `build/` git submodule, pinned to the
commit these patches were validated with. To move to a newer Armbian:
`git -C build fetch --depth 1 origin main && git -C build checkout FETCH_HEAD`,
rebuild, test on the board, then commit the new submodule pointer.
`build/userpatches/` is ignored by the submodule: `system/armbian/userpatches/`
is the reference copy.

```sh
ws$ git submodule update --init build     # armbian/build, pinned commit
ws$ cd build
ws$ cp -r ../system/armbian/userpatches/. userpatches/
ws$ ./compile.sh build BOARD=orangepizero3 BRANCH=current RELEASE=trixie \
        BUILD_MINIMAL=yes BUILD_DESKTOP=no KERNEL_CONFIGURE=no \
        ROOTFS_TYPE=btrfs BTRFS_COMPRESSION=zstd
ws$ cd output/images
ws$ bmaptool create -o Armbian-*.img.bmap Armbian-*.img && xz -T0 -k Armbian-*.img
ws$ sudo bmaptool copy Armbian-*.img.xz /dev/mmcblk0
```

The build only writes the `.img`: regenerate the `.bmap` and `.xz`
after each build, otherwise `bmaptool` flashes the previous image.

Expected on the serial console (115200 8N1): the U-Boot banner, then
`Found U-Boot script /boot/boot.scr`, `armbianEnv.txt` loaded without a
`zstd_decompress` error, and the kernel boot.

## After the first boot: keep the patched U-Boot package

The image's `apt` sources include `apt.armbian.com`, whose
`linux-u-boot-orangepizero3-current` has none of the fixes above. The
first `apt full-upgrade` replaces our package with it. Its postinst does
not write the card (unless `FORCE_UBOOT_UPDATE=yes`), but
`/usr/lib/linux-u-boot-*/u-boot-sunxi-with-spl.bin` becomes the stock
one, which `armbian-install` (move to SSD) or `armbian-config` would
then write: TF-A panic and no btrfs. Reinstall ours and hold it:

```sh
ws$ scp output/debs/linux-u-boot-orangepizero3-current_*-<hash>.deb <pi>:/tmp/uboot.deb
pi$ sudo dpkg -i --force-downgrade /tmp/uboot.deb
pi$ sudo apt-mark hold linux-u-boot-orangepizero3-current
```

The kernel needs no patch: Armbian's own `linux-image-current-sunxi64`
updates are fine (6.18.65 from apt.armbian.com boots).
