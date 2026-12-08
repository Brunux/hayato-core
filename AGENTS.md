# AGENTS.md — `hayato-core`

## Scope
Hardware-agnostic and UI-agnostic Debian arm64 (`forky`) OS assembly, partition/bootloader
backends (`boot/`), system installation (`write-sd.sh`, `install-emmc.sh`), disk imaging & release
sanitization (`make-image.sh`, `make-release.sh`, `lib-dist.sh`), backup/restore, and core system
verification (`scripts/check-core.sh` -> `/usr/libexec/hayato/check/10-core.sh`).

Device trees, kernel recipes, board files, and SoC quirks belong in `hayato-devices`.
Wayland desktop, Rust `hayato` binaries, Sway configs, and themes belong in `hayato-desktop`.

## Sub-Project Discovery (`scripts/lib.sh`)
- `CORE_DIR`: parent directory of `scripts/lib.sh`.
- `DEVICES_REPO` resolves via `$HAYATO_DEVICES_DIR`, umbrella `../devices`, sibling `../hayato-devices`,
  or `$REPO_DIR/devices` (`DEVICE` skips `_template` and defaults to `google-asurada`).
- `DESKTOP_REPO` resolves via `$HAYATO_DESKTOP_DIR`, umbrella `../desktop`, sibling `../hayato-desktop`,
  or `$REPO_DIR/desktop`.
- On a booted device (`/usr/libexec/hayato/`), `lib.sh` falls back cleanly to `/etc/hayato/deviceinfo`
  and `/etc/hayato/kernel-cmdline.conf` so runtime tools work without source checkouts.
- Packaged Debian kernels (`kernels/*/package` -> `KERNEL_SOURCE_TYPE="debian-pkg"`) and packaged
  Hayato kernels (`linux-image-hayato-<flavor>`) resolve `KERNEL_RELEASE` and sync DTBs from
  `/usr/lib/linux-image-<ver>/` to `/boot/dtbs/` (`install-kernel.sh` at build time and
  `/etc/kernel/postinst.d/zz-hayato-boot` + `/etc/initramfs/post-update.d/zz-hayato-boot` after
  `apt upgrade` across all boot backends including `depthcharge`, which deduplicates consecutive
  postinst/initramfs triggers via `/run/hayato-boot-synced-<ver>` and forwards
  `TARGET_KERNEL_RELEASE` to `install-kpart.sh` as a hint only). The hook has one source,
  `scripts/zz-hayato-boot` (installed by `build-core-deb.sh` and `rootfs-setup.sh`): it syncs only
  the newest complete kernel, and **boot hooks never fail the package transaction** (a failed sync
  warns, leaves no stamp and exits 0, so `linux-image-*` stays configurable).
- On a booted device, root without `SUDO_USER` (package hooks, services) uses
  `BUILD_ROOT=/var/tmp/hayato`, and `HOME` may be unset; kpart backups live in
  `/var/lib/hayato/kpart-backups/` (newest two kept).
- In-place `.deb` distribution (`scripts/build-core-deb.sh`, `scripts/install-core.sh`,
  `scripts/hayato-apt.sh`, and `apt/`): `hayato-core` packages `/usr/libexec/hayato/`, tuning drop-ins,
  `zz-hayato-boot` hooks, `/usr/share/keyrings/hayato-archive-keyring.gpg`, and
  `/etc/apt/sources.list.d/hayato.sources` (Cloudsmith APT repository + GitHub Releases
  `hayato-apt upgrade-from-github` fallback). `make-release.sh` stages all target `.deb` packages
  alongside `<device>.img.xz` into `$OUTDIR` and records them in `SHA256SUMS`.
- `hayato-core` declares `Depends` for the tools its scripts need (each one must also be in
  `packages/base.list`, because the image build installs it with `dpkg -i` — including
  `linux-sysctl-defaults` so `--no-install-recommends` never drops `net.ipv4.ping_group_range`,
  `fq_codel`, `fs.protected_{symlinks,hardlinks,regular,fifos}`, or `vm.max_map_count`),
  `Recommends` the depthcharge tools, and lists user-tunable `/etc` files (zram, sysctl, resume,
  `hayato-compress`, journald, `tmp.mount`, depthcharge-tools, `hayato.sources`) in
  `DEBIAN/conffiles`; the `zz-hayato-boot` hooks are not conffiles.
