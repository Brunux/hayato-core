#!/bin/bash
# shellcheck disable=SC1090,SC2034
# Boot sync and disk-safety witnesses: the kernel choice every backend shares,
# the uefi rollback slot across repeated syncs, the zz-hayato-boot package hook
# (ordering, stamp, failure path), the shared disk rails in lib-disk.sh and the
# verified kpart write in lib-cgpt.sh. Everything runs on temporary trees with
# shimmed block-layer tools, unprivileged.
set -u
cd "$(dirname "$0")/.." || exit 1
. tests/harness.sh

ROOT="$(pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# make_device <repo-root> <device> <boot-type> [dtb-glob]
make_device() {
	local repo="$1" dev="$2" boot="$3" dtb="${4:-}"
	mkdir -p "$repo/devices/$dev" "$repo/kernels/arm64-mainline"
	printf 'arm64-mainline\n' >"$repo/devices/$dev/kernel"
	printf 'quiet\n' >"$repo/devices/$dev/kernel-cmdline.conf"
	printf 'deviceinfo_codename="%s"\ndeviceinfo_arch="aarch64"\ndeviceinfo_boot_type="%s"\ndeviceinfo_dtb="%s"\n' \
		"$dev" "$boot" "$dtb" >"$repo/devices/$dev/deviceinfo"
	printf '6.12.28\n' >"$repo/kernels/arm64-mainline/version"
	printf 'CONFIG_LOCALVERSION="-hayato"\n' >"$repo/kernels/arm64-mainline/base.config"
}

# add_kernel <rootfs> <release>: a complete kernel (vmlinuz, initrd, modules).
add_kernel() {
	mkdir -p "$1/boot" "$1/lib/modules/$2"
	printf 'kernel %s\n' "$2" >"$1/boot/vmlinuz-$2"
	printf 'initrd %s\n' "$2" >"$1/boot/initrd.img-$2"
}

REPO="$TMP/repo"
make_device "$REPO" mock-uefi uefi
make_device "$REPO" mock-ext extlinux "vendor/board*.dtb"
make_device "$REPO" mock-dc depthcharge "vendor/board*"

# --- every backend implements the whole boot_* contract -------------------
for b in mock-dc mock-uefi mock-ext; do
	(
		export BUILD_ROOT="$TMP/build" HAYATO_DEVICES_DIR="$REPO" DEVICE="$b"
		. "$ROOT/scripts/lib.sh"
		. "$BOOT_BACKEND"
		missing=""
		for fn in boot_release boot_layout_create boot_layout_mount boot_layout_umount \
			boot_write_fstab boot_install boot_update_running; do
			declare -F "$fn" >/dev/null || missing="$missing $fn"
		done
		assert_eq "" "$missing" "$BOOT_TYPE backend defines all seven boot_* functions"
		declare -F disk_release >/dev/null && declare -F disk_assert_label >/dev/null
		assert_eq 0 "$?" "$BOOT_TYPE backend has the shared lib-disk.sh rails"
	)
done

