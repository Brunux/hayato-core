#!/bin/bash
# Disk safety helpers shared by every boot backend (boot/depthcharge.sh through
# lib-cgpt.sh, boot/uefi.sh, boot/extlinux.sh) and the scripts that write a
# whole disk (write-sd.sh, install-emmc.sh, restore-system.sh).
#
# Sourced after lib.sh (or a caller that defines die/log/warn). One copy of each
# rail, so the three backends cannot drift apart again:
#   disk_partitions      the partitions *of this disk*, asked from the kernel
#   disk_release         refuse a mounted disk, turn its swap off, refuse udisks2
#   _ensure_part_node    resolve partition N by number (mknod in containers)
#   disk_assert_unmounted  re-check right before mkfs (udisks2 races partx -a)
#   disk_assert_label    a resolved partition carries the label it was made with
#   disk_holds_root      the running root (or <mountpoint>) lives on this disk

[ -n "${_LIB_DISK_SH_LOADED:-}" ] && return 0
_LIB_DISK_SH_LOADED=1

# Print the partition nodes of <disk>, one per line. Enumerated by the kernel
# (lsblk, then /sys/block/<disk>/), never by a name glob: "/dev/loop1"[0-9]*
# also matches /dev/loop10, /dev/loop12 ... - unrelated devices, typically a
# developer host's snap squashfs mounts.
disk_partitions() {
	local disk="$1" kname p out=""
	out="$(lsblk -nrpo PATH "$disk" 2>/dev/null || true)"
	if [ -n "$out" ]; then
		printf '%s\n' "$out" | while IFS= read -r p; do
			[ -n "$p" ] && [ "$p" != "$disk" ] && printf '%s\n' "$p"
		done
		return 0
	fi
	kname="$(basename "$disk")"
	for p in /sys/block/"$kname"/"$kname"*; do
		[ -e "$p/partition" ] || continue
		printf '/dev/%s\n' "$(basename "$p")"
	done
}

# Prepare a disk for repartitioning.
#
# mount_disk() in pmb/install/blockdevice.py refuses to touch a disk when any of
# its partitions is mounted ("is mounted! Will not attempt to format this!") and
# the same refusal is kept here instead of silently unmounting: a card the
# desktop auto-mounted has to be unmounted on purpose. Active swap is turned off
# as well - mkfs on a live swap partition fails - and no signature is wiped:
# the partitioner writes both GPT tables and `mkfs -F` overwrites the rest.
disk_release() {
	local _disk="$1" _part
	for _part in "$_disk" $(disk_partitions "$_disk"); do
		# `mountpoint -q "$_part"` is the obvious test and it is the wrong one:
		# it asks whether that path *is* a mount point, which a device node never
		# is. The mount table has to be searched by source instead.
		if findmnt -rn -S "$_part" >/dev/null 2>&1 || grep -qs "^$_part " "${HAYATO_PROC_MOUNTS:-/proc/mounts}"; then
			die "$_part is mounted; unmount it first (udisksctl unmount -b $_part) and run again"
		fi
		swapoff "$_part" 2>/dev/null || true
	done
	# Masking udisks2 does not stop a daemon that is already running, and a
	# running one auto-mounts the partitions the moment the new table appears:
	# the partitioner then fails *after* the table was replaced. Refusing here
	# is the same choice as refusing a mounted partition, one step earlier.
	if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet udisks2 2>/dev/null; then
		die "udisks2 is running and auto-mounts a partition as soon as the new table appears,
leaving the write half done; stop it for the run and start it again afterwards:
  sudo systemctl stop udisks2"
	fi
}

# Overridable in tests so fake-layout runs can validate _ensure_part_node
# without real block devices.
_is_block_dev() {
	[ -b "$1" ]
}