- Signed upgrade chain: `hayato-apt upgrade-from-github` fails closed. It installs nothing unless
  `InRelease` verifies (`gpgv`, `gpg` fallback with `VALIDSIG`) against the shipped archive keyring,
  `Packages` matches the signed `Release` SHA256, and every `.deb` matches its signed `Packages`
  SHA256. `SHA256SUMS` is unsigned and only detects corruption. Release CI runs
  `hayato-apt build-repo --require-signature`, which dies unless `InRelease` exists and verifies
  against `apt/hayato-archive-keyring.gpg`: a published release always carries `InRelease`.

## Pluggable Boot Backend Contract (`boot/<type>.sh`)
Selected via `deviceinfo_boot_type` (`depthcharge` default, `uefi`, or `extlinux`):
- `boot_release <disk>`
- `boot_layout_create <disk>`
- `boot_layout_mount <disk> <mnt>`
- `boot_layout_umount <mnt>`
- `boot_write_fstab <mnt>`
- `boot_install <rootfs> <disk_or_out> [cmdline_extra]`
- `boot_update_running [args...]`

All `rsync -aHAX --delete` syncs into a `boot_layout_mount` target must exclude `/boot/efi`
so a mounted FAT32 ESP (`uefi`) is neither deleted (`EBUSY`) nor synced with POSIX metadata;
image/SD syncs (`sync_rootfs_to_mount` in `lib.sh`) sync `/` (`--exclude=/boot`) and `/boot/`
(`--exclude=/efi`) in two passes so Debian kernel hard links spanning `/` and a separate `/boot`
partition (`extlinux`/`depthcharge`) never trigger `EXDEV`, and `boot_install` populates `/boot` or
`/boot/efi` afterward.

Shared backend rules:
- Every backend boots the **newest complete kernel** (`boot_newest_kernel` in `lib.sh`: vmlinuz +
  initrd + modules, `sort -V`), whatever version a hook was called with; `update-initramfs -k all`
  runs newest first.
- `uefi` keeps one rollback slot, `hayato-prev.conf`, moved only when the active kernel changes; a
  repeated sync of the same kernel keeps it, and the ESP prune deletes only files neither entry
  references.
- `deviceinfo_dtb` is a glob with or without `.dtb` (normalised); uefi picks the first sorted match,
  extlinux pins one match with `FDT` and falls back to `FDTDIR`.
- `RESUME=yes|no` means the same on all backends (`boot_resume_args`).
- Disk rails live once in `scripts/lib-disk.sh` (all three backends): partitions are enumerated by
  the kernel (`lsblk -nrpo PATH`), never by a `${disk}[0-9]*` name glob; labels and mounts are
  re-checked before `mkfs`; "is this the running root?" goes through the block layer
  (`disk_holds_root`), not a name prefix.
- `boot_layout_umount` returns umount's status (only EXIT traps add `|| true`); any script that calls
  `boot_layout_mount` traps `boot_layout_umount` on EXIT.
- Every kpart write is read back and compared (`kpart_write_verified`); `install-kpart.sh` restores
  its backup when the compare fails.

Keep `lib-cgpt.sh` / ChromeOS GPT safeguards intact inside `boot/depthcharge.sh`: always resolve
partitions by `PARTN` + `PARTLABEL` (falling back to `/sys/block/<disk>/<part>/dev` + `mknod` and
`blkid -s PARTLABEL` when building loop images inside a container without a container-side `udevd`),
refuse mounted targets via `findmnt -rn -S`, require stopping `udisks2`, and never use `cgpt create -z`.

