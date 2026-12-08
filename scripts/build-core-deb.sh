#!/bin/bash
# Build hayato-core_<version>-1hayato1_<arch>.deb (and hayato-device-<device>.deb
# when hayato-devices is present) into $HAYATO_STAGE.
#
# Usage: build-core-deb.sh [OUTDIR]
set -euo pipefail
umask 022
. "$(dirname "$0")/lib.sh"

OUTDIR="${1:-$HAYATO_STAGE}"
VERSION="$(tr -d ' \t\r\n' <"$CORE_DIR/VERSION")"
PACKAGING_REVISION="1hayato1"
PKG_VERSION="${VERSION}-${PACKAGING_REVISION}"
DEB_ARCH="$(dpkg --print-architecture 2>/dev/null || echo "$DEBIAN_ARCH")"

PKG="$WORK_DIR/hayato-core-pkg"
rm -rf "$PKG"

install -d -m 0755 \
	"$PKG/usr/libexec/hayato/boot" \
	"$PKG/usr/libexec/hayato/check" \
	"$PKG/usr/sbin" \
	"$PKG/usr/local/sbin" \
	"$PKG/usr/share/keyrings" \
	"$PKG/etc/apt/keyrings" \
	"$PKG/etc/apt/sources.list.d" \
	"$PKG/etc/depthcharge-tools" \
	"$PKG/etc/initramfs-tools/conf.d" \
	"$PKG/etc/kernel/postinst.d" \
	"$PKG/etc/initramfs/post-update.d" \
	"$PKG/etc/systemd/journald.conf.d" \
	"$PKG/etc/systemd/system/sshd-keygen.service.d" \
	"$PKG/etc/systemd/system/tmp.mount.d" \
	"$PKG/etc/systemd/system/apt-daily.service.d" \
	"$PKG/etc/systemd/system/apt-daily-upgrade.service.d" \
	"$PKG/etc/systemd/system/man-db.service.d" \
	"$PKG/etc/sysctl.d" \
	"$PKG/etc/tmpfiles.d" \
	"$PKG/etc/udev/rules.d"

