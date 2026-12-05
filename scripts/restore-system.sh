#!/bin/bash
# Restore a backup written by backup-system.sh onto a disk, so that a machine
# whose internal storage was overwritten can be put back the way it was.
#
# Usage:
#   sudo scripts/restore-system.sh <backup-directory> [target-disk]
#
#   CONFIRM=yes sudo scripts/restore-system.sh /mnt/backup/nura-backup-2026-10-16
#   TARGET=/dev/mmcblk0 DEEP=yes sudo scripts/restore-system.sh /mnt/backup/...
#
# It must run as root and from a system that does NOT live on the target disk:
# the intended way is the microSD-booted Debian system of this repository, with
# the backup on a mounted removable disk. Unlike the other scripts this one does
# not re-exec itself through sudo - a restore rewrites a disk, and privilege
# escalation should never be silent (need_root() in lib.sh says the same).
#
# What it does, in order:
#   1. reads the backup: the original disk size from the recorded partition
#      table, the filesystem UUIDs from the /etc/fstab inside the archive (the
#      system's own record of what it needs, so the restore is consistent by
#      construction);
#   2. checks SHA256SUMS, so a corrupt backup stops before anything is written;
#   3. puts the partition table back byte for byte from the raw GPT dumps - this
#      is why the disk must be the size the backup came from, which is the case
#      for the machine it was taken from;
#   4. writes the kernel partition (p1) with the backed-up signed FIT, after
#      checking it fits and that futility still accepts it;
#   5. creates p2 (ext2) and p3 (ext4) with the *original* UUIDs, so the
#      restored system boots with its own fstab and kernel command line without
#      regenerating either;
#   6. unpacks the two tars with owners, permissions, ACLs and xattrs.
#
# Nothing here assumes THIS repository's layout: the table, the labels and the
# UUIDs come from the backup. lib-cgpt.sh is used only for what it does well:
# releasing the disk and resolving/verifying the partitions.
#
# Environment:
#   TARGET       target whole disk (default /dev/mmcblk0); also the 2nd argument
#   ROOT_UUID    override the root filesystem UUID from the archived fstab
#   BOOT_UUID    override the /boot filesystem UUID from the archived fstab
#   CONFIRM=yes  required; there is no interactive prompt
#   VERIFY=no    skip the SHA256SUMS check (not recommended)
#   DEEP=yes     after restoring, compare the filesystems against the archives
#                with `tar -d` (reads both tars and the new filesystems again)
set -euo pipefail
. "$(dirname "$0")/lib.sh"
. "$(dirname "$0")/lib-cgpt.sh"

# One EXIT trap for every error path: the fstab scratch file, and the target's
# mounts once they exist, so a failed unpack never leaves the eMMC mounted.
_ftmp=""
_pass_tmp=""
_pass_file=""
MNT=""
_restore_cleanup() {
	[ -z "$_ftmp" ] || rm -f "$_ftmp"
	[ -z "$_pass_tmp" ] || rm -f "$_pass_tmp"
	if [ -n "$MNT" ]; then
		umount "$MNT/boot/efi" 2>/dev/null || true
		disk_layout_umount "$MNT" >/dev/null 2>&1 || true
	fi
}
trap _restore_cleanup EXIT

BACKUP="${1:-}"
TARGET="${2:-${TARGET:-${deviceinfo_install_target:-/dev/mmcblk0}}}"

[ -n "$BACKUP" ] || die "usage: restore-system.sh <backup-directory> [target-disk]"
[ -d "$BACKUP" ] || die "backup is not a directory: $BACKUP"
need_root

# ---------------------------------------------------------------------------
# What the backup holds
# ---------------------------------------------------------------------------
KPART_IMG=""
for _f in "$BACKUP"/*-kernel-partition.img; do
	[ -f "$_f" ] || continue
	KPART_IMG="$_f"
	break
done
ROOTFS_TAR=""
ENCRYPTED=no
for _f in "$BACKUP"/*-rootfs.tar.gz "$BACKUP"/*-rootfs.tar.gz.gpg; do
	[ -f "$_f" ] || continue
	ROOTFS_TAR="$_f"
	case "$_f" in *.gpg) ENCRYPTED=yes ;; esac
	break
done
[ -n "$ROOTFS_TAR" ] ||
	die "no *-rootfs.tar.gz (or .tar.gz.gpg) in $BACKUP; is that a backup-system.sh backup?"
HOST="${ROOTFS_TAR##*/}"
HOST="${HOST%.gpg}"
HOST="${HOST%-rootfs.tar.gz}"

