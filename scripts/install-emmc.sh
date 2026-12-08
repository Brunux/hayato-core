#!/bin/bash
# Install the currently running system onto the internal eMMC (default /dev/mmcblk0).
#
# This is the counterpart of pmbootstrap's ChromeOS install path
# (partition_cgpt + write_cgpt_kpart in pmb/) without pmbootstrap: the same
# ChromeOS GPT layout, the same cgpt flags, and the kpart written to p1. The
# difference is the source of the files: pmbootstrap copies a rootfs it built in
# a chroot, this script rsyncs the system it is running from - i.e. the card
# that has already been tested.
#
# WARNING: DESTROYS the existing eMMC contents (that is where Nura lives).
# Run it from the microSD-booted Debian system with CONFIRM=yes.
#
# The installed system requires a password for sudo (core/AGENTS.md "Sudo and
# default-password policy"): the live image's passwordless drop-in is removed
# from the copy and the user gets a new password, asked on the terminal before
# anything is erased, or read from the first line of INSTALL_PASSWORD_FILE.
# INSTALL_USER names the account (default: the user who ran sudo, else uid 1000).
set -euo pipefail
. "$(dirname "$0")/lib.sh"
# shellcheck source=/dev/null
. "$BOOT_BACKEND"

BLOCK="${DEVICE_BLOCK:-${deviceinfo_install_target:-/dev/mmcblk0}}"

if [ "$(id -u)" -ne 0 ]; then
	exec sudo -n DEVICE="$DEVICE" DEVICE_BLOCK="$BLOCK" \
		BOOT_SIZE_MIB="$BOOT_SIZE_MIB" BOOT_FS="$BOOT_FS" CONFIRM="${CONFIRM:-}" \
		INSTALL_USER="${INSTALL_USER:-$(id -nu)}" INSTALL_PASSWORD_FILE="${INSTALL_PASSWORD_FILE:-}" \
		HAYATO_ROOT_DIR="${REPO_DIR:-}" HAYATO_DEVICES_DIR="${DEVICES_REPO:-}" \
		HAYATO_DESKTOP_DIR="${DESKTOP_REPO:-}" \
		"$(readlink -f "$0")" "$@"
fi

[ -b "$BLOCK" ] || die "not a block device: $BLOCK"
# The kernel that is running has to be the one that ends up in the kpart, so
# the release is not taken from the repository but from the running kernel.
KERNEL_RELEASE="$(uname -r)"
export KERNEL_RELEASE
[ -d "/lib/modules/$KERNEL_RELEASE" ] || die "no modules for the running kernel $KERNEL_RELEASE"

ROOT_SRC="$(findmnt -n -o SOURCE /)"
# Through the block layer (disk_holds_root, lib-disk.sh), not a name prefix.
if disk_holds_root "$BLOCK" /; then
	die "already running from $BLOCK ($ROOT_SRC); boot from microSD first"
fi

log "About to ERASE and install $DEVICE on $BLOCK"
log "  running root: $ROOT_SRC (kernel $KERNEL_RELEASE)"
lsblk "$BLOCK"
[ "${CONFIRM:-}" = "yes" ] || die "refusing to continue without CONFIRM=yes"

# The account and its new password are settled before anything is erased, so a
# missing answer can never leave a half-written disk behind.
INSTALL_USER="${INSTALL_USER:-${SUDO_USER:-$(getent passwd 1000 | cut -d: -f1)}}"
[ -n "$INSTALL_USER" ] && [ "$INSTALL_USER" != root ] &&
	getent passwd "$INSTALL_USER" >/dev/null ||
	die "no user to install for: set INSTALL_USER=<name>"
if [ -n "${INSTALL_PASSWORD_FILE:-}" ]; then
	[ -r "$INSTALL_PASSWORD_FILE" ] || die "cannot read INSTALL_PASSWORD_FILE=$INSTALL_PASSWORD_FILE"
	IFS= read -r INSTALL_PASSWORD <"$INSTALL_PASSWORD_FILE" || true
elif [ -t 0 ]; then
	IFS= read -r -s -p "New password for $INSTALL_USER on the installed system: " INSTALL_PASSWORD
	echo
	IFS= read -r -s -p "Repeat it: " _again
	echo
	[ "$INSTALL_PASSWORD" = "$_again" ] || die "the passwords do not match"
	unset _again
else
	die "no terminal to ask $INSTALL_USER's new password on: set INSTALL_PASSWORD_FILE=<file>"
fi
_why="$(check_install_password "${INSTALL_PASSWORD:-}" 2>&1)" ||
	die "refusing this password for the installed system: $_why"

log "Creating $BOOT_TYPE partition layout on $BLOCK"
boot_release "$BLOCK"
boot_layout_create "$BLOCK"

