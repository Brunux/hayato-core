# `hayato-core`

Hardware- and desktop-agnostic Debian `arm64` (`forky`) OS assembly, pluggable bootloader
backends, APT repository management (`hayato-apt`), backup/restore, release imaging, and core
system diagnostics for [Hayato](https://github.com/Brunux/Hayato).

## Architecture

- `boot/` — Pluggable bootloader backends selected via `deviceinfo_boot_type`:

| Backend | Target Hardware | Partitioning & Boot Mechanism |
|---|---|---|
| `boot/depthcharge.sh` | ChromeOS ARM64 (`google-asurada`, `google-kukui`) | `cgpt` GPT + signed `vbutil_kernel` ChromeOS kernel partition (`kpart`) |
| `boot/uefi.sh` | Generic ARM64 UEFI laptops, desktops & VMs | GPT EFI System Partition (`FAT32`) + `systemd-boot` |
| `boot/extlinux.sh` | Generic ARM64 U-Boot SBCs | GPT rootfs + `/boot/extlinux/extlinux.conf` |

- `packages/base.list` — Minimal Debian `forky` base package set (systemd, NetworkManager, SSH, zram, `e2fsprogs`, `dosfstools`, `parted`, `rsync`, `initramfs-tools`, `gpgv`).
- `scripts/build.sh` — Top-level orchestrator chaining host deps, device kernel build, desktop staging, rootfs assembly, and bootable image creation.
- `scripts/build-rootfs.sh` & `scripts/rootfs-setup.sh` — Debootstraps Debian `arm64`, merges `core`/`desktop`/`devices` package lists and file overlays, enables zram/journald/sysctl tuning, and installs `/usr/libexec/hayato/`.
- `scripts/hayato-apt.sh` & `scripts/build-core-deb.sh` — Manages the signed Hayato Cloudsmith APT repository (`debian/forky`), generates signed `Packages`/`Release`/`InRelease`/`Release.gpg` metadata (`build-repo --require-signature`), provides `upgrade-from-github` fallback, and builds the `hayato-core_*.deb` package (including `/etc/kernel/postinst.d/zz-hayato-boot`).
- `scripts/write-sd.sh`, `scripts/install-boot.sh`, `scripts/make-image.sh`, `scripts/make-release.sh` — Disk layout, boot partition updates, and sanitized `.img.xz` + `SHA256SUMS` release artifact builders (`scripts/install-emmc.sh` remains as the manual/debug fallback for pure-Rust `hayato installer`).
- `scripts/backup-system.sh` & `scripts/restore-system.sh` — Encrypted/portable system backup and restore helpers.
- `scripts/check-system.sh` & `scripts/check-core.sh` — Runs `10-core.sh` plus optional `20-device.sh` and `30-desktop.sh` witnesses.

## Common Environment Variables

- `DEVICE` — Target codename from `hayato-devices` (default: `google-asurada`).
- `UI` — Desktop profile from `hayato-desktop` (default: `sway`).
- `BUILD_ROOT` — Output/staging workspace directory (defaults under `~/.cache/debian-aarch64`).
- `SKIP_CARGO_BUILD=yes` — Reuse already-built release binaries when re-packaging `.deb`s or images.

## Testing & Verification

```sh
# Run all core unit tests (APT repo/signing, boot backends, cgpt, disk safety, backup/restore, policy)
./tests/run.sh

# Lint shell scripts
shellcheck -S error scripts/*.sh boot/*.sh

# Run live core system health checks on a Hayato host
./scripts/check-core.sh
```
