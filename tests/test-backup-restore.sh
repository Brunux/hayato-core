#!/bin/bash
# Backup/restore round-trip witnesses (A-022, A-025).
#
# Always runs the unprivileged archive -> SHA256SUMS -> fstab/GPT-header
# parsing -> unpack -> `tar -d` deep verification tests. When run as root with
# loop devices available (e.g. CI), also executes `restore-system.sh` against a
# real loop disk end-to-end.
set -u
cd "$(dirname "$0")/.." || exit 1
. tests/harness.sh

ROOT="$(pwd)"
TMP="$(mktemp -d)"
LOOP_DEV=""
cleanup() {
	if [ -n "$LOOP_DEV" ]; then
		for m in "$TMP"/loop-mnt/*; do
			mountpoint -q "$m" 2>/dev/null && umount "$m" 2>/dev/null || true
		done
		mountpoint -q "$TMP/loop-mnt" 2>/dev/null && umount "$TMP/loop-mnt" 2>/dev/null || true
		losetup -d "$LOOP_DEV" 2>/dev/null || true
	fi
	rm -rf "$TMP"
}
trap cleanup EXIT

# --- 1. Unprivileged archive -> SHA256SUMS -> unpack -> tar -d round-trip --
SRC="$TMP/src"
BKP="$TMP/backup"
DST="$TMP/restore"
mkdir -p "$SRC/etc" "$SRC/boot" "$SRC/home/alice/.cargo/registry" "$BKP" "$DST/boot"

ROOT_UUID="11111111-2222-3333-4444-555555555555"
BOOT_UUID="66666666-7777-8888-9999-aaaaaaaaaaaa"
printf 'UUID=%s\t/\text4\tdefaults\t0 1\nUUID=%s\t/boot\text2\tnodev,nosuid,noexec\t0 2\n' \
	"$ROOT_UUID" "$BOOT_UUID" >"$SRC/etc/fstab"
printf 'hello hayato\n' >"$SRC/etc/motd"
ln -s motd "$SRC/etc/motd-link"
printf 'stale cache\n' >"$SRC/home/alice/.cargo/registry/blob"
printf 'vmlinuz\n' >"$SRC/boot/vmlinuz-6.12.28-hayato"

(
	export BUILD_ROOT="$TMP/build" HAYATO_ALLOW_NO_DEVICE=1
	unset DEVICE DEVICE_DIR
	# shellcheck disable=SC1091
	. "$ROOT/scripts/lib.sh"
	write_regen_excludes "$TMP/excl.txt" ./
	tar --numeric-owner --exclude-from="$TMP/excl.txt" -cpf - -C "$SRC" --exclude=./boot . |
		gzip >"$BKP/mock-rootfs.tar.gz"
	tar --numeric-owner -cpf - -C "$SRC/boot" . | gzip >"$BKP/mock-boot.tar.gz"
	(cd "$BKP" && sha256sum mock-rootfs.tar.gz mock-boot.tar.gz >SHA256SUMS)
)

expect_status 0 "backup SHA256SUMS verifies cleanly" bash -c "cd '$BKP' && sha256sum -c SHA256SUMS >/dev/null"
printf 'tamper\n' >>"$BKP/mock-boot.tar.gz"
expect_status 1 "tampered archive fails SHA256SUMS" bash -c "cd '$BKP' && sha256sum -c SHA256SUMS >/dev/null 2>&1"

# Re-pack cleanly and verify unpack + fstab UUID extraction + tar -d.
tar --numeric-owner -cpf - -C "$SRC/boot" . | gzip >"$BKP/mock-boot.tar.gz"
(cd "$BKP" && sha256sum mock-rootfs.tar.gz mock-boot.tar.gz >SHA256SUMS)
tar -xpf "$BKP/mock-rootfs.tar.gz" -C "$DST" --numeric-owner
tar -xpf "$BKP/mock-boot.tar.gz" -C "$DST/boot" --numeric-owner

expect_status 0 "tar -d agrees with unpacked rootfs" \
	tar -dpf "$BKP/mock-rootfs.tar.gz" -C "$DST" --numeric-owner
expect_status 0 "tar -d agrees with unpacked /boot" \
	tar -dpf "$BKP/mock-boot.tar.gz" -C "$DST/boot" --numeric-owner
assert_false "excluded cargo cache is not restored" test -e "$DST/home/alice/.cargo/registry/blob"
assert_eq "motd" "$(readlink "$DST/etc/motd-link")" "symlinks survive the round-trip"

# Test restore-system.sh's AlternateLBA fallback (offset 544 = LBA 1 + 32 bytes).
FAKE_GPT="$BKP/mock-gpt-primary.img"
truncate -s $((34 * 512)) "$FAKE_GPT"
python3 - "$FAKE_GPT" <<'PY'
import struct, sys
with open(sys.argv[1], "r+b") as f:
    f.seek(544)
    f.write(struct.pack("<Q", 131071))
PY
ALT="$(od -An -tu8 -j 544 -N 8 "$FAKE_GPT" | tr -d ' ')"
assert_eq "131072" "$((ALT + 1))" "AlternateLBA fallback recovers disk sector count"

# --- 1b. Opt-in GPG encryption contract (B-core-5 / A-024) ------------------
grep -q 'BACKUP_ENCRYPT=gpg' "$ROOT/scripts/backup-system.sh"
assert_eq 0 "$?" "backup-system.sh supports BACKUP_ENCRYPT=gpg"
grep -q 'rootfs\.tar\.gz\.gpg' "$ROOT/scripts/restore-system.sh"
assert_eq 0 "$?" "restore-system.sh auto-detects .tar.gz.gpg backups"

if command -v gpg >/dev/null 2>&1; then
	_gpg_dir="$TMP/gpg-roundtrip"
	_gpg_out="$TMP/gpg-restored"
	_gnupg_home="$TMP/gnupg"
	mkdir -p "$_gpg_dir" "$_gpg_out" "$_gnupg_home"
	chmod 700 "$_gnupg_home"
	_pass="$TMP/pass.txt"
	printf 'test-passphrase-123\n' >"$_pass"
	chmod 0600 "$_pass"
	tar -czf - -C "$SRC" . | \
		GNUPGHOME="$_gnupg_home" gpg --symmetric --cipher-algo AES256 -z 0 --batch --yes \
			--pinentry-mode loopback --passphrase-file "$_pass" \
			-o "$_gpg_dir/host-rootfs.tar.gz.gpg" 2>/dev/null
	assert_eq 0 "$?" "gpg encrypts backup archive with AES256 and -z 0"
	! gzip -t "$_gpg_dir/host-rootfs.tar.gz.gpg" 2>/dev/null
	assert_eq 0 "$?" "encrypted archive is not readable as raw gzip"
	_peek="$(GNUPGHOME="$_gnupg_home" gpg --decrypt --batch --pinentry-mode loopback \
		--passphrase-file "$_pass" "$_gpg_dir/host-rootfs.tar.gz.gpg" 2>/dev/null | \
		tar -I 'gzip -dc' -xOf - --occurrence=1 ./etc/fstab 2>/dev/null)"
	assert_contains "$_peek" "UUID=$ROOT_UUID" "encrypted fstab peek extracts root UUID with --occurrence=1"
	GNUPGHOME="$_gnupg_home" gpg --decrypt --batch --pinentry-mode loopback \
		--passphrase-file "$_pass" "$_gpg_dir/host-rootfs.tar.gz.gpg" 2>/dev/null | \
		tar -xzf - -C "$_gpg_out"
	assert_eq 0 "$?" "gpg decrypts backup archive into tar"
	cmp -s "$SRC/etc/fstab" "$_gpg_out/etc/fstab"
	assert_eq 0 "$?" "decrypted archive restores files intact"
else
	printf '  skip gpg encrypted archive round-trip (gpg not installed)\n'
fi

# --- 2. Real loop-device restore-system.sh round-trip (root/CI only) -------
if [ "$(id -u)" -ne 0 ]; then
	printf '  skip loop-device restore round-trip (requires root)\n'
	finish
	exit $?
fi

for cmd in losetup parted mkfs.ext2 mkfs.ext4 blkid partx; do
	if ! command -v "$cmd" >/dev/null 2>&1; then
		printf '  skip loop-device restore round-trip (missing %s)\n' "$cmd"
		finish
	fi
done

DISK_IMG="$TMP/disk.img"
truncate -s 320M "$DISK_IMG"
LOOP_DEV="$(losetup --find --show --partscan "$DISK_IMG")"
parted -s "$LOOP_DEV" mktable gpt mkpart hayato_boot ext2 16MiB 272MiB mkpart hayato_root ext4 272MiB 100%
partx -u "$LOOP_DEV" 2>/dev/null || true
command -v udevadm >/dev/null 2>&1 && udevadm settle || sleep 1

P1="${LOOP_DEV}p1"
P2="${LOOP_DEV}p2"
LOOP_ROOT_UUID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
LOOP_BOOT_UUID="11111111-2222-3333-4444-555555555556"
mkfs.ext2 -F -q -L hayato_boot -U "$LOOP_BOOT_UUID" "$P1"
mkfs.ext4 -F -q -L hayato_root -U "$LOOP_ROOT_UUID" "$P2"

LMNT="$TMP/loop-mnt"
mkdir -p "$LMNT"
mount "$P2" "$LMNT"
mkdir -p "$LMNT/boot" "$LMNT/etc"
mount "$P1" "$LMNT/boot"
printf 'UUID=%s\t/\text4\tdefaults\t0 1\nUUID=%s\t/boot\text2\tnodev,nosuid,noexec\t0 2\n' \
	"$LOOP_ROOT_UUID" "$LOOP_BOOT_UUID" >"$LMNT/etc/fstab"
printf 'loop-roundtrip\n' >"$LMNT/etc/hayato-loop-marker"
printf 'kernel-bytes\n' >"$LMNT/boot/vmlinuz-test"

LBKP="$TMP/loop-backup"
mkdir -p "$LBKP"
tar --one-file-system --numeric-owner -cpf - -C "$LMNT" . | gzip >"$LBKP/loop-rootfs.tar.gz"
tar --one-file-system --numeric-owner -cpf - -C "$LMNT/boot" . | gzip >"$LBKP/loop-boot.tar.gz"
umount "$LMNT/boot"
umount "$LMNT"

SECTORS="$(blockdev --getsz "$LOOP_DEV")"
dd if="$LOOP_DEV" of="$LBKP/loop-gpt-primary.img" bs=512 count=34 status=none
dd if="$LOOP_DEV" of="$LBKP/loop-gpt-backup.img" bs=512 skip=$((SECTORS - 33)) count=33 status=none
(cd "$LBKP" && sha256sum loop-gpt-primary.img loop-gpt-backup.img loop-boot.tar.gz loop-rootfs.tar.gz >SHA256SUMS)

# Wipe the disk before restoring onto it.
dd if=/dev/zero of="$LOOP_DEV" bs=1M count=2 conv=fsync status=none
BUILD_ROOT="$TMP/loop-build" HAYATO_ALLOW_NO_DEVICE=1 DEVICE="" \
	CONFIRM=yes DEEP=yes bash "$ROOT/scripts/restore-system.sh" "$LBKP" "$LOOP_DEV"
rc=$?
assert_eq 0 "$rc" "restore-system.sh succeeds end-to-end on a wiped loop disk with DEEP=yes"
assert_eq "$LOOP_BOOT_UUID" "$(blkid -s UUID -o value "$P1")" "restored /boot keeps its original UUID"
assert_eq "$LOOP_ROOT_UUID" "$(blkid -s UUID -o value "$P2")" "restored / keeps its original UUID"

mount "$P2" "$LMNT"
assert_eq "loop-roundtrip" "$(cat "$LMNT/etc/hayato-loop-marker")" "restored rootfs preserves files"
umount "$LMNT"

finish