# --- boot_newest_kernel: one rule for all backends (A-006) -----------------
(
	export BUILD_ROOT="$TMP/build" HAYATO_DEVICES_DIR="$REPO" DEVICE=mock-uefi
	. "$ROOT/scripts/lib.sh"
	R="$TMP/newest"
	add_kernel "$R" 6.12.9-hayato
	add_kernel "$R" 6.12.10-hayato
	assert_eq "6.12.10-hayato" "$(boot_newest_kernel "$R")" "newest is chosen by version, not by name (6.12.10 > 6.12.9)"
	printf 'k\n' >"$R/boot/vmlinuz-6.13.0-hayato"
	assert_eq "6.12.10-hayato" "$(boot_newest_kernel "$R")" "a kernel without its initrd is not bootable yet"
	printf 'i\n' >"$R/boot/initrd.img-6.13.0-hayato"
	assert_eq "6.12.10-hayato" "$(boot_newest_kernel "$R")" "a kernel without its modules is not bootable yet"
	mkdir -p "$R/lib/modules/6.13.0-hayato"
	assert_eq "6.13.0-hayato" "$(boot_newest_kernel "$R")" "a complete newer kernel wins"
	mkdir -p "$TMP/empty/boot"
	assert_false "no complete kernel is an error" boot_newest_kernel "$TMP/empty"

	PROC_CMDLINE="$TMP/cmdline"
	printf 'root=UUID=x resume=UUID=abc resume_offset=42 quiet\n' >"$PROC_CMDLINE"
	assert_eq " resume=UUID=abc resume_offset=42" "$(RESUME='' boot_resume_args)" "unset RESUME carries the running resume arguments"
	assert_eq " resume=LABEL=hayato_swap" "$(RESUME=yes boot_resume_args)" "RESUME=yes adds the hayato_swap label"
	assert_eq "" "$(RESUME=no boot_resume_args)" "RESUME=no drops resume="

	mkdir -p "$R/boot/dtbs/vendor"
	: >"$R/boot/dtbs/vendor/board-rev2.dtb"
	: >"$R/boot/dtbs/vendor/board-rev1.dtb"
	: >"$R/boot/dtbs/vendor/board.dtbo"
	assert_eq "$R/boot/dtbs/vendor/board-rev1.dtb" "$(deviceinfo_dtb='vendor/board*.dtb' boot_dtb_match "$R/boot/dtbs")" \
		"a glob with .dtb picks the first sorted .dtb"
	assert_eq "$R/boot/dtbs/vendor/board-rev1.dtb" "$(deviceinfo_dtb='vendor/board*' boot_dtb_match "$R/boot/dtbs")" \
		"a glob without .dtb matches the same files (one convention)"
)
(
	export BUILD_ROOT="$TMP/build" HAYATO_DEVICES_DIR="$REPO" DEVICE=mock-ext
	. "$ROOT/scripts/lib.sh"
	assert_eq "vendor/board*" "$DTB_GLOB" "DTB_GLOB strips a trailing .dtb so make-kpart never globs *.dtb.dtb"
)

# --- uefi: a repeated sync keeps the rollback slot (A-001) -----------------
(
	export BUILD_ROOT="$TMP/build" HAYATO_DEVICES_DIR="$REPO" DEVICE=mock-uefi
	. "$ROOT/scripts/lib.sh"
	. "$BOOT_BACKEND"
	log() { :; }
	R="$TMP/uefi-root"
	mkdir -p "$R/usr/lib/systemd/boot/efi"
	: >"$R/usr/lib/systemd/boot/efi/systemd-bootaa64.efi"
	E="$R/boot/efi"

	add_kernel "$R" 6.12.1-hayato
	boot_install "$R" "$R" "root=UUID=1111"
	assert_true "first sync writes the active entry" grep -q 'vmlinuz-6.12.1-hayato' "$E/loader/entries/hayato.conf"
	assert_false "first sync has no rollback slot" test -e "$E/loader/entries/hayato-prev.conf"

	add_kernel "$R" 6.12.2-hayato
	boot_install "$R" "$R" "root=UUID=1111"
	assert_true "upgrade moves the old kernel into hayato-prev.conf" \
		grep -q 'vmlinuz-6.12.1-hayato' "$E/loader/entries/hayato-prev.conf"
	assert_true "upgrade activates the new kernel" grep -q 'vmlinuz-6.12.2-hayato' "$E/loader/entries/hayato.conf"

	# Any later update-initramfs -u re-runs the sync for the same kernel.
	boot_install "$R" "$R" "root=UUID=1111"
	boot_install "$R" "$R" "root=UUID=1111"
	assert_true "a double sync keeps hayato-prev.conf on the previous kernel" \
		grep -q 'vmlinuz-6.12.1-hayato' "$E/loader/entries/hayato-prev.conf"
	assert_true "a double sync keeps the previous vmlinuz on the ESP" test -f "$E/hayato/vmlinuz-6.12.1-hayato"
	assert_true "a double sync keeps the previous initrd on the ESP" test -f "$E/hayato/initrd.img-6.12.1-hayato"
	assert_contains "$(cat "$E/loader/entries/hayato-prev.conf")" "title   Hayato (previous: 6.12.1-hayato)" \
		"the rollback entry is titled as the previous kernel"

	add_kernel "$R" 6.12.3-hayato
	boot_install "$R" "$R" "root=UUID=1111"
	assert_true "the next upgrade rotates the slot" grep -q 'vmlinuz-6.12.2-hayato' "$E/loader/entries/hayato-prev.conf"
	assert_false "the kernel no entry references is pruned" test -e "$E/hayato/vmlinuz-6.12.1-hayato"
	assert_eq "2" "$(ls "$E/hayato"/vmlinuz-* | wc -l | tr -d ' ')" "the ESP holds exactly current + previous"

	# A slot whose files are gone is removed instead of failing at the menu.
	rm -f "$E/hayato/vmlinuz-6.12.2-hayato"
	boot_install "$R" "$R" "root=UUID=1111"
	assert_false "a rollback entry without its kernel is dropped" test -e "$E/loader/entries/hayato-prev.conf"
)

