#!/bin/bash
# Unit tests for scripts/lib.sh: device discovery, kernel metadata and the
# boot command line. Everything runs against throwaway mock trees so the
# maintainer's checkout and build root are never touched.
set -u
cd "$(dirname "$0")/.." || exit 1
. tests/harness.sh

ROOT="$(pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# make_device <repo-root> <device> <boot-type> <arch>
# A minimal devices repository with one source-built kernel flavor.
make_device() {
	local repo="$1" dev="$2" boot="$3" arch="$4"
	mkdir -p "$repo/devices/$dev" "$repo/kernels/arm64-mainline"
	printf 'arm64-mainline\n' >"$repo/devices/$dev/kernel"
	printf 'deviceinfo_codename="%s"\ndeviceinfo_arch="%s"\ndeviceinfo_boot_type="%s"\n' \
		"$dev" "$arch" "$boot" >"$repo/devices/$dev/deviceinfo"
	printf '6.12.28\n' >"$repo/kernels/arm64-mainline/version"
	printf 'CONFIG_LOCALVERSION="-hayato"\nCONFIG_PREEMPT=y\n' \
		>"$repo/kernels/arm64-mainline/base.config"
}

# --- boot type, architecture and kernel metadata --------------------------
REPO_A="$TMP/repo-a"
make_device "$REPO_A" mock-depth depthcharge aarch64
printf 'quiet   loglevel=2\nroot=PARTUUID=abcd-ef01\n' \
	>"$REPO_A/devices/mock-depth/kernel-cmdline.conf"
printf '# early modules\nnvme\nphy-rockchip\n' \
	>"$REPO_A/devices/mock-depth/modules-initfs"
printf 'deviceinfo_boot_size_mib="768"\ndeviceinfo_boot_filesystem="vfat"\n' \
	>>"$REPO_A/devices/mock-depth/deviceinfo"

(
	export BUILD_ROOT="$TMP/build-a"
	export HAYATO_DEVICES_DIR="$REPO_A"
	export DEVICE=mock-depth
	# shellcheck disable=SC1091
	. "$ROOT/scripts/lib.sh"

	assert_eq "depthcharge" "$BOOT_TYPE" "boot type comes from deviceinfo"
	assert_eq "$ROOT/boot/depthcharge.sh" "$BOOT_BACKEND" "boot backend follows the boot type"
	assert_eq "aarch64" "$ARCH" "device architecture is exported"
	assert_eq "arm64" "$KERNEL_ARCH" "aarch64 maps to the arm64 kernel architecture"
	assert_eq "source" "$KERNEL_SOURCE_TYPE" "a base.config kernel is source-built"
	assert_eq "arm64-mainline" "$KERNEL_FLAVOR" "kernel flavor comes from the device"
	assert_eq "6.12.28-hayato" "$KERNEL_RELEASE" "release is version plus CONFIG_LOCALVERSION"
	assert_eq "768" "$BOOT_SIZE_MIB" "boot size comes from deviceinfo"
	assert_eq "vfat" "$BOOT_FS" "boot filesystem comes from deviceinfo"
	assert_contains "$KERNEL_CMDLINE" "quiet" "device kernel cmdline is read"
	assert_contains "$KERNEL_CMDLINE" "root=PARTUUID=abcd-ef01" "cmdline keeps the root argument"
	assert_eq "nvme phy-rockchip " "$INITFS_MODULES" "initfs modules drop comments and join lines"
)

# --- unsupported architecture is refused loudly ---------------------------
REPO_BAD="$TMP/repo-bad"
make_device "$REPO_BAD" mock-bad uefi mips
out="$(
	(
		export BUILD_ROOT="$TMP/build-bad"
		export HAYATO_DEVICES_DIR="$REPO_BAD"
		export DEVICE=mock-bad
		# shellcheck disable=SC1091
		. "$ROOT/scripts/lib.sh"
	) 2>&1
)"
status=$?
assert_eq "1" "$status" "an unsupported architecture stops the build"
assert_contains "$out" "unsupported architecture: mips" "the refusal names the architecture"

# --- device discovery skips _template and sorts ----------------------------
REPO_PICK="$TMP/repo-pick"
for dev in _template zzz aaa; do
	make_device "$REPO_PICK" "$dev" extlinux aarch64
