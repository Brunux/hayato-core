#!/bin/bash
# Standard U-Boot / SBC extlinux.conf boot backend (GPT /boot + ext4 root).
# Implements the uniform hayato-core boot_* interface.

# Shared disk rails (partition enumeration, mounted/udisks2 refusal, label
# and mount re-checks): the same ones depthcharge gets through lib-cgpt.sh.
# shellcheck disable=SC1091
. "${CORE_SCRIPTS_DIR:-$CORE_DIR/scripts}/lib-disk.sh"

EXTLINUX_BOOT_MIB="${deviceinfo_boot_size_mib:-$BOOT_SIZE_MIB}"

_extlinux_wait_parts() {
	local disk="$1"
	partprobe "$disk" 2>/dev/null || true
	partx -d "$disk" 2>/dev/null || true
	partx -a "$disk" 2>/dev/null || blockdev --rereadpt "$disk" 2>/dev/null || true
	command -v udevadm >/dev/null 2>&1 && udevadm settle || sleep 2
}

_extlinux_parts() {
	local disk="$1"
	BOOT_PART="$(_ensure_part_node "$disk" 1)"
	ROOT_PART="$(_ensure_part_node "$disk" 2)"
	[ -n "$BOOT_PART" ] && [ -n "$ROOT_PART" ] || die "could not resolve extlinux partitions on $disk"
	[ "$BOOT_PART" != "$disk" ] && [ "$ROOT_PART" != "$disk" ] ||
		die "refusing to operate on whole disk $disk"
}

boot_release() {
	disk_release "$1"
}

boot_layout_create() {
	local disk="$1"
	[ "$EXTLINUX_BOOT_MIB" -ge 256 ] || die "EXTLINUX_BOOT_MIB=$EXTLINUX_BOOT_MIB too small (need >= 256 MiB)"
	local boot_start="${deviceinfo_extlinux_start_mib:-16}"
	local boot_end="$((boot_start + EXTLINUX_BOOT_MIB))MiB"
	parted -s "$disk" \
		mktable gpt \
		mkpart hayato_boot "$BOOT_FS" "${boot_start}MiB" "$boot_end" \
		set 1 legacy_boot on \
		mkpart hayato_root ext4 "$boot_end" 100%
	_extlinux_wait_parts "$disk"
	_extlinux_parts "$disk"
}

boot_layout_mount() {
	local disk="$1" mnt="$2"
	_extlinux_parts "$disk"
	disk_assert_label "$BOOT_PART" hayato_boot
	disk_assert_label "$ROOT_PART" hayato_root
	disk_assert_unmounted "$BOOT_PART" "$ROOT_PART"
	command -v "mkfs.$BOOT_FS" >/dev/null ||
		die "no mkfs.$BOOT_FS on this system; set BOOT_FS to a filesystem it can create"
	log "Formatting $BOOT_PART ($BOOT_FS, label hayato_boot)"
	"mkfs.$BOOT_FS" -F -q -L hayato_boot "$BOOT_PART" >/dev/null
	BOOT_UUID="$(blkid -s UUID -o value "$BOOT_PART")"
	log "Formatting $ROOT_PART (ext4, label hayato_root)"
	mkfs.ext4 -F -q -m 1 -E lazy_itable_init=0,lazy_journal_init=0 -L hayato_root "$ROOT_PART" >/dev/null
	ROOT_UUID="$(blkid -s UUID -o value "$ROOT_PART")"
	[ -n "$BOOT_UUID" ] && [ -n "$ROOT_UUID" ] || die "could not read partition UUIDs on $disk"

	mkdir -p "$mnt"
	mount -o noatime,commit=60 "$ROOT_PART" "$mnt"
	mkdir -p "$mnt/boot"
	mount "$BOOT_PART" "$mnt/boot"
}

boot_layout_umount() {
	local mnt="$1"
	sync
	if mountpoint -q "$mnt/boot"; then umount "$mnt/boot" || return 1; fi
	if mountpoint -q "$mnt"; then umount "$mnt" || return 1; fi
	return 0
}

boot_write_fstab() {
	local mnt="$1"
	cat >"$mnt/etc/fstab" <<EOF
UUID=$ROOT_UUID	/	ext4	defaults,noatime,commit=60	0 1
UUID=$BOOT_UUID	/boot	$BOOT_FS	nodev,nosuid,noexec,noatime	0 2
EOF
}

# Write /boot/extlinux/extlinux.conf inside <rootfs>.
boot_install() {
	local rootfs="$1" _target="${2:-}" cmdline_extra="${3:-}"
	local boot="$rootfs/boot"
	local vmlinuz initrd cmdline rel dtb_rel=""

	rel="$(boot_newest_kernel "$rootfs")" ||
		die "no complete kernel (vmlinuz-*, initrd.img-*) in $boot"
	vmlinuz="$boot/vmlinuz-$rel"
	initrd="$boot/initrd.img-$rel"

	cmdline="$(_boot_build_cmdline "$rootfs" "$cmdline_extra")"

	if [ -n "${deviceinfo_dtb:-}" ] && [ -d "$boot/dtbs" ]; then
		# One match is pinned with FDT; several variants are left to U-Boot's
		# FDTDIR lookup by compatible (same .dtb-less glob as make-kpart).
		local dtb_glob dtb_count dtb_match
		dtb_glob="${deviceinfo_dtb%.dtb}"
		dtb_count="$(find "$boot/dtbs" -type f -path "$boot/dtbs/$dtb_glob.dtb" 2>/dev/null | wc -l)"
		if [ "$dtb_count" -eq 1 ]; then
			dtb_match="$(boot_dtb_match "$boot/dtbs")"
			dtb_rel="${dtb_match#"$boot/dtbs/"}"
		fi
	fi

	mkdir -p "$boot/extlinux"
	{
		printf 'TIMEOUT 10\n'
		printf 'DEFAULT hayato\n\n'
		printf 'LABEL hayato\n'
		printf '    MENU LABEL Hayato (%s)\n' "$rel"
		printf '    LINUX /vmlinuz-%s\n' "$rel"
		printf '    INITRD /initrd.img-%s\n' "$rel"
		if [ -n "$dtb_rel" ]; then
			printf '    FDT /dtbs/%s\n' "$dtb_rel"
		elif [ -d "$boot/dtbs" ]; then
			printf '    FDTDIR /dtbs/\n'
		fi
		printf '    APPEND %s\n' "$cmdline"
	} >"$boot/extlinux/extlinux.conf"
	log "extlinux entry written ($boot/extlinux/extlinux.conf)"
}

boot_update_running() {
	local root_uuid extra=""
	root_uuid="$(findmnt -n -o UUID / 2>/dev/null || true)"
	[ -n "$root_uuid" ] && extra="root=UUID=$root_uuid rootwait rw"
	extra="${extra}$(boot_resume_args)"
	boot_install / / "$extra"
}

# Optional hook for future SoCs that require raw U-Boot/SPL sector writes on disk.
boot_flash_spl() {
	:
}