# Ensure a partition device node exists in /dev even inside a container where
# udevd does not populate /dev/loop0pN automatically after partx -a.
_ensure_part_node() {
	local _disk="$1" _partn="$2" _part="" _sys="" _devnum="" _kname=""
	_part="$(lsblk -nro PATH,PARTN "$_disk" 2>/dev/null | awk -v n="$_partn" '$2 == n { print $1; exit }')"
	if [ -n "$_part" ] && _is_block_dev "$_part"; then
		printf '%s\n' "$_part"
		return 0
	fi
	_kname="$(basename "$_disk")"
	for _sys in "/sys/block/${_kname}/${_kname}p${_partn}" "/sys/block/${_kname}/${_kname}${_partn}"; do
		if [ -r "$_sys/dev" ]; then
			_devnum="$(tr -d ' \t\r\n' <"$_sys/dev")"
			case "$_disk" in
			*[0-9]) _part="${_disk}p${_partn}" ;;
			*) _part="${_disk}${_partn}" ;;
			esac
			if ! _is_block_dev "$_part" && [ -n "${_devnum%:*}" ] && [ -n "${_devnum#*:}" ]; then
				mknod -m 0660 "$_part" b "${_devnum%:*}" "${_devnum#*:}" 2>/dev/null || true
			fi
			if _is_block_dev "$_part"; then
				printf '%s\n' "$_part"
				return 0
			fi
		fi
	done
	printf '%s\n' "$_part"
}

# disk_release() runs before the new table exists. On a desktop session udisks2
# auto-mounts the partitions within a second of `partx -a`, and mkfs then fails
# *after* the GPT was rewritten. Checked again right before formatting.
disk_assert_unmounted() {
	local _p
	for _p in "$@"; do
		if findmnt -rn -S "$_p" >/dev/null 2>&1; then
			die "$_p was mounted (udisks2 auto-mounts a new partition); unmount it and run again:
  udisksctl unmount -b $_p    (and stop udisks2 for the run: sudo systemctl stop udisks2)"
		fi
	done
}

# A partition resolved by number must carry the GPT name it was created with;
# a wrong resolution has to fail before mkfs, not format the wrong partition.
# blkid is the fallback for a container without udev (no lsblk PARTLABEL).
disk_assert_label() {
	local _p="$1" _want="$2" _l
	_l="$(lsblk -nro PARTLABEL "$_p" 2>/dev/null | head -n1)"
	[ -n "$_l" ] || _l="$(blkid -s PARTLABEL -o value "$_p" 2>/dev/null || true)"
	[ "$_l" = "$_want" ] ||
		die "$_p is not the $_want partition (label '${_l:-none}'): partition resolution is wrong"
}

# Succeed when the filesystem mounted at <mountpoint> (default /) lives on
# <disk>. Resolved through the block layer, not by comparing names: a root
# reported as /dev/root, /dev/mapper/* or a by-uuid link has no "<disk>pN" in
# its name, and mmcblk1 is a name prefix of mmcblk10.
disk_holds_root() {
	local disk kname src majmin sys names
	disk="$(readlink -f "$1" 2>/dev/null || printf '%s' "$1")"
	kname="${disk##*/}"
	src="$(findmnt -n -o SOURCE "${2:-/}" 2>/dev/null || true)"
	[ -n "$src" ] || return 1
	[ -e "$src" ] && src="$(readlink -f "$src")"
	[ "$src" = "$disk" ] && return 0
	# -s walks from the device down to the disks it sits on (dm/crypt/lvm too).
	# Captured, not piped into `grep -q`: under pipefail the SIGPIPE an early
	# grep exit gives lsblk would read as "not on this disk".
	names="$(lsblk -nrso NAME "$src" 2>/dev/null || true)"
	case "
$names
" in
	*"
$kname
"*) return 0 ;;
	esac
	majmin="$(findmnt -n -o MAJ:MIN "${2:-/}" 2>/dev/null || true)"
	if [ -n "$majmin" ] && [ -e "/sys/dev/block/$majmin" ]; then
		sys="$(readlink -f "/sys/dev/block/$majmin")"
		case "$sys/" in
		*/block/"$kname"/*) return 0 ;;
		esac
	fi
	return 1
}
