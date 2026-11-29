#!/bin/bash
# Rewrite the ChromeOS kernel partition that this system was booted from.
#
# Counterpart of boot-deploy's flash_updated_depthcharge_kernel(): a machine
# that boots from a ChromeOS kernel partition keeps the kernel *inside* that
# partition, so installing a new kernel into /boot and /lib/modules is not
# enough - the partition has to be rewritten too, or the firmware goes on
# loading the old kernel while the rest of the system moves on.
#
# The partition is not assumed or configured: it is the one depthcharge
# substituted into kern_guid= in /proc/cmdline, so this always acts on the
# device it is actually running from (card or eMMC).
#
# Usage:
#   scripts/install-kpart.sh [KPART_IMAGE]
#
# Without an argument the kpart is built from the running system (its kernel
# release, /boot and the DTBs there), which is what a kernel update needs. With
# an argument, that prebuilt image is written instead (e.g. the one produced by
# scripts/build.sh on the build host).
#
# Writing requires CONFIRM=yes; what it replaces is backed up first.
#
# RESUME=yes|no only applies to the rebuilt image: `yes` adds the port's
# `resume=LABEL=hayato_swap` (the label the Auxiliary swap menu writes, which is
# what hibernation needs to come back), `no` drops a resume= the machine has, and
# unset carries the running command line's own resume= over. See the paragraph
# below on why it is carried instead of dropped.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
. "$(dirname "$0")/lib-cgpt.sh"

if [ "$(id -u)" -ne 0 ]; then
	# sudo -n starts from a clean environment, so CONFIRM=yes has to be forwarded
	# explicitly or the guard below can never pass through the re-exec.
	exec sudo -n DEVICE="$DEVICE" CONFIRM="${CONFIRM:-}" RESUME="${RESUME:-}" \
		TARGET_KERNEL_RELEASE="${TARGET_KERNEL_RELEASE:-}" \
		HAYATO_ROOT_DIR="${REPO_DIR:-}" HAYATO_DEVICES_DIR="${DEVICES_REPO:-}" \
		HAYATO_DESKTOP_DIR="${DESKTOP_REPO:-}" \
		"$(readlink -f "$0")" "$@"
fi

# Never act from a chroot: /proc/cmdline there belongs to the host, so the GUID
# would point at the host's kernel partition. boot-deploy guards this too.
#
# `stat -L` is what makes the comparison mean anything: without it, stat reports
# the procfs symlink itself (device 0:28), which can never equal the device:inode
# of /, so the guard passed silently. And the answer is the other way round from
# what it looks: *equal* means this root is PID 1's root, i.e. a real system, so a
# chroot is when they differ -- the original refused when they were equal, which
# is every real system. Both sides must be known before refusing, so a system
# where /proc hides PID 1 is not mistaken for a chroot.
_root="$(stat -Lc %d:%i / 2>/dev/null || true)"
_pid1_root="$(stat -Lc %d:%i /proc/1/root 2>/dev/null || true)"
if [ -n "$_root" ] && [ -n "$_pid1_root" ] && [ "$_root" != "$_pid1_root" ]; then
	die "running in a chroot: /proc/cmdline describes the host, not this system"
fi

GUID=""
for _x in $(cat /proc/cmdline); do
	case "$_x" in
		kern_guid=*) GUID="${_x#kern_guid=}" ;;
	esac
done
[ -n "$GUID" ] || die "no kern_guid= in /proc/cmdline: this kernel was not loaded by depthcharge"
PART="$(findfs PARTUUID="$GUID" 2>/dev/null || true)"
[ -n "$PART" ] || die "no partition with PARTUUID=$GUID (from kern_guid in /proc/cmdline)"
DISK="/dev/$(lsblk -nro PKNAME "$PART")"
log "Kernel partition: $PART (disk $DISK, PARTUUID $GUID)"

ROOT_UUID="$(findmnt -n -o UUID / 2>/dev/null || true)"
[ -n "$ROOT_UUID" ] || ROOT_UUID="$(blkid -s UUID -o value "$(findmnt -n -o SOURCE /)" 2>/dev/null || true)"
[ -n "$ROOT_UUID" ] || die "could not read the UUID of the root filesystem"

if [ -n "${1:-}" ]; then
	IMG="$(readlink -f "$1")"
	[ -f "$IMG" ] || die "not a file: $IMG"
	log "Using the prebuilt kpart $IMG"
