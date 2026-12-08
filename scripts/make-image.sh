#!/bin/bash
# Build a distributable disk image from the built rootfs, without a card.
#
# Usage: make-image.sh [OUTPUT.img] [SIZE_MIB]
#
#   OUTPUT   destination, default $WORK_DIR/<device>.img
#   SIZE_MIB total size, default $IMAGE_SIZE_MIB or 4096
#
# The image carries the same ChromeOS GPT and the same signed kpart as
# scripts/write-sd.sh (both come from scripts/lib-cgpt.sh), so flashing it is
# plain dd:
#
#   xz -dc <device>.img.xz | sudo dd of=/dev/mmcblk1 bs=4M conv=fsync
#
# and the card boots from the firmware's external-disk entry. Two things differ
# from write-sd.sh, and both are about the file being *published*:
#
#   * the size is fixed by argument instead of taken from a device, so the same
#     build can be written to any card that is at least this big;
#   * the copy is sanitized (scripts/lib-dist.sh) and asserted clean, because
#     the build rootfs deliberately knows the maintainer's Wi-Fi networks.
#
# A card larger than the image keeps the unused space: growing the root
# partition is `cgpt add -i 3 -s <sectors>` plus a resize2fs, documented in the
# release notes. This script does not do it, because it does not know the card.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
# shellcheck source=/dev/null
. "$BOOT_BACKEND"
. "$(dirname "$0")/lib-dist.sh"

IMG="${1:-$WORK_DIR/$DEVICE.img}"
SIZE_MIB="${2:-${IMAGE_SIZE_MIB:-6144}}"
KPART_IMG="$WORK_DIR/kpart-image-$DEVICE.img"

if [ "$(id -u)" -ne 0 ]; then
	exec sudo -n DEVICE="$DEVICE" \
		KERNEL_SOURCE_TYPE="${KERNEL_SOURCE_TYPE:-source}" KERNEL_RELEASE="${KERNEL_RELEASE:-}" \
		HAYATO_ROOT_DIR="${REPO_DIR:-}" HAYATO_DEVICES_DIR="${DEVICES_REPO:-}" \
		HAYATO_DESKTOP_DIR="${DESKTOP_REPO:-}" \
		"$(readlink -f "$0")" "$IMG" "$SIZE_MIB"
fi

[ -d "$ROOTFS" ] || die "rootfs not found: $ROOTFS (run build-rootfs.sh first)"
resolve_kernel_release "$ROOTFS"
[ -f "$ROOTFS/boot/vmlinuz-$KERNEL_RELEASE" ] ||
	die "the rootfs has no /boot/vmlinuz-$KERNEL_RELEASE: run install-kernel.sh first"
[ -z "${DESKTOP_REPO:-}" ] || require_compositor

log "Image: $IMG ($SIZE_MIB MiB, device=$DEVICE)"
rm -f "$IMG"
truncate -s "${SIZE_MIB}M" "$IMG"

# Populate through a loop device, so the layout code (which is written against a
# disk and its /dev/<disk>p<n> partitions) is reused unchanged instead of being
# reimplemented with partition offsets.
MNT="$WORK_DIR/image-mnt-$DEVICE"
LOOP="$(losetup --show -f -P "$IMG")"
trap 'boot_layout_umount "$MNT" 2>/dev/null || true; losetup -d "$LOOP" 2>/dev/null || true' EXIT
log "Loop device: $LOOP"

boot_release "$LOOP"
boot_layout_create "$LOOP"
boot_layout_mount "$LOOP" "$MNT"

# The maintainer's state is excluded from the copy, not deleted after it: a
# deleted file is still in the image's free blocks (scripts/lib-dist.sh).
log "Copying root filesystem"
EXCLUDES="$WORK_DIR/dist-excludes-$DEVICE.txt"
dist_write_excludes "$EXCLUDES"
sync_rootfs_to_mount "$ROOTFS" "$MNT" "$EXCLUDES"
boot_write_fstab "$MNT"
dist_sanitize "$MNT"
dist_assert_clean "$MNT"

CMDLINE_EXTRA="root=UUID=$ROOT_UUID rootwait rw"
log "Installing boot config ($BOOT_TYPE, cmdline: $KERNEL_CMDLINE $CMDLINE_EXTRA)"
if [ "$BOOT_TYPE" = "depthcharge" ]; then
	boot_install "$MNT" "$KPART_IMG" "$CMDLINE_EXTRA"
	kpart_fits "$KPART_IMG" "$KPART_PART"
	kpart_verify "$KPART_IMG"
	log "Writing kpart to $KPART_PART"
	kpart_write_verified "$KPART_IMG" "$KPART_PART" ||
		die "the kpart read back from $KPART_PART does not match $KPART_IMG"
else
	boot_install "$MNT" "$MNT" "$CMDLINE_EXTRA"
	sync
fi
# Discard free blocks back to the sparse image file so xz compresses zeroes.
fstrim "$MNT" 2>/dev/null || true
# A failed umount (EBUSY) must not reach the byte scan or the release: the
# filesystem would be published dirty (boot_layout_umount returns its status).
boot_layout_umount "$MNT" || die "could not unmount $MNT; the image is still in use"
! findmnt -rn "$MNT" >/dev/null 2>&1 || die "$MNT is still mounted"
losetup -d "$LOOP"
trap - EXIT
# The filesystem being clean is not enough: the image is what gets published.
dist_assert_no_profile_bytes "$IMG"

log "Done: $IMG ($(du -h "$IMG" | cut -f1) of data, $(du -h --apparent-size "$IMG" | cut -f1) apparent)"
log "Flash it with: xz -dc ${IMG##*/}.xz | sudo dd of=<card> bs=4M conv=fsync"
[ "$BOOT_TYPE" = "depthcharge" ] && cgpt show "$IMG" || parted -s "$IMG" print || true