done
(
	export BUILD_ROOT="$TMP/build-pick"
	export HAYATO_DEVICES_DIR="$REPO_PICK"
	unset DEVICE
	# shellcheck disable=SC1091
	. "$ROOT/scripts/lib.sh"
	assert_eq "aaa" "$DEVICE" "without a default board, the first sorted device wins"
	assert_ne "_template" "$DEVICE" "_template is never selected"
)

# --- google-asurada remains the default when present ----------------------
REPO_DEFAULT="$TMP/repo-default"
make_device "$REPO_DEFAULT" aaa extlinux aarch64
make_device "$REPO_DEFAULT" google-asurada depthcharge aarch64
(
	export BUILD_ROOT="$TMP/build-default"
	export HAYATO_DEVICES_DIR="$REPO_DEFAULT"
	unset DEVICE
	# shellcheck disable=SC1091
	. "$ROOT/scripts/lib.sh"
	assert_eq "google-asurada" "$DEVICE" "google-asurada is preferred over the alphabetical first"
)

# --- packaged Debian kernels resolve the installed release ----------------
REPO_DEB="$TMP/repo-deb"
mkdir -p "$REPO_DEB/devices/mock-deb" "$REPO_DEB/kernels/debian-arm64"
printf 'debian-arm64\n' >"$REPO_DEB/devices/mock-deb/kernel"
printf 'deviceinfo_codename="mock-deb"\ndeviceinfo_arch="aarch64"\ndeviceinfo_boot_type="uefi"\n' \
	>"$REPO_DEB/devices/mock-deb/deviceinfo"
printf '7.2.15\n' >"$REPO_DEB/kernels/debian-arm64/version"
printf 'linux-image-arm64\n' >"$REPO_DEB/kernels/debian-arm64/package"
mkdir -p "$TMP/deb-root/lib/modules/7.2.9+deb14-arm64" \
	"$TMP/deb-root/lib/modules/7.2.15+deb14-arm64" \
	"$TMP/deb-root/lib/modules/7.2.10+deb14-arm64"
(
	export BUILD_ROOT="$TMP/build-deb"
	export HAYATO_DEVICES_DIR="$REPO_DEB"
	export DEVICE=mock-deb
	# shellcheck disable=SC1091
	. "$ROOT/scripts/lib.sh"

	assert_eq "debian-pkg" "$KERNEL_SOURCE_TYPE" "a package marker selects the Debian kernel"
	assert_eq "linux-image-arm64" "$KERNEL_PACKAGE" "the package name is read"
	assert_eq "debian-pkg" "$KERNEL_RELEASE" "the release is deferred until the rootfs exists"
	resolve_kernel_release "$TMP/deb-root"
	assert_eq "7.2.15+deb14-arm64" "$KERNEL_RELEASE" "sort -V picks the highest installed kernel"
)

# --- resolve_kernel_release refuses an empty /lib/modules -----------------
(
	export BUILD_ROOT="$TMP/build-empty"
	export HAYATO_DEVICES_DIR="$REPO_DEB"
	export DEVICE=mock-deb
	# shellcheck disable=SC1091
	. "$ROOT/scripts/lib.sh"
	mkdir -p "$TMP/empty-root/lib/modules"
	resolve_kernel_release "$TMP/empty-root"
) >/dev/null 2>&1
assert_eq "1" "$?" "resolve_kernel_release fails when no kernel is installed"

# --- _boot_build_cmdline strips comments and normalises whitespace --------
CMDLINE_ROOT="$TMP/cmdline-root"
mkdir -p "$CMDLINE_ROOT/etc/hayato"
printf '# host-specific comment\nquiet   loglevel=2\n  root=PARTUUID=1111\n' \
	>"$CMDLINE_ROOT/etc/hayato/kernel-cmdline.conf"
(
	export BUILD_ROOT="$TMP/build-cmdline"
	export HAYATO_DEVICES_DIR="$REPO_A"
	export DEVICE=mock-depth
	# shellcheck disable=SC1091
	. "$ROOT/scripts/lib.sh"
	assert_eq "quiet loglevel=2 root=PARTUUID=1111 rw" \
		"$(_boot_build_cmdline "$CMDLINE_ROOT" rw)" \
		"a rootfs cmdline drops comments and extra spaces"
	assert_eq "quiet loglevel=2 root=PARTUUID=abcd-ef01 extra" \
		"$(_boot_build_cmdline "$TMP/no-such-rootfs" extra)" \
		"without a rootfs the device cmdline is the base"
)