# --- extlinux pins one DTB with FDT, several with FDTDIR -------------------
(
	export BUILD_ROOT="$TMP/build" HAYATO_DEVICES_DIR="$REPO" DEVICE=mock-ext
	. "$ROOT/scripts/lib.sh"
	. "$BOOT_BACKEND"
	log() { :; }
	R="$TMP/ext-root"
	add_kernel "$R" 6.12.1-hayato
	add_kernel "$R" 6.12.4-hayato
	mkdir -p "$R/boot/dtbs/vendor"
	: >"$R/boot/dtbs/vendor/board-a.dtb"
	boot_install "$R" "$R" "root=UUID=2222"
	conf="$(cat "$R/boot/extlinux/extlinux.conf")"
	assert_contains "$conf" "LINUX /vmlinuz-6.12.4-hayato" "extlinux boots the newest complete kernel"
	assert_contains "$conf" "FDT /dtbs/vendor/board-a.dtb" "a *.dtb glob with one match is pinned with FDT"
	: >"$R/boot/dtbs/vendor/board-b.dtb"
	boot_install "$R" "$R" "root=UUID=2222"
	assert_contains "$(cat "$R/boot/extlinux/extlinux.conf")" "FDTDIR /dtbs/" "several matches fall back to FDTDIR"
)

# --- zz-hayato-boot package hook (A-003, A-006) ----------------------------
H="$TMP/hook"
mkdir -p "$H/bin" "$H/boot" "$H/lib/modules" "$H/run" "$H/usr/lib"
# findmnt: the hook only asks whether / has a UUID.
printf '#!/bin/sh\necho 1111-2222\n' >"$H/bin/findmnt"
chmod +x "$H/bin/findmnt"
cat >"$H/install-boot.sh" <<EOF
#!/bin/sh
printf '%s\n' "\$TARGET_KERNEL_RELEASE" >>"$H/calls"
[ ! -f "$H/fail" ] || exit 3
exit 0
EOF
chmod +x "$H/install-boot.sh"
sed -e "s|^BOOT_DIR=.*|BOOT_DIR=$H/boot|" \
	-e "s|^MODULES_DIR=.*|MODULES_DIR=$H/lib/modules|" \
	-e "s|^PKG_DTB_PREFIX=.*|PKG_DTB_PREFIX=$H/usr/lib/linux-image-|" \
	-e "s|^RUN_DIR=.*|RUN_DIR=$H/run|" \
	-e "s|^INSTALL_BOOT=.*|INSTALL_BOOT=$H/install-boot.sh|" \
	"$ROOT/scripts/zz-hayato-boot" >"$H/zz-hayato-boot"
chmod +x "$H/zz-hayato-boot"
for v in 6.12.1-hayato 6.12.2-hayato; do
	add_kernel "$H" "$v"
	mkdir -p "$H/usr/lib/linux-image-$v/vendor"
	printf '%s\n' "$v" >"$H/usr/lib/linux-image-$v/vendor/board.dtb"
done
hook() { PATH="$H/bin:$PATH" sh "$H/zz-hayato-boot" "$@"; }