_ext=""
[ "$ENCRYPTED" = "yes" ] && _ext=".gpg"
BOOT_TAR="$BACKUP/$HOST-boot.tar.gz$_ext"
EFI_TAR="$BACKUP/$HOST-efi.tar.gz$_ext"
GPT_PRIMARY="$BACKUP/$HOST-gpt-primary.img"
GPT_BACKUP="$BACKUP/$HOST-gpt-backup.img"
PARTITIONS_TXT="$BACKUP/$HOST-partitions.txt"

if [ "$ENCRYPTED" = "yes" ]; then
	command -v gpg >/dev/null 2>&1 || die "encrypted backup requires gpg"
	if [ -n "${BACKUP_PASSPHRASE_FILE:-}" ]; then
		[ -r "$BACKUP_PASSPHRASE_FILE" ] ||
			die "BACKUP_PASSPHRASE_FILE is not readable: $BACKUP_PASSPHRASE_FILE"
		_pass_file="$BACKUP_PASSPHRASE_FILE"
	else
		[ -r /dev/tty ] ||
			die "encrypted backup needs a terminal to prompt for the passphrase (or set BACKUP_PASSPHRASE_FILE)"
		printf 'Backup decryption passphrase: ' >/dev/tty
		IFS= read -r -s _p1 </dev/tty
		printf '\n' >/dev/tty
		[ -n "$_p1" ] || die "passphrase cannot be empty"
		_pass_tmp="$(mktemp "$WORK_DIR/restore-pass.XXXXXX")"
		chmod 0600 "$_pass_tmp"
		printf '%s\n' "$_p1" >"$_pass_tmp"
		unset _p1
		_pass_file="$_pass_tmp"
	fi
fi

DECOMPRESS="gzip -dc"
command -v pigz >/dev/null 2>&1 && DECOMPRESS="pigz -dc"

extract_archive() {
	_arc="$1" _dest="$2"
	shift 2
	if [ "$ENCRYPTED" = "yes" ]; then
		gpg --decrypt --batch --pinentry-mode loopback --passphrase-file "$_pass_file" "$_arc" |
			tar -I "$DECOMPRESS" -xpf - -C "$_dest" "$@"
	else
		tar -I "$DECOMPRESS" -xpf "$_arc" -C "$_dest" "$@"
	fi
}

diff_archive() {
	_arc="$1" _dest="$2"
	shift 2
	if [ "$ENCRYPTED" = "yes" ]; then
		gpg --decrypt --batch --pinentry-mode loopback --passphrase-file "$_pass_file" "$_arc" |
			tar -I "$DECOMPRESS" -dpf - -C "$_dest" "$@"
	else
		tar -I "$DECOMPRESS" -dpf "$_arc" -C "$_dest" "$@"
	fi
}

for _f in "$ROOTFS_TAR" "$BOOT_TAR" "$GPT_PRIMARY" "$GPT_BACKUP"; do
	[ -f "$_f" ] || die "missing from the backup: $_f"
done

# The original geometry. The raw GPT dumps can only be written back on a disk of
# the same size, so the backup has to record it: the start sector of the GPT's
# own backup copy, plus one.
ORIG_TOTAL=""
[ -f "$PARTITIONS_TXT" ] &&
	ORIG_TOTAL="$(awk '/Sec GPT header/ { print $1 + 1; exit }' "$PARTITIONS_TXT")"
if [ -z "$ORIG_TOTAL" ]; then
	# Fallback: AlternateLBA in the primary header (the header sits at LBA 1,
	# the field at offset 32 in it) is the last usable LBA of the source disk.
	_alt="$(od -An -tu8 -j 544 -N 8 "$GPT_PRIMARY" 2>/dev/null | tr -d ' ')"
	[ -n "$_alt" ] && ORIG_TOTAL=$((_alt + 1)) || ORIG_TOTAL=0
fi
case "$ORIG_TOTAL" in
	'' | *[!0-9]*) die "cannot tell how big the backed-up disk was (no usable '$HOST-partitions.txt' and no readable GPT header)" ;;
esac
[ "$ORIG_TOTAL" -gt 0 ] || die "the backed-up disk size came out as 0 sectors"

