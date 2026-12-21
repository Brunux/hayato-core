# `hayato-core` (Hayato OS 0.8.0)

Hardware- and desktop-agnostic Debian `arm64` (`forky`) rootfs assembly, pluggable boot backends, signed APT repository tooling, encrypted backup/restore, sanitized release imaging, and core system diagnostics for [Hayato](https://github.com/Brunux/Hayato).

## At a Glance

| Area | Path | Responsibility |
|---|---|---|
| Boot backends | `boot/{depthcharge,uefi,extlinux}.sh` | Pluggable partitioning, fstab, boot installation, and live boot sync |
| Base packages | `packages/base.list` | Minimal Debian `forky` system package set (systemd, NM, SSH, zram, audio, diagnostics) |
| APT & keyring | `apt/`, `scripts/hayato-apt.sh` | Cloudsmith repository config, signed metadata builder, fail-closed GitHub upgrades |
| OS assembly | `scripts/build.sh`, `build-rootfs.sh`, `rootfs-setup.sh` | End-to-end build, debootstrap, overlay staging, zram/sysctl/journald defaults |
| Packaging | `scripts/build-core-deb.sh`, `install-core.sh` | Builds and installs `hayato-core_<ver>-1hayato1_<arch>.deb` |
| Disk & imaging | `scripts/write-sd.sh`, `make-image.sh`, `make-release.sh` | Bootable media, trimmed raw images, sanitized `.img.xz` + `SHA256SUMS` |
| Backup & restore | `scripts/backup-system.sh`, `restore-system.sh` | Multi-core portable backups with optional AES-256 GPG encryption |
| Live boot sync | `scripts/install-boot.sh`, `install-kpart.sh`, `zz-hayato-boot` | Kernel/initramfs postinst hooks and manual boot refresh |
| Health checks | `scripts/check-system.sh`, `check-core.sh` | Dispatches `10-core.sh`, `20-device.sh`, and `30-desktop.sh` witnesses |
| Shared libraries | `scripts/lib.sh`, `lib-disk.sh`, `lib-cgpt.sh`, `lib-dist.sh` | Sub-repo discovery, disk safety rails, ChromeOS GPT, release sanitization |
| Policy migration | `scripts/migrate-live-sudoers.sh` | Strips legacy passwordless sudo drop-ins on upgraded installs |

## Pluggable Boot Backends (`boot/`)

Selected automatically via `deviceinfo_boot_type` in `hayato-devices`:

| Backend | Target Hardware | Layout & Bootloader |
|---|---|---|
| `boot/depthcharge.sh` | ChromeOS ARM64 (`google-asurada`, `google-kukui`) | `cgpt` GPT (`pmOS_kernel` 128 MiB `-S 1 -T 5 -P 10`, `pmOS_boot` 512 MiB `ext2`, `pmOS_root` `ext4`) + signed FIT via `depthchargectl` |
| `boot/uefi.sh` | Generic ARM64 UEFI laptops, desktops & VMs | GPT ESP (`hayato_efi`, FAT32, default 512 MiB) + `hayato_root` (`ext4`) + `systemd-boot` with one rollback slot (`hayato-prev.conf`) |
| `boot/extlinux.sh` | Generic ARM64 U-Boot SBCs | GPT `hayato_boot` (default start `16 MiB`, size 512 MiB, `ext2`) + `hayato_root` (`ext4`) + `/boot/extlinux/extlinux.conf` |

Every backend implements the uniform `boot_*` contract:

- `boot_release <disk>`
- `boot_layout_create <disk>`
- `boot_layout_mount <disk> <mnt>`
- `boot_layout_umount <mnt>`
- `boot_write_fstab <mnt>`
- `boot_install <rootfs> <disk_or_out> [cmdline_extra]`
- `boot_update_running [args...]`

All three backends share disk safety rails in `scripts/lib-disk.sh`: kernel-enumerated partition lookup (`lsblk -nrpo PATH`), explicit label and mount re-checks before `mkfs`, `udisks2` refusal, and block-layer root checks. `boot/extlinux.sh` also exposes an optional `boot_flash_spl` hook for future SoCs requiring raw SPL writes.

> [!NOTE]
> Every backend boots the newest complete kernel (`vmlinuz-*` + `initrd.img-*` + modules, sorted with `sort -V`). The shared `scripts/zz-hayato-boot` hook runs under both `/etc/kernel/postinst.d/` and `/etc/initramfs/post-update.d/` and never fails an `apt` transaction—a failed sync warns and exits `0`.

## APT Repository & Upgrades (`hayato-apt`)

`hayato-core` installs `/usr/share/keyrings/hayato-archive-keyring.gpg` and `/etc/apt/sources.list.d/hayato.sources` (Cloudsmith `debian/forky`) alongside `scripts/hayato-apt.sh`:

```sh
# Inspect configured repository status
hayato-apt status

# Enable or disable the Hayato APT source
hayato-apt enable
hayato-apt disable

# Build signed APT metadata from staged .deb packages (CI requires signature)
hayato-apt build-repo --require-signature /path/to/debs

# Fail-closed upgrade from GitHub Releases (verifies InRelease -> Release -> Packages -> .deb)
hayato-apt upgrade-from-github
hayato-apt upgrade-from-github --tag v0.8.0 --dry-run
```

> [!IMPORTANT]
> `hayato-apt upgrade-from-github` fails closed: it installs nothing unless `InRelease` verifies against the shipped archive keyring (`gpgv`, or `gpg` fallback with `VALIDSIG`), `Packages` matches the signed `Release` SHA-256, and every `.deb` matches its signed `Packages` SHA-256.

## Release Imaging & Installation

`scripts/make-release.sh` sanitizes the rootfs via `scripts/lib-dist.sh` (stripping Wi-Fi PSKs, SSH host keys, `machine-id`, histories, keyrings, and session credentials while asserting cleanliness with `dist_assert_clean`), trims the mounted root (`fstrim`), compresses with `xz -T0 --memlimit-compress=70% -6`, stages target `.deb` packages, and writes `SHA256SUMS`:

```sh
# Build the full pipeline for a target (does not write a block device)
DEVICE=google-asurada ./scripts/build.sh

# Write a bootable SD card or USB stick
DEVICE=google-asurada ./scripts/write-sd.sh /dev/mmcblk1

# Create a sanitized release directory (<device>.img.xz, *.deb, SHA256SUMS)
DEVICE=google-asurada ./scripts/make-release.sh /tmp/release-asurada

# Refresh the running system's boot partition / entry
CONFIRM=yes /usr/libexec/hayato/install-boot.sh
```

> [!WARNING]
> Live-to-disk installation runs primarily in pure Rust via `hayato installer`. `scripts/install-emmc.sh` remains under `/usr/libexec/hayato/` strictly as a manual/debug fallback and requires `CONFIRM=yes` plus a non-empty user password (never the live default).

## Backup & Restore

`scripts/backup-system.sh` writes portable `.tar.gz` archives (using `pigz` for multi-core compression), raw GPT dumps, the booted kernel partition image (on Depthcharge systems), `README.md`, and `SHA256SUMS`. It refuses to write onto the root filesystem it is backing up.

```sh
# Unencrypted backup to a mounted removable drive
sudo /usr/libexec/hayato/backup-system.sh /mnt/backup/hayato-backup

# Encrypted backup (AES-256 symmetric GPG; passphrase prompted on /dev/tty or via file)
BACKUP_ENCRYPT=gpg sudo /usr/libexec/hayato/backup-system.sh /mnt/backup/hayato-backup

# Verify and restore onto an unmounted target disk from live media
CONFIRM=yes DEEP=yes sudo /usr/libexec/hayato/restore-system.sh /mnt/backup/hayato-backup /dev/mmcblk0
```

| Env Variable | Script | Description |
|---|---|---|
| `BACKUP_ENCRYPT` | `backup-system.sh` | `none` (default) or `gpg` (AES-256 symmetric) |
| `BACKUP_PASSPHRASE_FILE` | both | Readable file supplying the passphrase (never passed on `argv`) |
| `TARGET` | `restore-system.sh` | Target whole disk (default `/dev/mmcblk0`; also positional arg 2) |
| `CONFIRM=yes` | `restore-system.sh`, `install-boot.sh` | Required safety guard; disables silent writes |
| `VERIFY=no` | `restore-system.sh` | Skip `SHA256SUMS` verification (not recommended) |
| `DEEP=yes` | `restore-system.sh` | Run `tar -d` comparison against unpacked filesystems |
| `ROOT_UUID` / `BOOT_UUID` | `restore-system.sh` | Override UUIDs extracted from archived `/etc/fstab` |

## Common Environment Variables

| Variable | Default | Purpose |
|---|---|---|
| `DEVICE` | `google-asurada` | Target codename discovered in `hayato-devices` (skips `_template`) |
| `UI` | `sway` | Desktop profile from `hayato-desktop` |
| `BUILD_ROOT` | `~/.cache/debian-aarch64` | Staging/cache workspace (`/var/tmp/hayato` on booted hosts as root without `SUDO_USER`) |
| `SKIP_KERNEL_BUILD` | `no` | Set `yes` in `build.sh` to reuse staged kernel artifacts |
| `SKIP_DESKTOP_BUILD` | `no` | Set `yes` in `build.sh` to reuse staged compositor/workstyle/`hayato` packages |
| `SKIP_CARGO_BUILD` | `no` | Set `yes` to reuse release Cargo binaries in `hayato-desktop`'s `build-hayato.sh` |
| `RESUME` | unset | `yes`/`no` toggle applied consistently across all boot backends |

## Testing & Verification

```sh
# Run all 9 dependency-free core unit test suites
bash tests/run.sh

# Run shell syntax check and ShellCheck (matches CI severity)
for f in scripts/*.sh boot/*.sh; do bash -n "$f"; done
shellcheck -S warning scripts/*.sh boot/*.sh

# Run core health checks directly (or full modular suite via check-system.sh)
./scripts/check-core.sh
/usr/local/sbin/check-system.sh --summary
```

`tests/run.sh` executes `test-apt.sh`, `test-backup-restore.sh`, `test-boot.sh`, `test-cgpt.sh`, `test-check-system.sh`, `test-dist.sh`, `test-lib.sh`, `test-policy.sh`, and `test-wifi.sh`. Root-level loop-device backup/restore verification runs in `.github/workflows/core.yml` via `sudo bash tests/test-backup-restore.sh`.