assert_true "the hook is valid POSIX sh" sh -n "$ROOT/scripts/zz-hayato-boot"
# update-initramfs -u -k all: linux-version sort --reverse, newest first.
: >"$H/calls"
expect_status 0 "hook for the newest kernel succeeds" hook 6.12.2-hayato
expect_status 0 "hook for the older kernel succeeds" hook 6.12.1-hayato
assert_eq "6.12.2-hayato" "$(cat "$H/calls")" "-k all ordering syncs the boot target once, for the newest kernel"
assert_eq "6.12.2-hayato" "$(cat "$H/boot/dtbs/vendor/board.dtb")" "-k all ordering ends with the newest kernel's DTBs"
assert_true "a successful sync leaves the stamp" test -f "$H/run/hayato-boot-synced-6.12.2-hayato"
expect_status 0 "an unchanged kernel is skipped by the stamp" hook 6.12.2-hayato
assert_eq "1" "$(wc -l <"$H/calls" | tr -d ' ')" "the stamp prevents a second write"

# A failing boot sync must not fail dpkg: linux-image stays configurable.
rm -f "$H/run"/hayato-boot-synced-*
: >"$H/fail"
out="$(hook 6.12.2-hayato 2>&1)"
status=$?
assert_eq 0 "$status" "a failing boot sync exits 0 so dpkg can configure the kernel"
assert_contains "$out" "WARNING: boot sync for kernel 6.12.2-hayato failed" "a failing boot sync warns loudly"
assert_false "a failing boot sync leaves no stamp (the next run retries)" test -f "$H/run/hayato-boot-synced-6.12.2-hayato"
rm -f "$H/fail"
expect_status 0 "a path in the version is refused without failing dpkg" hook ../etc
mkdir -p "$H/usr/lib/linux-image-6.13.0-hayato"
printf 'k\n' >"$H/boot/vmlinuz-6.13.0-hayato"
: >"$H/calls"
expect_status 0 "postinst.d before the initrd exists is a no-op" hook 6.13.0-hayato
assert_eq "" "$(cat "$H/calls")" "an incomplete kernel is never synced"
assert_eq "6.12.2-hayato" "$(cat "$H/boot/dtbs/vendor/board.dtb")" "an incomplete kernel does not replace the DTBs"

# --- lib-disk.sh: the shared disk rails (A-014, A-015, A-021) -------------
(
	die() { printf '[fail] %s\n' "$*" >&2; exit 1; }
	log() { :; }
	warn() { :; }
	. "$ROOT/scripts/lib-disk.sh"
	SWAPS="$TMP/swapoff"
	: >"$SWAPS"
	lsblk() {
		case "$*" in
		"-nrpo PATH /dev/loop1") printf '/dev/loop1\n/dev/loop1p1\n/dev/loop1p2\n' ;;
		*) return 1 ;;
		esac
	}
	# The host's own mount table is not the fixture: CI runners mount snaps
	# on loop devices, so the /proc/mounts fallback reads an empty file here.
	: >"$TMP/proc-mounts"
	HAYATO_PROC_MOUNTS="$TMP/proc-mounts"
	MOUNTED="/dev/loop12"
	findmnt() { [ "$1" = "-rn" ] && [ "$2" = "-S" ] && [ "$3" = "$MOUNTED" ]; }
	swapoff() { printf '%s\n' "$1" >>"$SWAPS"; }
	systemctl() { return 1; }
	assert_eq "/dev/loop1p1
/dev/loop1p2" "$(disk_partitions /dev/loop1)" "partitions come from the kernel, not a name glob"
	expect_status 0 "a mounted /dev/loop12 does not block /dev/loop1" disk_release /dev/loop1
	assert_not_contains "$(cat "$SWAPS")" "/dev/loop12" "swapoff never touches an unrelated loop device"
	MOUNTED="/dev/loop1p2"
	expect_status 1 "a mounted partition of the disk is refused" disk_release /dev/loop1
	expect_status 1 "a partition mounted after partx -a is refused before mkfs" disk_assert_unmounted /dev/loop1p1 /dev/loop1p2
)
(
	die() { printf '[fail] %s\n' "$*" >&2; exit 1; }
	. "$ROOT/scripts/lib-disk.sh"
	lsblk() {
		case "$*" in
		"-nro PARTLABEL /dev/x1") printf 'hayato_efi\n' ;;
		"-nro PARTLABEL /dev/x2") printf 'hayato_efi\n' ;;
		"-nrso NAME /dev/mapper/croot") printf 'croot\nmmcblk0p3\nmmcblk0\n' ;;
		"-nrso NAME /dev/mmcblk10p2") printf 'mmcblk10p2\nmmcblk10\n' ;;
		*) return 1 ;;
		esac
	}
	blkid() { return 1; }
	expect_status 0 "a partition with its label passes" disk_assert_label /dev/x1 hayato_efi
	expect_status 1 "a partition with another label is refused" disk_assert_label /dev/x2 hayato_root
	ROOTSRC=/dev/mapper/croot
	findmnt() { [ "$*" = "-n -o SOURCE /" ] && printf '%s\n' "$ROOTSRC"; }
	assert_true "a dm-crypt root on mmcblk0 is detected through the block layer" disk_holds_root /dev/mmcblk0 /
	assert_false "the same root is not on mmcblk1" disk_holds_root /dev/mmcblk1 /
	ROOTSRC=/dev/mmcblk10p2
	assert_false "mmcblk1 is not mmcblk10 (no name-prefix match)" disk_holds_root /dev/mmcblk1 /
	assert_true "mmcblk10 holds its own root" disk_holds_root /dev/mmcblk10 /
)