else
	# Always the newest complete kernel in /boot (boot_newest_kernel, the rule
	# uefi and extlinux follow too), falling back to the running kernel.
	# TARGET_KERNEL_RELEASE from a package hook is a hint only: honouring it
	# made `update-initramfs -u -k all` (newest first) leave the oldest kernel
	# in the kpart.
	if KERNEL_RELEASE="$(boot_newest_kernel /)"; then
		:
	else
		KERNEL_RELEASE="$(uname -r)"
	fi
	if [ -n "${TARGET_KERNEL_RELEASE:-}" ] && [ "$TARGET_KERNEL_RELEASE" != "$KERNEL_RELEASE" ]; then
		log "TARGET_KERNEL_RELEASE=$TARGET_KERNEL_RELEASE is not the newest complete kernel; writing $KERNEL_RELEASE"
	fi
	export KERNEL_RELEASE
	[ -d "/lib/modules/$KERNEL_RELEASE" ] || die "no /lib/modules/$KERNEL_RELEASE"
	IMG="$WORK_DIR/kpart-running-$DEVICE"
	log "Building the kpart from the running system ($KERNEL_RELEASE)"
	# The command line is built from what this machine needs *now*: root= is read
	# from the running filesystem, because that is the one /boot and /lib/modules
	# describe. resume= is carried over for the same reason and one more: losing
	# it is silent. A machine that hibernates keeps writing the image to the card
	# and then boots cold, with the session gone, and nothing in the log names the
	# reason. RESUME=yes is how it gets there the first time (the label is the one
	# the Auxiliary swap menu writes); RESUME=no is the way back for a machine
	# whose swap card is gone; unset keeps whatever the running kernel was given.
	_cmdline="root=UUID=$ROOT_UUID rootwait rw"
	_running_resume=""
	for _x in $(cat /proc/cmdline); do
		case "$_x" in
			resume=*) _running_resume="$_x" ;;
		esac
	done
	case "${RESUME:-}" in
		'' | yes | no) ;;
		*) warn "RESUME=$RESUME is neither yes nor no: using the running command line as it is" ;;
	esac
	case "${RESUME:-keep}" in
		yes)
			# The label has to exist by the boot that follows, or the wait in
			# local-premount/resume is 30 s with nothing on the screen. It is a
			# warning and not a refusal: the swap card can be written after the
			# kernel partition, and an unlabelled card is not a broken kpart.
			findfs LABEL=hayato_swap >/dev/null 2>&1 ||
				warn "no partition carries the hayato_swap label yet: the next boot waits up to 30 s for it, and hibernation still has nowhere to go"
			_cmdline="$_cmdline resume=LABEL=hayato_swap"
			;;
		no) log "Dropping ${_running_resume:-the previous resume=} from the rebuilt command line" ;;
		*)
			if [ -n "$_running_resume" ]; then
				_cmdline="$_cmdline $_running_resume"
				log "Keeping $_running_resume on the rebuilt command line"
			fi
			;;
	esac
	"${CORE_SCRIPTS_DIR:-$CORE_DIR/scripts}/make-kpart.sh" / "$IMG" "$_cmdline"
fi

kpart_fits "$IMG" "$PART"
kpart_verify "$IMG"

# The partition looked up from kern_guid has to be a ChromeOS kernel partition,
# not merely a partition: writing a kpart into the root filesystem because a
# GUID was wrong would be unrecoverable.
_idx="$(printf '%s' "$PART" | sed -n 's/.*[^0-9]\([0-9][0-9]*\)$/\1/p')"
if [ -n "$_idx" ] && command -v cgpt >/dev/null 2>&1; then
	_table="$(cgpt show -i "$_idx" "$DISK" 2>/dev/null || true)"
	case "$_table" in
		*"ChromeOS kernel"*) ;;
		*) die "$PART is not a ChromeOS kernel partition (kernel partition expected)" ;;
	esac
	log "Plan: write $IMG ($(stat -c %s "$IMG") bytes) to $PART"
	printf '%s\n' "$_table"
else
	log "Plan: write $IMG ($(stat -c %s "$IMG") bytes) to $PART"
fi
[ "${CONFIRM:-}" = "yes" ] || die "refusing to write without CONFIRM=yes (CONFIRM=yes scripts/install-kpart.sh)"

if kpart_matches "$IMG" "$PART"; then
	log "$PART already holds this kpart; nothing to write"
	exit 0
fi

# Keep a copy of what was there, so a bad image is recoverable without going
# back to a microSD. On the root filesystem, outside any cache, and only the
# newest two: each copy is the whole 128 MiB partition.
BACKUP_DIR="${KPART_BACKUP_DIR:-/var/lib/hayato/kpart-backups}"
mkdir -p "$BACKUP_DIR"
chmod 0700 "$BACKUP_DIR" 2>/dev/null || true
BACKUP="$BACKUP_DIR/kpart-backup-$(date +%Y%m%d-%H%M%S).img"
log "Backing up the current kernel partition to $BACKUP"
log "  (recover with: dd if=$BACKUP of=$PART bs=1M conv=fsync)"
dd if="$PART" of="$BACKUP" bs=1M 2>/dev/null
kpart_prune_backups "$BACKUP_DIR" 2

# Every kpart write is read back and compared; a partition that does not hold
# the image gets the backup back before this reports anything.
log "Writing the kpart"
if ! kpart_write_verified "$IMG" "$PART"; then
	warn "the kernel partition does not hold the new kpart; restoring $BACKUP"
	if kpart_write_verified "$BACKUP" "$PART"; then
		die "kpart write failed verification; the previous kernel partition was restored"
	fi
	die "kpart write failed and restoring $BACKUP failed too: do not reboot; retry with
  dd if=$BACKUP of=$PART bs=1M conv=fsync"
fi
kpart_verify "$PART"

log "Done. Reboot to run the new kernel; keep $BACKUP until it has booted."
