#!/bin/bash
# Partition and populate a microSD/USB device so it boots via depthcharge (pick
# the external disk in the firmware's developer-mode menu).
#
# The layout is Nura's (see scripts/lib-cgpt.sh):
#   p1  kernel  128 MiB  signed FIT kpart
#   p2  boot    512 MiB  kernel, initramfs, DTBs
#   p3  root    the rest Debian root filesystem
#
# Usage: write-sd.sh [DEVICE]     (default: /dev/mmcblk1)
set -euo pipefail
. "$(dirname "$0")/lib.sh"
# shellcheck source=/dev/null
. "$BOOT_BACKEND"

BLOCK="${1:-/dev/mmcblk1}"

if [ "$(id -u)" -ne 0 ]; then
	exec sudo -n DEVICE="$DEVICE" KERNEL_CMDLINE_OVERRIDE="${KERNEL_CMDLINE_OVERRIDE:-}" \
		HAYATO_ROOT_DIR="${REPO_DIR:-}" HAYATO_DEVICES_DIR="${DEVICES_REPO:-}" \
		HAYATO_DESKTOP_DIR="${DESKTOP_REPO:-}" \
		"$(readlink -f "$0")" "${1:-}"
fi

[ -b "$BLOCK" ] || die "not a block device: $BLOCK"
[ -d "$ROOTFS" ] || die "rootfs not found: $ROOTFS (run build-rootfs.sh first)"
require_compositor "$ROOTFS"

# Safety: never touch the fixed internal storage or the running root device.
ROOT_SRC="$(findmnt -n -o SOURCE / 2>/dev/null || true)"
if [ -n "${deviceinfo_install_target:-}" ]; then
	# Compared as kernel disk names (the block device or its parent disk), not
	# as a name prefix: mmcblk1 is a prefix of mmcblk10.
	_blk="$(basename "$(readlink -f "$BLOCK")")"
	_blk_parent="$(lsblk -ndo PKNAME "$BLOCK" 2>/dev/null || true)"
	_tgt="$(basename "$(readlink -f "$deviceinfo_install_target")")"
	if [ "$_blk" = "$_tgt" ] || [ "${_blk_parent:-}" = "$_tgt" ]; then
		die "refusing to write to internal install target: $BLOCK"
	fi
fi
case "$BLOCK" in
	*/mmcblk0|*/mmcblk0p*)
		if [ "$(cat /sys/block/mmcblk0/device/removable 2>/dev/null || echo fixed)" != "removable" ] &&
			[ "$(cat /sys/block/mmcblk0/removable 2>/dev/null || echo 0)" = 0 ]; then
			die "refusing to write to fixed internal mmcblk0: $BLOCK"
		fi
		;;
esac
# Through the block layer (disk_holds_root, lib-disk.sh): a root reported as
# /dev/root, /dev/mapper/* or a by-uuid link carries no "<disk>pN" name.
if disk_holds_root "$BLOCK" /; then
	die "refusing to write to the running root device: $BLOCK ($ROOT_SRC)"
fi

log "Device: $DEVICE -> $BLOCK ($(blockdev --getsize64 "$BLOCK") bytes)"
boot_release "$BLOCK"

log "Creating $BOOT_TYPE partition layout on $BLOCK"
boot_layout_create "$BLOCK"

MNT="$WORK_DIR/sd-mnt-$DEVICE"
# Any failure from here on (rsync ENOSPC, Ctrl-C, boot_install) must not leave
# the card mounted: the next run would be refused and the card left dirty.
trap 'boot_layout_umount "$MNT" >/dev/null 2>&1 || true' EXIT
boot_layout_mount "$BLOCK" "$MNT"

log "Copying root filesystem"
sync_rootfs_to_mount "$ROOTFS" "$MNT"
boot_write_fstab "$MNT"

log "Installing $BOOT_TYPE boot target (root=UUID=$ROOT_UUID)"
boot_install "$MNT" "$BLOCK" "root=UUID=$ROOT_UUID rootwait rw"
boot_layout_umount "$MNT" || die "could not unmount $MNT; do not remove $BLOCK yet"
trap - EXIT

log "Done. Remove $BLOCK and boot the target system ($BOOT_TYPE)."
if [ "$BOOT_TYPE" = "depthcharge" ]; then
	cgpt show "$BLOCK" || true
else
	parted -s "$BLOCK" print || true
fi