install -m 0644 "$CORE_DIR/VERSION" "$PKG/usr/libexec/hayato/VERSION"
for _b in "$CORE_DIR"/boot/*.sh; do
	[ -f "$_b" ] || continue
	install -m 0755 "$_b" "$PKG/usr/libexec/hayato/boot/$(basename "$_b")"
done
for _rt in lib.sh lib-disk.sh lib-cgpt.sh lib-dist.sh install-emmc.sh install-boot.sh install-kpart.sh migrate-live-sudoers.sh \
	make-kpart.sh backup-system.sh restore-system.sh wifi.sh check-system.sh check-core.sh hayato-apt.sh; do
	[ -f "$CORE_DIR/scripts/$_rt" ] && install -m 0755 "$CORE_DIR/scripts/$_rt" "$PKG/usr/libexec/hayato/$_rt"
done
install -m 0755 "$CORE_DIR/scripts/check-core.sh" "$PKG/usr/libexec/hayato/check/10-core.sh"
ln -sfn /usr/libexec/hayato/check-system.sh "$PKG/usr/sbin/check-system.sh"
ln -sfn /usr/libexec/hayato/hayato-apt.sh "$PKG/usr/sbin/hayato-apt"
ln -sfn /usr/libexec/hayato/check-system.sh "$PKG/usr/local/sbin/check-system.sh"
ln -sfn /usr/libexec/hayato/hayato-apt.sh "$PKG/usr/local/sbin/hayato-apt"

if [ -f "$CORE_DIR/apt/hayato-archive-keyring.gpg" ]; then
	install -m 0644 "$CORE_DIR/apt/hayato-archive-keyring.gpg" "$PKG/usr/share/keyrings/hayato-archive-keyring.gpg"
	install -m 0644 "$CORE_DIR/apt/hayato-archive-keyring.gpg" "$PKG/etc/apt/keyrings/hayato-archive-keyring.gpg"
fi
if [ -f "$CORE_DIR/apt/hayato-archive-keyring.asc" ]; then
	install -m 0644 "$CORE_DIR/apt/hayato-archive-keyring.asc" "$PKG/usr/share/keyrings/hayato-archive-keyring.asc"
fi
if [ -f "$CORE_DIR/apt/hayato.sources" ]; then
	install -m 0644 "$CORE_DIR/apt/hayato.sources" "$PKG/etc/apt/sources.list.d/hayato.sources"
fi

cat >"$PKG/etc/depthcharge-tools/config" <<'EOF'
[depthchargectl/write]
enable-system-hooks = False
EOF

cat >"$PKG/etc/systemd/zram-generator.conf" <<'EOF'
[zram0]
zram-size = min(ram / 2, 4096)
compression-algorithm = lz4
swap-priority = 100
EOF

printf 'RESUME=none\n' >"$PKG/etc/initramfs-tools/conf.d/resume"
printf 'COMPRESS=lz4\n' >"$PKG/etc/initramfs-tools/conf.d/hayato-compress"

cat >"$PKG/etc/systemd/journald.conf.d/90-hayato.conf" <<'EOF'
[Journal]
RuntimeMaxUse=16M
SystemMaxUse=64M
MaxRetentionSec=14day
Compress=yes
SyncIntervalSec=15m
EOF

cat >"$PKG/etc/systemd/system/tmp.mount.d/90-size.conf" <<'EOF'
[Mount]
Options=mode=1777,strictatime,nosuid,nodev,size=512M
EOF

cat >"$PKG/etc/sysctl.d/90-zram-emmc.conf" <<'EOF'
vm.swappiness = 160
vm.vfs_cache_pressure = 100
vm.page-cluster = 0
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = 125
vm.compaction_proactiveness = 0
vm.dirty_bytes = 67108864
vm.dirty_background_bytes = 16777216
vm.dirty_writeback_centisecs = 1500
EOF

cat >"$PKG/etc/sysctl.d/95-hayato-net.conf" <<'EOF'
net.ipv4.ping_group_range = 0 2147483647
EOF

cat >"$PKG/etc/tmpfiles.d/mglru.conf" <<'EOF'
w /sys/kernel/mm/lru_gen/min_ttl_ms - - - - 1000
EOF

cat >"$PKG/etc/udev/rules.d/60-io-scheduler.rules" <<'EOF'
ACTION=="add|change", KERNEL=="mmcblk[0-9]*|sd[a-z]", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="kyber"
ACTION=="add|change", KERNEL=="nvme[0-9]*n[0-9]*", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="none"
EOF

cat >"$PKG/etc/systemd/system/sshd-keygen.service.d/90-run-when-keys-are-missing.conf" <<'EOF'
[Unit]
ConditionFirstBoot=
ConditionPathExists=!/etc/ssh/ssh_host_ed25519_key
EOF

for _svc in apt-daily.service apt-daily-upgrade.service man-db.service; do
	cat >"$PKG/etc/systemd/system/${_svc}.d/90-ac-power.conf" <<'EOF'
[Unit]
ConditionACPower=true
EOF
done

# A drop-in cannot reset After= (systemd.unit(5)), so the unit is overridden
# whole: systemd's own without network.target (same text as rootfs-setup.sh).
cat >"$PKG/etc/systemd/system/systemd-user-sessions.service" <<'EOF'
# Hayato: systemd's unit without After=network.target, so greetd does not wait
# for NetworkManager (core/AGENTS.md "Boot-speed defaults").
[Unit]
Description=Permit User Sessions
Documentation=man:systemd-user-sessions.service(8)
After=remote-fs.target nss-user-lookup.target home.mount

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/lib/systemd/systemd-user-sessions start
ExecStop=/usr/lib/systemd/systemd-user-sessions stop
EOF

ln -sfn /dev/null "$PKG/etc/systemd/system/systemd-binfmt.service"
ln -sfn /dev/null "$PKG/etc/systemd/system/NetworkManager-wait-online.service"

# One source for the hook (scripts/zz-hayato-boot), shared with rootfs-setup.sh.
install -m 0755 "$CORE_DIR/scripts/zz-hayato-boot" "$PKG/etc/kernel/postinst.d/zz-hayato-boot"
install -m 0755 "$PKG/etc/kernel/postinst.d/zz-hayato-boot" "$PKG/etc/initramfs/post-update.d/zz-hayato-boot"
chmod -R go-w "$PKG"

INSTALLED_SIZE="$(du -sk --exclude=DEBIAN "$PKG" | cut -f1)"
mkdir -p "$PKG/DEBIAN" "$OUTDIR"
cat >"$PKG/DEBIAN/control" <<EOF
Package: hayato-core
Version: $PKG_VERSION
Architecture: $DEB_ARCH
Maintainer: Hayato <maintainers@hayato.org>
Installed-Size: $INSTALLED_SIZE
Section: admin
Priority: required
Depends: rsync, e2fsprogs, dosfstools, parted, kmod, initramfs-tools, gpgv
Recommends: cgpt, vboot-kernel-utils, depthcharge-tools
Homepage: https://github.com/Brunux/Hayato
Description: Hayato core runtime helpers, boot backends, system tuning, and APT configuration
 Pluggable boot backends (depthcharge, uefi, extlinux), live kernel/kpart upgrade
 hooks, backup/restore utilities, zram/MGLRU/kyber tuning, modular health checks,
 and the Hayato APT repository keyring.
EOF

# User-tunable files: apt keeps a local edit instead of overwriting it. The
# zz-hayato-boot hooks are deliberately not conffiles (they must track the
# package). Every Depends above is in packages/base.list, so dpkg -i at image
# build time never meets an unmet dependency.
: >"$PKG/DEBIAN/conffiles"
for _cf in /etc/systemd/zram-generator.conf /etc/sysctl.d/90-zram-emmc.conf \
	/etc/sysctl.d/95-hayato-net.conf \
	/etc/initramfs-tools/conf.d/resume /etc/initramfs-tools/conf.d/hayato-compress \
	/etc/systemd/journald.conf.d/90-hayato.conf /etc/systemd/system/tmp.mount.d/90-size.conf \
	/etc/depthcharge-tools/config /etc/apt/sources.list.d/hayato.sources; do
	[ -f "$PKG$_cf" ] && printf '%s\n' "$_cf" >>"$PKG/DEBIAN/conffiles"
done

cat >"$PKG/DEBIAN/postinst" <<EOF
#!/bin/sh
set -e
rm -f /etc/os-release
cat >/etc/os-release <<'OSREL'
PRETTY_NAME="Hayato $VERSION"
NAME="Hayato"
VERSION_ID="$VERSION"
VERSION="Hayato $VERSION"
ID=hayato
ID_LIKE=debian
HOME_URL="https://github.com/Brunux/Hayato"
BUG_REPORT_URL="https://github.com/Brunux/Hayato/issues"
LOGO=hayato
OSREL

cat >/etc/issue <<'ISSUE'
Hayato $VERSION · light. fast. fun.
\n · \l
ISSUE

# Debian's libpam reads /etc/pam.d only: copy a vendor-only service
# (systemd-user, polkit-1) once; an existing /etc file is kept.
for _v in /usr/lib/pam.d/*; do
	[ -f "\$_v" ] || continue
	[ -e "/etc/pam.d/\${_v##*/}" ] || install -m 0644 "\$_v" "/etc/pam.d/\${_v##*/}"
done
# Installed systems lose passwordless sudo on upgrade (owner decision round 2):
# the old 99-<user> file and any live-rule copy go, unless an account has no
# usable password (the script keeps it and warns). The live image is untouched.
/usr/libexec/hayato/migrate-live-sudoers.sh || true

# Superseded by the whole-unit override above (a drop-in cannot reset After=).
rm -f /etc/systemd/system/systemd-user-sessions.service.d/90-no-network-wait.conf
rmdir /etc/systemd/system/systemd-user-sessions.service.d 2>/dev/null || true

if [ -f /etc/debian-aarch64-revision ]; then
	sed -i "s|^version .*|version $VERSION|" /etc/debian-aarch64-revision
fi

if command -v systemctl >/dev/null 2>&1; then
	systemctl enable fstrim.timer >/dev/null 2>&1 || true
	systemctl disable e2scrub_reap.service e2scrub_all.timer >/dev/null 2>&1 || true
fi

_root_id="\$(stat -Lc %d:%i / 2>/dev/null || true)"
_pid1_id="\$(stat -Lc %d:%i /proc/1/root 2>/dev/null || true)"
if [ -n "\$_root_id" ] && [ -n "\$_pid1_id" ] && [ "\$_root_id" = "\$_pid1_id" ]; then
	command -v sysctl >/dev/null 2>&1 && sysctl --system >/dev/null 2>&1 || true
	command -v udevadm >/dev/null 2>&1 && udevadm control --reload-rules 2>/dev/null || true
	command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload 2>/dev/null || true
fi
exit 0
EOF
chmod 0755 "$PKG/DEBIAN/postinst"

rm -f "$OUTDIR"/hayato-core_*.deb
DEB="$OUTDIR/hayato-core_${PKG_VERSION}_${DEB_ARCH}.deb"
dpkg-deb --build --root-owner-group "$PKG" "$DEB" >/dev/null
log "hayato-core $VERSION -> $DEB"

if [ -n "${DEVICES_REPO:-}" ] && [ -x "$DEVICES_REPO/scripts/build-device-deb.sh" ]; then
	HAYATO_VERSION="$VERSION" DEVICE="$DEVICE" "$DEVICES_REPO/scripts/build-device-deb.sh" "$OUTDIR"
fi