# --- uefi & extlinux: fake-layout boot_layout_create/mount/fstab/umount ----
(
	export BUILD_ROOT="$TMP/build" HAYATO_DEVICES_DIR="$REPO" DEVICE=mock-uefi
	. "$ROOT/scripts/lib.sh"
	. "$BOOT_BACKEND"
	log() { :; }
	warn() { :; }
	F="$TMP/uefi-layout"
	mkdir -p "$F/dev" "$F/mnt"
	: >"$F/dev/disk"
	: >"$F/dev/diskp1"
	: >"$F/dev/diskp2"
	CALLS="$F/calls"
	: >"$CALLS"
	_is_block_dev() { [ -e "$1" ]; }
	parted() { printf 'parted %s\n' "$*" >>"$CALLS"; }
	partprobe() { :; }
	partx() { :; }
	udevadm() { :; }
	sleep() { :; }
	lsblk() {
		case "$*" in
		"-nro PATH,PARTN $F/dev/disk") printf '%s 1\n%s 2\n' "$F/dev/diskp1" "$F/dev/diskp2" ;;
		"-nro PARTLABEL $F/dev/diskp1") printf '%s\n' "${P1_LABEL:-hayato_efi}" ;;
		"-nro PARTLABEL $F/dev/diskp2") printf '%s\n' "${P2_LABEL:-hayato_root}" ;;
		*) return 1 ;;
		esac
	}
	blkid() {
		case "$*" in
		"-s UUID -o value $F/dev/diskp1") printf '1111-AAAA\n' ;;
		"-s UUID -o value $F/dev/diskp2") printf '2222-BBBB\n' ;;
		*) return 1 ;;
		esac
	}
	findmnt() { [ -n "${MOUNTED_PART:-}" ] && [ "$3" = "$MOUNTED_PART" ]; }
	mkfs.vfat() { printf 'mkfs.vfat %s\n' "$*" >>"$CALLS"; }
	mkfs.ext4() { printf 'mkfs.ext4 %s\n' "$*" >>"$CALLS"; }
	mount() { printf 'mount %s\n' "$*" >>"$CALLS"; }
	mountpoint() { [ "$2" = "$F/mnt" ] || [ "$2" = "$F/mnt/boot/efi" ]; }
	umount() {
		printf 'umount %s\n' "$*" >>"$CALLS"
		[ -z "${FAIL_UMOUNT:-}" ] || return 1
	}
	sync() { :; }

	boot_layout_create "$F/dev/disk"
	assert_contains "$(cat "$CALLS")" "mkpart hayato_efi fat32 1MiB" "uefi creates ESP partition"
	assert_contains "$(cat "$CALLS")" "mkpart hayato_root ext4" "uefi creates root partition"
	boot_layout_mount "$F/dev/disk" "$F/mnt"
	assert_contains "$(cat "$CALLS")" "mkfs.vfat -F 32 -n HAYATO_EFI $F/dev/diskp1" "uefi formats ESP"
	assert_contains "$(cat "$CALLS")" "mkfs.ext4 -F -q -m 1 -E lazy_itable_init=0,lazy_journal_init=0 -L hayato_root $F/dev/diskp2" "uefi formats root"
	assert_contains "$(cat "$CALLS")" "mount -o noatime,commit=60 $F/dev/diskp2 $F/mnt" "uefi mounts root first"
	assert_contains "$(cat "$CALLS")" "mount $F/dev/diskp1 $F/mnt/boot/efi" "uefi mounts ESP at /boot/efi"
	mkdir -p "$F/mnt/etc"
	boot_write_fstab "$F/mnt"
	assert_contains "$(cat "$F/mnt/etc/fstab")" "UUID=2222-BBBB	/	ext4	defaults,noatime,commit=60	0 1" "uefi fstab sets root UUID and mount options"
	assert_contains "$(cat "$F/mnt/etc/fstab")" "UUID=1111-AAAA	/boot/efi	vfat	umask=0077,noatime	0 2" "uefi fstab sets ESP UUID and mount options"
	expect_status 0 "uefi umount succeeds when mounts release" boot_layout_umount "$F/mnt"
	FAIL_UMOUNT=1 expect_status 1 "uefi umount returns non-zero when umount fails" boot_layout_umount "$F/mnt"
	P1_LABEL=wrong expect_status 1 "uefi refuses wrong ESP label before mkfs" boot_layout_mount "$F/dev/disk" "$F/mnt"
	MOUNTED_PART="$F/dev/diskp2" expect_status 1 "uefi refuses auto-mounted partition before mkfs" boot_layout_mount "$F/dev/disk" "$F/mnt"
)

