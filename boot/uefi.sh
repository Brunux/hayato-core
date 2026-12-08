#!/bin/bash
# Standard UEFI EBBR boot backend (GPT EFI System Partition + ext4 root + systemd-boot).
# Implements the uniform hayato-core boot_* interface.

# Shared disk rails (partition enumeration, mounted/udisks2 refusal, label
# and mount re-checks): the same ones depthcharge gets through lib-cgpt.sh.
# shellcheck disable=SC1091
. "${CORE_SCRIPTS_DIR:-$CORE_DIR/scripts}/lib-disk.sh"

UEFI_ESP_MIB="${deviceinfo_boot_size_mib:-512}"

_uefi_wait_parts() {
	local disk="$1"
	partprobe "$disk" 2>/dev/null || true
	partx -d "$disk" 2>/dev/null || true
	partx -a "$disk" 2>/dev/null || blockdev --rereadpt "$disk" 2>/dev/null || true
	command -v udevadm >/dev/null 2>&1 && udevadm settle || sleep 2
}

_uefi_parts() {
	local disk="$1"
	EFI_PART="$(_ensure_part_node "$disk" 1)"
	ROOT_PART="$(_ensure_part_node "$disk" 2)"
	[ -n "$EFI_PART" ] && [ -n "$ROOT_PART" ] || die "could not resolve UEFI partitions on $disk"
	[ "$EFI_PART" != "$disk" ] && [ "$ROOT_PART" != "$disk" ] ||
		die "refusing to operate on whole disk $disk"
	# shellcheck disable=SC2034
	BOOT_PART="$EFI_PART"
}

boot_release() {
	disk_release "$1"
}

boot_layout_create() {
	local disk="$1"
	[ "$UEFI_ESP_MIB" -ge 128 ] || die "UEFI_ESP_MIB=$UEFI_ESP_MIB too small (need >= 128 MiB)"
	local esp_end="$((1 + UEFI_ESP_MIB))MiB"
	parted -s "$disk" \
		mktable gpt \
		mkpart hayato_efi fat32 1MiB "$esp_end" \
		set 1 esp on \
		mkpart hayato_root ext4 "$esp_end" 100%
	_uefi_wait_parts "$disk"
	_uefi_parts "$disk"
}

boot_layout_mount() {
	local disk="$1" mnt="$2"
	_uefi_parts "$disk"
	disk_assert_label "$EFI_PART" hayato_efi
	disk_assert_label "$ROOT_PART" hayato_root
	disk_assert_unmounted "$EFI_PART" "$ROOT_PART"
	command -v mkfs.vfat >/dev/null || die "no mkfs.vfat on this system (install dosfstools)"
	log "Formatting $EFI_PART (vfat, label HAYATO_EFI)"
	mkfs.vfat -F 32 -n HAYATO_EFI "$EFI_PART" >/dev/null
	BOOT_UUID="$(blkid -s UUID -o value "$EFI_PART")"
	log "Formatting $ROOT_PART (ext4, label hayato_root)"
	mkfs.ext4 -F -q -m 1 -E lazy_itable_init=0,lazy_journal_init=0 -L hayato_root "$ROOT_PART" >/dev/null
	ROOT_UUID="$(blkid -s UUID -o value "$ROOT_PART")"
	[ -n "$BOOT_UUID" ] && [ -n "$ROOT_UUID" ] || die "could not read UEFI partition UUIDs on $disk"

	mkdir -p "$mnt"
	mount -o noatime,commit=60 "$ROOT_PART" "$mnt"
	mkdir -p "$mnt/boot/efi"
	mount "$EFI_PART" "$mnt/boot/efi"
}

boot_layout_umount() {
	local mnt="$1"
	sync
	if mountpoint -q "$mnt/boot/efi"; then umount "$mnt/boot/efi" || return 1; fi
	if mountpoint -q "$mnt"; then umount "$mnt" || return 1; fi
	return 0
}

boot_write_fstab() {
	local mnt="$1"
	cat >"$mnt/etc/fstab" <<EOF
UUID=$ROOT_UUID	/	ext4	defaults,noatime,commit=60	0 1
UUID=$BOOT_UUID	/boot/efi	vfat	umask=0077,noatime	0 2
EOF
}