# --- sync_rootfs_to_mount copies / and /boot in two passes ---------------
SYNC_SRC="$TMP/sync-src"
SYNC_DST="$TMP/sync-dst"
mkdir -p "$SYNC_SRC/etc" "$SYNC_SRC/boot/efi" "$SYNC_DST/boot"
printf 'root\n' >"$SYNC_SRC/etc/root-file"
printf 'kernel\n' >"$SYNC_SRC/boot/vmlinuz-test"
printf 'esp\n' >"$SYNC_SRC/boot/efi/BOOTAA64.EFI"
printf 'stale\n' >"$SYNC_DST/stale-root"
printf 'stale\n' >"$SYNC_DST/boot/stale-boot"
(
	export BUILD_ROOT="$TMP/build-sync"
	export HAYATO_ALLOW_NO_DEVICE=1
	unset DEVICE DEVICE_DIR
	# shellcheck disable=SC1091
	. "$ROOT/scripts/lib.sh"
	sync_rootfs_to_mount "$SYNC_SRC" "$SYNC_DST"
)
assert_true "the root filesystem is copied" test -f "$SYNC_DST/etc/root-file"
assert_true "a separate /boot is copied" test -f "$SYNC_DST/boot/vmlinuz-test"
assert_false "a mounted ESP at /boot/efi is not overwritten" \
	test -e "$SYNC_DST/boot/efi/BOOTAA64.EFI"
assert_false "stale root files are deleted" test -e "$SYNC_DST/stale-root"
assert_false "stale /boot files are deleted" test -e "$SYNC_DST/boot/stale-boot"

# stage_device_overlay: devices/_common first, no-common opt-out, board wins.
OVL="$TMP/overlay"
mkdir -p "$OVL/repo/devices/_common/files/usr/libexec/hayato" "$OVL/repo/devices/_common/files/etc/hayato" \
	"$OVL/board/files/etc/hayato"
echo common >"$OVL/repo/devices/_common/files/usr/libexec/hayato/irq-balance"
echo common >"$OVL/repo/devices/_common/files/etc/hayato/shared.conf"
echo common >"$OVL/repo/devices/_common/files/etc/hayato/skipped.conf"
echo board >"$OVL/board/files/etc/hayato/shared.conf"
touch "$OVL/board/files/.keep"
printf '# comment\netc/hayato/skipped.conf\n' >"$OVL/board/no-common"
(
	export BUILD_ROOT="$TMP/build-overlay" HAYATO_ALLOW_NO_DEVICE=1
	unset DEVICE
	# shellcheck disable=SC1091
	. "$ROOT/scripts/lib.sh"
	DEVICES_REPO="$OVL/repo" DEVICE_DIR="$OVL/board" stage_device_overlay "$OVL/out"
)
assert_true "the shared layer is staged" test -f "$OVL/out/usr/libexec/hayato/irq-balance"
assert_eq "board" "$(cat "$OVL/out/etc/hayato/shared.conf")" "the board's file wins over the shared layer"
assert_false "a no-common path is left out" test -e "$OVL/out/etc/hayato/skipped.conf"
assert_false "the .keep placeholder is dropped" test -e "$OVL/out/.keep"


# --- sudo policy: the live-only drop-in never reaches an installed system ---
SUDO_ROOT="$TMP/sudo-root"
mkdir -p "$SUDO_ROOT/etc/sudoers.d"
printf '# Hayato live image only\n%%sudo ALL=(ALL) NOPASSWD:ALL\n' \
	>"$SUDO_ROOT/etc/sudoers.d/90-hayato-live"
printf '%%sudo ALL=(ALL) NOPASSWD:ALL\n' >"$SUDO_ROOT/etc/sudoers.d/99-brunux"
printf 'alice ALL=(ALL) NOPASSWD: /usr/bin/systemctl restart ssh\n' \
	>"$SUDO_ROOT/etc/sudoers.d/50-admin"
printf '#includedir note\n' >"$SUDO_ROOT/etc/sudoers.d/README"
(
	export BUILD_ROOT="$TMP/build-sudo"
	export HAYATO_ALLOW_NO_DEVICE=1
	unset DEVICE DEVICE_DIR
	# shellcheck disable=SC1091
	. "$ROOT/scripts/lib.sh"
	drop_live_sudoers "$SUDO_ROOT"
	if check_install_password ""; then echo empty-ok; fi >"$TMP/pw-empty" 2>&1
	if check_install_password debian; then echo default-ok; fi >"$TMP/pw-default" 2>&1
	if check_install_password 'a good one'; then echo good-ok; fi >"$TMP/pw-good" 2>&1
)
assert_false "the live-only drop-in is removed" test -e "$SUDO_ROOT/etc/sudoers.d/90-hayato-live"
assert_false "a legacy 99-<user> NOPASSWD:ALL drop-in is removed" \
	test -e "$SUDO_ROOT/etc/sudoers.d/99-brunux"