## Rootfs Staging & FHS Runtime Rules
- Never `rsync /` or chown existing `/` system trees recursively (preserves setuid bits and `root:root`
  `0755` on `/`, `/etc`, `/usr` required by `systemd-tmpfiles-setup`). Stage overlays under `/tmp/`
  chown'd `0:0` and copy interior entries with `(cd ... && cp -a . /)`.
- Destructive paths are bounded: `build-rootfs.sh` wipes only a `ROOTFS` strictly inside
  `WORK_DIR`, and `dist_sanitize` refuses `""` and `/`.
- Overlay order in `rootfs-setup.sh`: `/tmp/device-files` first, then `/tmp/ui-files`. Never hardcode
  board-specific services or IRQ pinning in `rootfs-setup.sh`. `build-rootfs.sh` fills
  `/tmp/device-files` with `stage_device_overlay` (`lib.sh`): hayato-devices' shared
  `devices/_common/files` first, minus the board's `no-common` paths, then the board's `files/` on
  top. It mirrors `stage_device_files` in `lib-devices.sh`, so the image and the `hayato-device`
  `.deb` carry the same files; change both together.
- Install runtime helpers under `/usr/libexec/hayato/` (`install-emmc.sh`, `install-boot.sh`,
  `install-kpart.sh`, `make-kpart.sh`, `backup-system.sh`, `restore-system.sh`, `boot/`, `lib*.sh`,
  and modular checks under `/usr/libexec/hayato/check/{10-core,20-device,30-desktop}.sh`), with
  `/usr/local/sbin/check-system.sh -> /usr/libexec/hayato/check-system.sh`.
- Primary live-to-disk installation runs in pure Rust via `hayato installer` (`hayato installer apply`
  in `hayato-desktop`); `scripts/install-emmc.sh` is kept intact in `/usr/libexec/hayato/` as a
  manual/debug fallback for Hayato, while `scripts/install-boot.sh` (`boot_update_running`) handles
  post-upgrade boot sync across `depthcharge`, `uefi`, and `extlinux`.
- Multi-core compression & imaging: `packages/base.list` ships `pigz` and `lz4` so
  `backup-system.sh` (`gpg -z 0` when encrypted to avoid single-threaded double-compression) and
  `restore-system.sh` (`$DECOMPRESS` + `--occurrence=1` for fstab UUID peeks) saturate all CPU
  cores; `make-image.sh` trims the mounted root (`fstrim`) before unmount and `make-release.sh`
  uses `xz -T0 --memlimit-compress=70% -6`; fresh ext4 targets use `-m 1 -E lazy_itable_init=0,lazy_journal_init=0`,
  mount with `noatime,commit=60`, populate with `rsync --inplace`, and generate `fstab` with
  `defaults,noatime,commit=60` on `/` and `noatime` on `/boot` and `/boot/efi`.
- Boot, RAM, I/O & power defaults (`rootfs-setup.sh` and `build-core-deb.sh`, kept strictly in
  sync): initramfs uses `COMPRESS=lz4` (`/etc/initramfs-tools/conf.d/hayato-compress`); zram uses
  `zram-size = min(ram / 2, 4096)` with `vm.swappiness = 160` and `vm.dirty_writeback_centisecs = 1500`;
  journald is capped (`RuntimeMaxUse=16M`, `SystemMaxUse=64M`, `MaxRetentionSec=14day`,
  `SyncIntervalSec=15m`) and `/tmp` tmpfs is capped at `512M`; udev sets `kyber` on eMMC/SD/USB
  flash (`mmcblk[0-9]*|sd[a-z]`) and `none` on NVMe (`nvme[0-9]*n[0-9]*`); `fstrim.timer` is
  enabled, `systemd-binfmt.service` and `NetworkManager-wait-online.service` are masked,
  `e2scrub_reap.service` and `e2scrub_all.timer` are disabled, and `apt-daily.service`,
  `apt-daily-upgrade.service`, and `man-db.service` carry `ConditionACPower=true` drop-ins.
  `systemd-user-sessions.service` drops `network.target` from `After=` via a whole-unit override
  (a drop-in cannot reset a dependency list, systemd.unit(5); keep both copies identical);
  `check-core.sh` asserts the live `After=` list.