MNT="$WORK_DIR/emmc-mnt-$DEVICE"
# Any failure from here on must not leave the eMMC mounted under $WORK_DIR.
trap 'boot_layout_umount "$MNT" >/dev/null 2>&1 || true' EXIT
boot_layout_mount "$BLOCK" "$MNT"

# Copy the running system in two `--one-file-system` passes (`/` excluding
# /boot, then /boot/ excluding /efi) so cross-filesystem hard links never hit
# EXDEV, mounted removable media is never crossed, and $BUILD_ROOT plus the
# regenerable caches from backup-system.sh (HAYATO_REGEN_EXCLUDES) stay out.
log "Copying the running system to $MNT"
EXCLFILE="$WORK_DIR/install-excludes-$DEVICE.txt"
install_write_excludes "$EXCLFILE" "$MNT"
rsync -aHAX --inplace --one-file-system --delete \
	--include=/var/cache/fontconfig/ --include=/var/cache/fontconfig/** \
	--exclude-from="$EXCLFILE" \
	/ "$MNT"/
rm -f "$EXCLFILE"

mkdir -p "$MNT/boot"
rsync -aHAX --inplace --one-file-system --delete --exclude=/efi /boot/ "$MNT/boot"/

# Those excludes are about *contents*, but the directories themselves are part
# of a root filesystem: they are mount points, and the initramfs's run-init
# moves its own /dev, /proc and /sys into them before handing over to systemd.
# rsync drops the excluded directories entirely, so the copy came out without
# /dev, /proc, /sys, /run, /mnt and /media and the eMMC mounted its root and
# then died with "run-init: opening console: No such file or directory" /
# "Target filesystem doesn't have requested /sbin/init" / "No init found" -
# the kernel and the kpart were fine, which is what made it look like a
# firmware problem. Modes are Debian's.
for _mp in dev:755 proc:555 sys:555 run:755 mnt:755 media:755; do
	install -d -m "${_mp#*:}" -o root -g root "$MNT/${_mp%:*}"
done
unset _mp

# The copy is a different machine, so it must not inherit the card's identity:
# a shared machine id means a shared journal and DHCP identity, and shared host
# keys mean two machines with one SSH identity. Emptying the id makes systemd
# generate a new one at its first boot, and the sshd-keygen drop-in
# (scripts/rootfs-setup.sh) generates the host keys there.
: >"$MNT/etc/machine-id"
rm -f "$MNT"/etc/ssh/ssh_host_*

# Passwordless sudo is the live image's policy only: drop it from the copy and
# give the user the password asked above, so sudo on the installed system asks.
drop_live_sudoers "$MNT"
printf '%s:%s\n' "$INSTALL_USER" "$INSTALL_PASSWORD" | chroot "$MNT" chpasswd ||
	die "could not set $INSTALL_USER's password on $MNT"
# The user now has a password of their own: the live marker must not follow,
# and /etc/hayato/installation marks the installed target (matching the Rust installer).
rm -f "$MNT/etc/hayato/default-password"
install -d -m 0755 "$MNT/etc/hayato"
printf '{"installed_by":"install-emmc.sh","installed_at_epoch":%s,"installed_at":"%s"}\n' \
	"$(date -u +%s)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
	>"$MNT/etc/hayato/installation"
chmod 0644 "$MNT/etc/hayato/installation"
unset INSTALL_PASSWORD

# A rootfs that cannot be entered must never reach the kernel partition, or the
# next reboot dies without a console to say why.
[ -d "$MNT/dev" ] ||
	die "$MNT/dev missing: run-init could not move devtmpfs into the new root"
[ -e "$MNT/sbin/init" ] ||
	die "$MNT/sbin/init missing: the boot would stop with 'No init found'"

boot_write_fstab "$MNT"

log "Installing $BOOT_TYPE boot target for eMMC root (root=UUID=$ROOT_UUID, kernel $KERNEL_RELEASE)"
boot_install "$MNT" "$BLOCK" "root=UUID=$ROOT_UUID rootwait rw"
boot_layout_umount "$MNT" || die "could not unmount $MNT; the eMMC copy may be incomplete"
trap - EXIT

if [ "$BOOT_TYPE" = "depthcharge" ]; then
	log "Done. Reboot and boot the internal disk (the eMMC)."
	log "  This firmware shows a developer-mode menu instead of the Ctrl+D/Ctrl+U screen:"
	log "  'internal disk' is the eMMC, 'external disk' is the microSD. With the card out"
	log "  the internal one is the only choice; with the card in, pick it in the menu."
	log "  After a kernel update on the eMMC system, run /usr/libexec/hayato/install-boot.sh there."
	cgpt show "$BLOCK"
else
	log "Done. Remove installation media and reboot into $BOOT_TYPE storage on $BLOCK."
	parted -s "$BLOCK" print || true
fi