# The UUIDs the restored filesystems must carry. They are read out of the fstab
# inside the archive rather than from a transcript of the old machine, so they
# are exactly the ones the restored system asks for.
ROOT_UUID="${ROOT_UUID:-}"
BOOT_UUID="${BOOT_UUID:-}"
BOOT_MP="/boot"
SWAP_UUID=""
if [ -z "$ROOT_UUID" ] || [ -z "$BOOT_UUID" ]; then
	log "Reading the filesystem UUIDs from the /etc/fstab inside $HOST-rootfs.tar.gz$_ext"
	log "  (that scans the archive up to that file; ROOT_UUID/BOOT_UUID skip this step)"
	_ftmp="$(mktemp)"
	if [ "$ENCRYPTED" = "yes" ]; then
		set +e
		gpg --decrypt --batch --pinentry-mode loopback --passphrase-file "$_pass_file" "$ROOTFS_TAR" 2>/dev/null |
			tar -I "$DECOMPRESS" -xOf - --occurrence=1 ./etc/fstab >"$_ftmp" 2>/dev/null
		_tar_rc="${PIPESTATUS[1]}"
		set -e
		[ "$_tar_rc" -eq 0 ] && [ -s "$_ftmp" ] ||
			die "cannot read ./etc/fstab out of $ROOTFS_TAR"
	else
		tar -I "$DECOMPRESS" -xOf "$ROOTFS_TAR" --occurrence=1 ./etc/fstab >"$_ftmp" 2>/dev/null ||
			die "cannot read ./etc/fstab out of $ROOTFS_TAR"
	fi
	[ -n "$ROOT_UUID" ] ||
		ROOT_UUID="$(awk '$2 == "/" && $1 ~ /^UUID=/ { sub(/^UUID=/, "", $1); print $1; exit }' "$_ftmp")"
	if awk '$2 == "/boot/efi" { found=1 } END { exit !found }' "$_ftmp"; then
		BOOT_MP="/boot/efi"
	fi
	[ -n "$BOOT_UUID" ] ||
		BOOT_UUID="$(awk '($2 == "/boot" || $2 == "/boot/efi") && $1 ~ /^UUID=/ { sub(/^UUID=/, "", $1); print $1; exit }' "$_ftmp")"
	SWAP_UUID="$(awk '$3 == "swap" && $1 ~ /^UUID=/ { sub(/^UUID=/, "", $1); print $1; exit }' "$_ftmp")"
fi
[ -n "$ROOT_UUID" ] || die "the archived /etc/fstab has no UUID= entry for / (pass ROOT_UUID=...)"
[ -n "$BOOT_UUID" ] || die "the archived /etc/fstab has no UUID= entry for /boot or /boot/efi (pass BOOT_UUID=...)"

# ---------------------------------------------------------------------------
# The target
# ---------------------------------------------------------------------------
[ -b "$TARGET" ] || die "not a block device: $TARGET"
case "$(lsblk -ndo TYPE "$TARGET" 2>/dev/null || true)" in
	disk | loop) : ;;
	*) die "target must be a whole disk, not a partition: $TARGET" ;;
esac

# The check that matters: never restore onto the disk we are running from.
ROOT_SRC="$(findmnt -n -o SOURCE /)"
if disk_holds_root "$TARGET" /; then
	die "this system is running from $TARGET ($ROOT_SRC); boot from microSD and run the restore there"
fi

# Nor onto the disk that holds the backup itself.
BACKUP_SRC="$(findmnt -n -o SOURCE -T "$BACKUP" 2>/dev/null || true)"
BACKUP_DISK="$(lsblk -no PKNAME "$BACKUP_SRC" 2>/dev/null | head -1)"
if [ -n "$BACKUP_DISK" ] && [ "$BACKUP_DISK" = "$(basename "$TARGET")" ]; then
	die "the backup lives on $BACKUP_DISK, the disk to be restored; move the backup to another disk"
fi

TARGET_TOTAL="$(blockdev --getsz "$TARGET")"
[ "$TARGET_TOTAL" -eq "$ORIG_TOTAL" ] ||
	die "$TARGET has $TARGET_TOTAL sectors, the backup came from a disk with $ORIG_TOTAL: the raw GPT dumps only fit the original size (on a different disk, use 'sgdisk --load-backup=$HOST-gpt.bin' or recreate the layout with scripts/lib-cgpt.sh)"

log "About to ERASE $TARGET and restore the backup of '$HOST'"
log "  backup          : $BACKUP"
log "  disk            : $TARGET, $TARGET_TOTAL sectors ($((TARGET_TOTAL / 2 / 1024)) MiB)"
log "  running system  : $ROOT_SRC (the restore is refused if that is the target)"
log "  kernel partition: $HOST-kernel-partition.img"
log "  filesystems     : p2 $BOOT_FS pmOS_boot UUID $BOOT_UUID, p3 ext4 pmOS_root UUID $ROOT_UUID"
lsblk "$TARGET"