# Populate systemd-boot / EFI fallback inside <rootfs>/boot/efi.
#
# Boots the newest complete kernel (boot_newest_kernel, the rule all backends
# share) and keeps exactly one rollback slot, hayato-prev.conf. The slot is
# only *moved* when the active kernel changes: a second sync of the same kernel
# (any `update-initramfs -u` after an upgrade) keeps the previous slot and its
# files, and the prune deletes only what neither entry references.
boot_install() {
	local rootfs="$1" _target="${2:-}" cmdline_extra="${3:-}"
	local esp="$rootfs/boot/efi"
	local vmlinuz initrd cmdline rel dtb_rel=""
	local entries="$esp/loader/entries"

	rel="$(boot_newest_kernel "$rootfs")" ||
		die "no complete kernel (vmlinuz-*, initrd.img-*) in $rootfs/boot"
	vmlinuz="$rootfs/boot/vmlinuz-$rel"
	initrd="$rootfs/boot/initrd.img-$rel"

	cmdline="$(_boot_build_cmdline "$rootfs" "$cmdline_extra")"

	mkdir -p "$esp/hayato" "$entries" "$esp/EFI/BOOT"

	local cur_rel="" prev_rel=""
	[ -f "$entries/hayato.conf" ] &&
		cur_rel="$(sed -n 's|^linux[[:space:]]\+/hayato/vmlinuz-||p' "$entries/hayato.conf" | head -n1)"
	if [ -n "$cur_rel" ] && [ "$cur_rel" != "$rel" ] &&
		[ -f "$esp/hayato/vmlinuz-$cur_rel" ] && [ -f "$esp/hayato/initrd.img-$cur_rel" ]; then
		# The active kernel changes: it becomes the rollback slot.
		prev_rel="$cur_rel"
		sed "s|^title[[:space:]].*|title   Hayato (previous: $prev_rel)|" \
			"$entries/hayato.conf" >"$entries/hayato-prev.conf"
	elif [ -f "$entries/hayato-prev.conf" ]; then
		# Same kernel again (or no usable active entry): keep the slot it had.
		prev_rel="$(sed -n 's|^linux[[:space:]]\+/hayato/vmlinuz-||p' "$entries/hayato-prev.conf" | head -n1)"
		if [ -z "$prev_rel" ] || [ "$prev_rel" = "$rel" ] ||
			[ ! -f "$esp/hayato/vmlinuz-$prev_rel" ] || [ ! -f "$esp/hayato/initrd.img-$prev_rel" ]; then
			# A slot pointing at missing files only fails at the boot menu.
			rm -f "$entries/hayato-prev.conf"
			prev_rel=""
		fi
	fi

	cp "$vmlinuz" "$esp/hayato/vmlinuz-$rel"
	cp "$initrd" "$esp/hayato/initrd.img-$rel"

	# Prune stale kernel/initrd pairs from the ESP, keeping only the
	# files the two entries reference.
	local old_f old_rel
	for old_f in "$esp/hayato"/vmlinuz-* "$esp/hayato"/initrd.img-*; do
		[ -f "$old_f" ] || continue
		old_rel="$(basename "$old_f")"
		old_rel="${old_rel#vmlinuz-}"
		old_rel="${old_rel#initrd.img-}"
		if [ "$old_rel" != "$rel" ] && { [ -z "$prev_rel" ] || [ "$old_rel" != "$prev_rel" ]; }; then
			rm -f "$old_f"
		fi
	done

	if [ -n "${deviceinfo_dtb:-}" ] && [ -d "$rootfs/boot/dtbs" ]; then
		local dtb_match
		dtb_match="$(boot_dtb_match "$rootfs/boot/dtbs")"
		if [ -n "$dtb_match" ]; then
			dtb_rel="${dtb_match#"$rootfs/boot/dtbs/"}"
			mkdir -p "$esp/hayato/dtbs/$(dirname "$dtb_rel")"
			cp "$dtb_match" "$esp/hayato/dtbs/$dtb_rel"
		fi
	elif [ -z "${deviceinfo_dtb:-}" ] && [ -d "$rootfs/boot/dtbs" ]; then
		mkdir -p "$esp/dtb"
		cp -a "$rootfs/boot/dtbs/." "$esp/dtb/"
	fi

	cat >"$esp/loader/loader.conf" <<'EOF'
default hayato.conf
timeout 1
console-mode max
EOF
	{
		printf 'title   Hayato (%s)\n' "$rel"
		printf 'linux   /hayato/vmlinuz-%s\n' "$rel"
		printf 'initrd  /hayato/initrd.img-%s\n' "$rel"
		[ -n "$dtb_rel" ] && printf 'devicetree /hayato/dtbs/%s\n' "$dtb_rel"
		printf 'options %s\n' "$cmdline"
	} >"$esp/loader/entries/hayato.conf"

	local efi_stub efi_found=0
	for efi_stub in \
		"$rootfs/usr/lib/systemd/boot/efi/systemd-bootaa64.efi" \
		"$rootfs/usr/lib/systemd/boot/efi/systemd-bootx64.efi"; do
		if [ -f "$efi_stub" ]; then
			local dest_name="BOOTAA64.EFI"
			case "$efi_stub" in *x64.efi) dest_name="BOOTX64.EFI" ;; esac
			cp "$efi_stub" "$esp/EFI/BOOT/$dest_name"
			mkdir -p "$esp/EFI/systemd"
			cp "$efi_stub" "$esp/EFI/systemd/$(basename "$efi_stub")"
			efi_found=1
			break
		fi
	done
	[ "$efi_found" -eq 1 ] ||
		die "systemd-boot EFI binary not found under $rootfs/usr/lib/systemd/boot/efi/ (install systemd-boot-efi)"
	log "UEFI boot entry written ($esp/loader/entries/hayato.conf)"
}

boot_update_running() {
	local root_uuid extra=""
	root_uuid="$(findmnt -n -o UUID / 2>/dev/null || true)"
	[ -n "$root_uuid" ] && extra="root=UUID=$root_uuid rootwait rw"
	extra="${extra}$(boot_resume_args)"
	boot_install / / "$extra"
}