- Debian's libpam reads `/etc/pam.d` only: `rootfs-setup.sh` and the `hayato-core` postinst copy
  every vendor-only service from `/usr/lib/pam.d` (`systemd-user`, `polkit-1`) and keep existing
  `/etc` files; `check-core.sh` warns on any service left in the vendor directory alone.
- `openvpn.service` stays disabled (NetworkManager's plugin runs `openvpn` itself).

## Sudo and default-password policy (owner decision, 2026-11-28)
- Passwordless sudo is for the **live image only**. It lives in exactly one drop-in,
  `/etc/sudoers.d/90-hayato-live` (mode `0440`, rule `%sudo ALL=(ALL) NOPASSWD:ALL`), written by
  `rootfs-setup.sh`. Never write NOPASSWD anywhere else, and never into an installed target.
- Every installer removes it from the target (`drop_live_sudoers <root>` in `lib.sh`, which also
  removes a legacy `99-<user>` file whose only rule is that line) and sets the user's own password,
  so Debian's `%sudo ALL=(ALL:ALL) ALL` applies. `install-emmc.sh` asks the password on the terminal
  (or reads `INSTALL_PASSWORD_FILE`) before erasing anything and refuses an empty one or the live
  default `debian` (`check_install_password`).
- `/etc/hayato/default-password` (root:root `0644`, a one-line comment) means "the account still
  has the live passwordless/default login". `rootfs-setup.sh` defaults `USERPASS` to empty
  (`passwd -d` so the live user `brunux` logs in by pressing Enter) and creates the marker
  whenever `USERPASS` is empty or `debian`. Installers never copy it to a target
  (`install-emmc.sh` removes it from the copy and writes a JSON `/etc/hayato/installation` marker
  matching the Rust installer), and Settings' "Change password" (hayato-desktop) deletes it after a
  successful `chpasswd`. The Settings SSH warning and Setup Assistant Finish guard read it.
- Upgrades migrate older installs: the `hayato-core` postinst runs `migrate-live-sudoers.sh`, which,
  only when `/etc/hayato/installation` exists, removes every `sudoers.d` file whose only rule is the
  live rule (the legacy `99-<user>` included). Safety rail: if a member of `sudo` (or the `99-<user>`
  account) has no usable password (shadow hash empty, `!` or `*`), the file is kept with a warning,
  and `check-core.sh` WARNs instead of failing.
- Threat model: the live image is a disposable demo with passwordless `brunux` login and `ssh` off;
  an installed system stores Wi-Fi PSKs, SSH keys and a trust store, so a user-level compromise
  must not be root without a prompt. Settings warns before enabling SSH while the default password
  is set (hayato-desktop). `check-core.sh` fails an installed system (`/etc/hayato/installation`)
  whose sudo still runs without a password.

## Health checks (`check-system.sh`, `check-core.sh`)
- Run as root, `check-system.sh` re-execs as the owner of any `wayland-N` or `sway-ipc.*.sock`
  socket under `/run/user/<uid>` (swayfx uses `wayland-1`/`-2`) and passes `--summary` through;
  with no session it skips the desktop witness with one INFO line instead of reporting `/root`.
- A probe that needs a root-only file uses `asroot` guarded by `PRIV` and says SKIP when it cannot
  look; it never reports OK for a read that silently failed.

## Release Sanitization (`lib-dist.sh` & `make-release.sh`)
- `make-release.sh` must strip host secrets, Wi-Fi PSKs, SSH host keys, `machine-id`, and build caches
  via `lib-dist.sh` before producing the sanitized `<device>.img.xz` release image and `SHA256SUMS`.
  Keep `core/VERSION` synced with `desktop/VERSION` on releases.
- The agent's configuration is product, not state: keep `/home/*/.config/opencode/opencode.json` and
  `AGENTS.md`, and strip only `service.json`/`auth.json`. Excluding the whole directory shipped an
  image whose OpenCode never started `hayato mcp`.
- Every path `DIST_EXCLUDES`/`dist_sanitize` strips is also asserted by `dist_assert_clean` (file or
  non-empty directory fails), with a `tests/test-dist.sh` rejection case. That covers agent
  credentials, shell histories, Connect identity/trust (`~/.local/share/hayato/connect`,
  `~/.config/hayato/connect`), Cassette's `spotify.json`, keyrings, `/root/.cache`/`.local` and journal
  files. Chromium is kept only as the shipped seed (`First Run`, `Local State`,
  `Default/Preferences`, via `+ ` rules). Home entries outside `DIST_HOME_ALLOW` are named as a warning.
- `make-release.sh` clears its own outputs (`*.deb`, `SHA256SUMS`, `<device>.img.xz`) in `$OUTDIR`
  before staging, so a reused directory never publishes a stale package.
- The build states `umask 022` (`build.sh`, `build-rootfs.sh`): a desktop user's `0002` reaches
  debootstrap and makes `/`, `/etc` and `/usr` `0775`, which `systemd-tmpfiles-setup` refuses to
  accept as the FHS layout.

## Tests (`tests/`)
- `bash tests/run.sh` runs the dependency-free shell suites for `lib.sh` (device discovery, kernel
  metadata, boot cmdline), `lib-dist.sh` (sanitization and leak checks), `lib-cgpt.sh` (GPT geometry,
  partition resolution, fstab, sudo policy helpers), `check-system.sh` (arguments and the
  root-to-session re-exec, with `id`/`su` shimmed), `wifi.sh` (profile import/export) and
  `hayato-apt.sh` (a throwaway GPG key signs a repository; tampered `.deb`/`Packages`/`InRelease`
  and wrong-key cases must fail). Block devices, `cgpt`/`parted`,
  `install -o root` and `need_root` are shimmed, so the suite runs unprivileged.
- `tests/test-boot.sh` is the boot witness: the backend contract, `boot_newest_kernel`, a repeated
  uefi sync keeping the previous kernel, fake-layout `boot_layout_create`/`mount`/`umount`/`fstab`
  runs for `uefi` and `extlinux`, the `zz-hayato-boot` hook (`-k all` ordering, stamp,
  failure exits 0), `lib-disk.sh` rails and the verified kpart write. Each boot backend keeps a
  `boot_install` witness there.
- `tests/test-backup-restore.sh` covers `backup-system.sh` -> `restore-system.sh` round-trip
  verification (`SHA256SUMS`, `fstab` UUIDs, AlternateLBA sector count, `tar -d`), and runs an
  end-to-end loop-device restore in CI as root.
- `install-emmc.sh` reuses `HAYATO_REGEN_EXCLUDES` from `lib.sh`, excludes `$BUILD_ROOT`, and syncs
  `/` (`--one-file-system --exclude=/boot`) and `/boot/` (`--one-file-system --exclude=/efi`) in
  two passes.
- `check-system.sh` whitelists WirePlumber's lazy-UPower `NameHasNoOwner` error line in the
  boot journal count (`tests/test-check-system.sh`).
- `.github/workflows/core.yml` and `./build.sh validate` run it; add a case there when a helper in
  those files gains a branch that a boot, image or Wi-Fi failure could hit.

## Encrypted Backups (`BACKUP_ENCRYPT=gpg`)
- `backup-system.sh` defaults to unencrypted `.tar.gz` archives (`BACKUP_ENCRYPT=none`) and supports
  opt-in `BACKUP_ENCRYPT=gpg` (AES-256 symmetric GPG). The passphrase is read once from `/dev/tty`
  or `BACKUP_PASSPHRASE_FILE` into a `0600` trap-cleaned temp file — never passed on `argv`.
- `restore-system.sh` auto-detects `*-rootfs.tar.gz.gpg`, verifies `SHA256SUMS` before decrypting,
  and streams decryption directly into `tar` for both extraction and `DEEP=yes` verification
  (`tests/test-backup-restore.sh`).