if [ -f "$BACKUP/SHA256SUMS" ]; then
	if [ "${VERIFY:-yes}" = "no" ]; then
		warn "VERIFY=no: not checking the backup against its SHA256SUMS"
	else
		log "Verifying the backup against SHA256SUMS (this reads the whole backup)"
		# No --quiet: BusyBox' sha256sum has no such option, and this script can
		# be run from a system that is not Debian (the backup itself is exFAT).
		set +e
		_sums="$(cd "$BACKUP" && sha256sum -c SHA256SUMS 2>&1)"
		_rc="$?"
		set -e
		if [ "$_rc" -ne 0 ]; then
			printf '%s\n' "$_sums" | sed 's/^/  /'
			die "the backup does not match its SHA256SUMS; refusing to restore it"
		fi
		log "  checksums OK ($(printf '%s\n' "$_sums" | grep -c ': OK$' || true) files)"
	fi
else
	warn "no SHA256SUMS in $BACKUP: cannot check the backup before writing it back"
fi

[ "${CONFIRM:-}" = "yes" ] || die "refusing to continue without CONFIRM=yes"

# ---------------------------------------------------------------------------
# 1. The partition table, exactly as it was
# ---------------------------------------------------------------------------
log "Writing the original GPT to $TARGET"
disk_release "$TARGET"
dd if="$GPT_PRIMARY" of="$TARGET" bs=512 count=34 conv=fsync 2>/dev/null
dd if="$GPT_BACKUP" of="$TARGET" bs=512 seek=$((TARGET_TOTAL - 33)) count=33 conv=fsync 2>/dev/null
partx -d "$TARGET" 2>/dev/null || true
partx -a "$TARGET" 2>/dev/null || blockdev --rereadpt "$TARGET" 2>/dev/null || true
command -v udevadm >/dev/null && udevadm settle || sleep 2

# Both areas are a few sectors: exactness is cheap to prove here.
dd if="$TARGET" bs=512 count=34 2>/dev/null | cmp -s - "$GPT_PRIMARY" ||
	die "the primary GPT written to $TARGET does not match the backup"
dd if="$TARGET" bs=512 skip=$((TARGET_TOTAL - 33)) count=33 2>/dev/null |
	cmp -s - "$GPT_BACKUP" ||
	die "the backup GPT written to $TARGET does not match the backup"
log "  GPT matches the backup, primary and backup copy"

if [ -n "$KPART_IMG" ]; then
	disk_layout_parts "$TARGET"
	log "  p1 $KPART_PART, p2 $BOOT_PART, p3 $ROOT_PART"

	# ---------------------------------------------------------------------------
	# 2. The kernel partition: the signed FIT depthcharge loads
	# ---------------------------------------------------------------------------
	log "Writing $KPART_IMG to $KPART_PART"
	kpart_fits "$KPART_IMG" "$KPART_PART"
	kpart_verify "$KPART_IMG"
	# Proven straight after the write, before the slow root unpack.
	kpart_write_verified "$KPART_IMG" "$KPART_PART" ||
		die "the kernel partition read back from $KPART_PART does not match $KPART_IMG"

	# ---------------------------------------------------------------------------
	# 3. The filesystems, with the UUIDs the restored system expects
	# ---------------------------------------------------------------------------
	log "Creating $BOOT_PART ($BOOT_FS, label pmOS_boot, UUID $BOOT_UUID)"
	"mkfs.$BOOT_FS" -F -L pmOS_boot -U "$BOOT_UUID" "$BOOT_PART" >/dev/null
	log "Creating $ROOT_PART (ext4, label pmOS_root, UUID $ROOT_UUID)"
	mkfs.ext4 -F -m 1 -E lazy_itable_init=0,lazy_journal_init=0 -L pmOS_root -U "$ROOT_UUID" "$ROOT_PART" >/dev/null
else
	case "$TARGET" in
		*[0-9]) BOOT_PART="${TARGET}p1"; ROOT_PART="${TARGET}p2" ;;
		*)      BOOT_PART="${TARGET}1";  ROOT_PART="${TARGET}2"  ;;
	esac
	log "  p1 $BOOT_PART ($BOOT_MP), p2 $ROOT_PART (/)"
	if [ "$BOOT_MP" = "/boot/efi" ]; then
		_vfat_id="$(printf '%s' "$BOOT_UUID" | tr -d '-')"
		mkfs.vfat -F 32 -n HAYATO_EFI ${_vfat_id:+-i "$_vfat_id"} "$BOOT_PART" >/dev/null
	else
		"mkfs.$BOOT_FS" -F -L hayato_boot -U "$BOOT_UUID" "$BOOT_PART" >/dev/null
	fi
	mkfs.ext4 -F -m 1 -E lazy_itable_init=0,lazy_journal_init=0 -L hayato_root -U "$ROOT_UUID" "$ROOT_PART" >/dev/null