(
	export BUILD_ROOT="$TMP/build" HAYATO_DEVICES_DIR="$REPO" DEVICE=mock-ext
	. "$ROOT/scripts/lib.sh"
	. "$BOOT_BACKEND"
	log() { :; }
	warn() { :; }
	F="$TMP/ext-layout"
	mkdir -p "$F/dev" "$F/mnt"
	: >"$F/dev/disk"
	: >"$F/dev/diskp1"
	: >"$F/dev/diskp2"
	CALLS="$F/calls"
	: >"$CALLS"
	_is_block_dev() { [ -e "$1" ]; }
	parted() { printf 'parted %s\n' "$*" >>"$CALLS"; }
	partprobe() { :; }
	partx() { :; }
	udevadm() { :; }
	sleep() { :; }
	lsblk() {
		case "$*" in
		"-nro PATH,PARTN $F/dev/disk") printf '%s 1\n%s 2\n' "$F/dev/diskp1" "$F/dev/diskp2" ;;
		"-nro PARTLABEL $F/dev/diskp1") printf '%s\n' "${P1_LABEL:-hayato_boot}" ;;
		"-nro PARTLABEL $F/dev/diskp2") printf '%s\n' "${P2_LABEL:-hayato_root}" ;;
		*) return 1 ;;
		esac
	}
	blkid() {
		case "$*" in
		"-s UUID -o value $F/dev/diskp1") printf '3333-CCCC\n' ;;
		"-s UUID -o value $F/dev/diskp2") printf '4444-DDDD\n' ;;
		*) return 1 ;;
		esac
	}
	findmnt() { [ -n "${MOUNTED_PART:-}" ] && [ "$3" = "$MOUNTED_PART" ]; }
	mkfs.ext2() { printf 'mkfs.ext2 %s\n' "$*" >>"$CALLS"; }
	mkfs.ext4() { printf 'mkfs.ext4 %s\n' "$*" >>"$CALLS"; }
	mount() { printf 'mount %s\n' "$*" >>"$CALLS"; }
	mountpoint() { [ "$2" = "$F/mnt" ] || [ "$2" = "$F/mnt/boot" ]; }
	umount() {
		printf 'umount %s\n' "$*" >>"$CALLS"
		[ -z "${FAIL_UMOUNT:-}" ] || return 1
	}
	sync() { :; }

	EXTLINUX_BOOT_MIB=128 expect_status 1 "extlinux refuses boot partition below 256 MiB" boot_layout_create "$F/dev/disk"
	boot_layout_create "$F/dev/disk"
	assert_contains "$(cat "$CALLS")" "mkpart hayato_boot ext2 16MiB" "extlinux creates boot partition"
	assert_contains "$(cat "$CALLS")" "set 1 legacy_boot on" "extlinux marks boot partition legacy_boot"
	boot_layout_mount "$F/dev/disk" "$F/mnt"
	assert_contains "$(cat "$CALLS")" "mkfs.ext2 -F -q -L hayato_boot $F/dev/diskp1" "extlinux formats boot"
	assert_contains "$(cat "$CALLS")" "mkfs.ext4 -F -q -m 1 -E lazy_itable_init=0,lazy_journal_init=0 -L hayato_root $F/dev/diskp2" "extlinux formats root"
	assert_contains "$(cat "$CALLS")" "mount -o noatime,commit=60 $F/dev/diskp2 $F/mnt" "extlinux mounts root first"
	assert_contains "$(cat "$CALLS")" "mount $F/dev/diskp1 $F/mnt/boot" "extlinux mounts boot at /boot"
	mkdir -p "$F/mnt/etc"
	boot_write_fstab "$F/mnt"
	assert_contains "$(cat "$F/mnt/etc/fstab")" "UUID=4444-DDDD	/	ext4	defaults,noatime,commit=60	0 1" "extlinux fstab sets root UUID and mount options"
	assert_contains "$(cat "$CALLS")" "mkfs.ext2" "extlinux uses BOOT_FS"
	assert_contains "$(cat "$F/mnt/etc/fstab")" "UUID=3333-CCCC	/boot	ext2	nodev,nosuid,noexec,noatime	0 2" "extlinux fstab sets boot UUID and mount options"
	expect_status 0 "extlinux umount succeeds when mounts release" boot_layout_umount "$F/mnt"
	FAIL_UMOUNT=1 expect_status 1 "extlinux umount returns non-zero when umount fails" boot_layout_umount "$F/mnt"
	P1_LABEL=wrong expect_status 1 "extlinux refuses wrong boot label before mkfs" boot_layout_mount "$F/dev/disk" "$F/mnt"
	MOUNTED_PART="$F/dev/diskp1" expect_status 1 "extlinux refuses auto-mounted partition before mkfs" boot_layout_mount "$F/dev/disk" "$F/mnt"
)