assert_true "an administrator's own rule is kept" test -f "$SUDO_ROOT/etc/sudoers.d/50-admin"
assert_true "a comment-only file is kept" test -f "$SUDO_ROOT/etc/sudoers.d/README"
assert_not_contains "$(cat "$TMP/pw-empty")" empty-ok "an empty install password is refused"
assert_not_contains "$(cat "$TMP/pw-default")" default-ok "the live default password is refused"
assert_contains "$(cat "$TMP/pw-good")" good-ok "a real password is accepted"

# --- install-emmc excludes share HAYATO_REGEN_EXCLUDES and drop BUILD_ROOT ---
INST_SRC="$TMP/inst-src"
INST_DST="$TMP/inst-dst"
INST_BUILD="$TMP/custom-build-root"
mkdir -p "$INST_SRC/etc" "$INST_SRC/boot/efi" "$INST_SRC/home/alice/.cargo/registry" \
	"$INST_SRC/home/alice/Tools" "$INST_SRC/var/cache/fontconfig" "$INST_SRC/var/cache/apt" \
	"$INST_SRC/var/log/journal" "$INST_SRC/$INST_BUILD" \
	"$INST_DST/boot/efi"
printf 'keep\n' >"$INST_SRC/etc/hostname"
printf 'fc\n' >"$INST_SRC/var/cache/fontconfig/cache-1"
printf 'apt\n' >"$INST_SRC/var/cache/apt/pkg.bin"
printf 'crate\n' >"$INST_SRC/home/alice/.cargo/registry/index"
printf 'tool\n' >"$INST_SRC/home/alice/Tools/big"
printf 'jrn\n' >"$INST_SRC/var/log/journal/system.journal"
printf 'kern\n' >"$INST_SRC/boot/vmlinuz-test"
printf 'esp\n' >"$INST_SRC/boot/efi/BOOTAA64.EFI"
(
	export BUILD_ROOT="$INST_BUILD"
	export HAYATO_ALLOW_NO_DEVICE=1
	unset DEVICE DEVICE_DIR
	# shellcheck disable=SC1091
	. "$ROOT/scripts/lib.sh"
	write_regen_excludes "$TMP/backup-excl.txt" ./
	install_write_excludes "$TMP/inst-excl.txt" "$INST_DST"
	assert_true "backup excludes use ./ anchor" grep -qxF "./home/*/.cargo/registry" "$TMP/backup-excl.txt"
	assert_true "install excludes reuse backup list" grep -qxF "/home/*/.cargo/registry" "$TMP/inst-excl.txt"
	assert_true "install excludes drop BUILD_ROOT" grep -qxF "$INST_BUILD" "$TMP/inst-excl.txt"
	assert_true "install excludes drop WORK_DIR" grep -qxF "$WORK_DIR" "$TMP/inst-excl.txt"
	assert_true "install excludes drop /boot for pass 2" grep -qxF "/boot" "$TMP/inst-excl.txt"
	rsync -aHAX --one-file-system --delete \
		--include=/var/cache/fontconfig/ --include=/var/cache/fontconfig/** \
		--exclude-from="$TMP/inst-excl.txt" \
		"$INST_SRC"/ "$INST_DST"/
	mkdir -p "$INST_DST/boot"
	rsync -aHAX --one-file-system --delete --exclude=/efi "$INST_SRC/boot"/ "$INST_DST/boot"/
)
assert_true "install keeps /etc files" test -f "$INST_DST/etc/hostname"
assert_true "install keeps fontconfig cache" test -f "$INST_DST/var/cache/fontconfig/cache-1"
assert_false "install omits apt cache" test -e "$INST_DST/var/cache/apt/pkg.bin"
assert_false "install omits cargo registry" test -e "$INST_DST/home/alice/.cargo/registry/index"
assert_false "install omits ~/Tools" test -e "$INST_DST/home/alice/Tools/big"
assert_false "install omits journal" test -e "$INST_DST/var/log/journal/system.journal"
assert_true "install second pass copies /boot" test -f "$INST_DST/boot/vmlinuz-test"
assert_false "install second pass keeps /boot/efi untouched" test -e "$INST_DST/boot/efi/BOOTAA64.EFI"

finish