fi

for _p in "$BOOT_PART" "$ROOT_PART"; do
	_re="$(blkid -s UUID -o value "$_p" 2>/dev/null || true)"
	log "  $_p UUID: ${_re:-?}"
done
[ "$(blkid -s UUID -o value "$BOOT_PART")" = "$BOOT_UUID" ] ||
	die "$BOOT_PART did not take UUID $BOOT_UUID"
[ "$(blkid -s UUID -o value "$ROOT_PART")" = "$ROOT_UUID" ] ||
	die "$ROOT_PART did not take UUID $ROOT_UUID"

MNT="$WORK_DIR/restore-mnt-$DEVICE"
mkdir -p "$MNT"
mount -o noatime,commit=60 "$ROOT_PART" "$MNT"

log "Unpacking the root filesystem (this is the slow part)"
extract_archive "$ROOTFS_TAR" "$MNT" --numeric-owner --acls --xattrs \
	--xattrs-include='*' --warning=no-unknown-keyword
sync

mkdir -p "$MNT/boot"
if [ "$BOOT_MP" = "/boot/efi" ]; then
	log "Unpacking /boot"
	extract_archive "$BOOT_TAR" "$MNT/boot" --numeric-owner --acls --xattrs \
		--xattrs-include='*' --warning=no-unknown-keyword
	mkdir -p "$MNT/boot/efi"
	mount "$BOOT_PART" "$MNT/boot/efi"
	if [ -f "$EFI_TAR" ]; then
		log "Unpacking /boot/efi"
		extract_archive "$EFI_TAR" "$MNT/boot/efi" --no-same-owner --warning=no-unknown-keyword
	fi
else
	mount "$BOOT_PART" "$MNT/boot"
	log "Unpacking /boot"
	extract_archive "$BOOT_TAR" "$MNT/boot" --numeric-owner --acls --xattrs \
		--xattrs-include='*' --warning=no-unknown-keyword
fi
sync

# ---------------------------------------------------------------------------
# 4. What was restored, and what was restored into it
# ---------------------------------------------------------------------------
[ -e "$MNT/etc/fstab" ] || die "$MNT/etc/fstab is missing: the root archive did not unpack"
for _u in "$ROOT_UUID" "$BOOT_UUID"; do
	grep -q "UUID=$_u" "$MNT/etc/fstab" ||
		die "the restored /etc/fstab does not mention UUID=$_u"
done
log "  /etc/fstab of the restored system mentions both UUIDs"

if [ -n "$SWAP_UUID" ]; then
	# The archived fstab may name a swap partition that no partition carries:
	# that machine swapped on zram (/dev/zram0), which the initramfs sets up.
	# Writing the entry back reproduces the original exactly, so this is a note.
	if ! blkid -U "$SWAP_UUID" >/dev/null 2>&1; then
		warn "the archived /etc/fstab names swap UUID $SWAP_UUID, which no partition carries (the original was the same: swap came from zram)"
	fi
fi

if [ -n "$KPART_IMG" ]; then
	log "Kernel partition after the restore"
	kpart_verify "$KPART_PART"
fi

if [ "${DEEP:-}" = "yes" ]; then
	log "Comparing the restored filesystems against the archives (tar -d)"
	for _pair in "$ROOTFS_TAR:$MNT" "$BOOT_TAR:$MNT/boot"; do
		_tar="${_pair%%:*}"
		_dir="${_pair##*:}"
		# No pipeline: with pipefail a `head` closing the pipe early is what the
		# caller would see, not tar's status (the pitfall documented in AGENTS.md).
		set +e
		_out="$(diff_archive "$_tar" "$_dir" --numeric-owner --acls --xattrs \
			--xattrs-include='*' --warning=no-unknown-keyword 2>&1)"
		_rc="$?"
		set -e
		printf '%s\n' "$_out" | sed -n '1,20p' | sed 's/^/  /'
		[ "$_rc" -eq 0 ] ||
			die "tar -d disagrees with the restored filesystem: $_tar (exit $_rc)"
	done
	log "  archives and filesystems agree"
fi

sync
umount "$MNT/boot/efi" 2>/dev/null || true
disk_layout_umount "$MNT" || die "could not unmount $MNT; the restore is written but still mounted"
MNT=""

log "Restored '$HOST' onto $TARGET"
if command -v cgpt >/dev/null 2>&1 && [ -n "$KPART_IMG" ]; then
	cgpt show "$TARGET"
else
	lsblk "$TARGET"
fi
log "  firmware next steps: shut down, remove the microSD, power on"
log "  the eMMC is what depthcharge boots by default; the card is picked from the firmware menu"