# --- lib-cgpt.sh: every kpart write is read back (A-002, A-005, A-022) ----
(
	die() { printf '[fail] %s\n' "$*" >&2; exit 1; }
	log() { :; }
	warn() { :; }
	blockdev() { return 1; }
	. "$ROOT/scripts/lib-cgpt.sh"
	K="$TMP/kpart"
	mkdir -p "$K"
	head -c 3000 /dev/urandom >"$K/img"
	head -c 8192 /dev/zero >"$K/part"
	expect_status 0 "a kpart write that reads back equal succeeds" kpart_write_verified "$K/img" "$K/part"
	assert_true "the partition now holds the image" kpart_matches "$K/img" "$K/part"
	assert_eq 8192 "$(stat -c %s "$K/part")" "the write does not truncate the target"
	head -c 8192 /dev/zero >"$K/part"
	dd() { command dd if=/dev/zero of="$K/part" bs=1 count=10 conv=notrunc 2>/dev/null; }
	expect_status 1 "a write that reads back different fails" kpart_write_verified "$K/img" "$K/part"
	assert_false "the corrupt partition does not match the image" kpart_matches "$K/img" "$K/part"
	unset -f dd
	for d in 20261101-000000 20261102-000000 20261103-000000 20261104-000000; do
		: >"$K/kpart-backup-$d.img"
	done
	kpart_prune_backups "$K" 2
	assert_eq "kpart-backup-20261103-000000.img kpart-backup-20261104-000000.img" \
		"$(cd "$K" && ls kpart-backup-*.img | tr '\n' ' ' | sed 's/ $//')" "only the two newest kpart backups are kept"
)

# --- dist_sanitize never runs on the host root (A-018) ---------------------
(
	die() { printf '[fail] %s\n' "$*" >&2; exit 1; }
	log() { :; }
	warn() { :; }
	rm() { printf 'rm %s\n' "$*" >&2; exit 9; }
	. "$ROOT/scripts/lib-dist.sh"
	expect_status 1 "dist_sanitize '' is refused before any rm" dist_sanitize ""
	expect_status 1 "dist_sanitize / is refused before any rm" dist_sanitize /
)

finish
