#!/bin/bash
# Static checks on the policy files the image and hayato-core ship:
# the live-only sudo drop-in (core/AGENTS.md "Sudo and default-password
# policy") and the systemd-user-sessions override (greetd must not wait for
# NetworkManager). The scripts run as root in a chroot, so their text is read.
set -u
cd "$(dirname "$0")/.." || exit 1
. tests/harness.sh

SETUP="$(cat scripts/rootfs-setup.sh)"
DEB="$(cat scripts/build-core-deb.sh)"

assert_contains "$SETUP" "cat >/etc/sudoers.d/90-hayato-live" \
	"rootfs-setup.sh writes passwordless sudo as the live-only drop-in"
assert_not_contains "$SETUP" 'NOPASSWD:ALL" >/etc/sudoers.d/99-' \
	"rootfs-setup.sh no longer writes a per-user NOPASSWD drop-in"
assert_contains "$(grep -c NOPASSWD scripts/install-emmc.sh scripts/build-core-deb.sh | sort -u)" \
	"build-core-deb.sh:0" "hayato-core ships no NOPASSWD rule"
assert_contains "$(cat scripts/install-emmc.sh)" 'drop_live_sudoers "$MNT"' \
	"install-emmc.sh removes the live drop-in from the target"

# unit_text <file> <target-path>: the heredoc body written to target-path.
unit_text() {
	awk -v t="$2" 'index($0, t "\" <<") || index($0, t " <<") { on = 1; next }
		on && /^EOF$/ { exit } on { print }' "$1"
}
U1="$(unit_text scripts/rootfs-setup.sh /etc/systemd/system/systemd-user-sessions.service)"
U2="$(unit_text scripts/build-core-deb.sh '$PKG/etc/systemd/system/systemd-user-sessions.service')"
assert_contains "$U1" "ExecStart=/usr/lib/systemd/systemd-user-sessions start" \
	"rootfs-setup.sh overrides systemd-user-sessions.service whole"
assert_eq "$U1" "$U2" "rootfs-setup.sh and hayato-core ship the same user-sessions unit"
assert_not_contains "$(grep '^After=' <<<"$U1")" "network.target" \
	"systemd-user-sessions.service is not ordered after network.target"
assert_not_contains "$DEB" '90-no-network-wait.conf" <<' \
	"the ineffective After= reset drop-in is no longer shipped"


# --- upgrade migration: installed systems lose passwordless sudo ----------
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
MIG="$(pwd)/scripts/migrate-live-sudoers.sh"
# mk_root <dir> <installed:yes|no> <alice-hash>
mk_root() {
	mkdir -p "$1/etc/sudoers.d" "$1/etc/hayato"
	[ "$2" = yes ] && : >"$1/etc/hayato/installation"
	printf 'sudo:x:27:alice\n' >"$1/etc/group"
	printf 'alice:%s:20000:0:99999:7:::\n' "$3" >"$1/etc/shadow"
	printf '%%sudo ALL=(ALL) NOPASSWD:ALL\n' >"$1/etc/sudoers.d/99-alice"
	printf '# live\n%%sudo ALL=(ALL) NOPASSWD:ALL\n' >"$1/etc/sudoers.d/90-hayato-live"
	printf 'alice ALL=(ALL) NOPASSWD: /usr/bin/true\n' >"$1/etc/sudoers.d/50-own"
}
R="$TMP/installed"; mk_root "$R" yes '$y$j9T$abc$def'
bash "$MIG" "$R" >/dev/null; st=$?
assert_eq 1 "$st" "the migration reports a removal"
assert_false "installed: the legacy 99-<user> file is removed" test -e "$R/etc/sudoers.d/99-alice"
assert_false "installed: a live-rule copy is removed" test -e "$R/etc/sudoers.d/90-hayato-live"
assert_true "installed: an administrator's own rule is kept" test -f "$R/etc/sudoers.d/50-own"
bash "$MIG" --dry-run "$R" >/dev/null; st=$?
assert_eq 0 "$st" "a second run finds nothing to remove"

R="$TMP/live"; mk_root "$R" no '$y$j9T$abc$def'
bash "$MIG" "$R" >/dev/null; st=$?
assert_eq 0 "$st" "the live image is left alone"
assert_true "live: 90-hayato-live is kept" test -f "$R/etc/sudoers.d/90-hayato-live"

for h in '' '!' '!$y$j9T$abc$def' '*'; do
	R="$TMP/locked-$RANDOM"; mk_root "$R" yes "$h"
	OUT="$(bash "$MIG" "$R")"; st=$?
	assert_eq 2 "$st" "an account with hash [$h] keeps its sudo"
	assert_true "hash [$h]: the 99-<user> file is kept" test -f "$R/etc/sudoers.d/99-alice"
	assert_contains "$OUT" "WARN" "hash [$h]: the kept file is reported"
done

R="$TMP/dry"; mk_root "$R" yes '$y$j9T$abc$def'
bash "$MIG" --dry-run "$R" >/dev/null; st=$?
assert_eq 1 "$st" "--dry-run reports what it would remove"
assert_true "--dry-run removes nothing" test -f "$R/etc/sudoers.d/99-alice"
assert_contains "$SETUP" ">/etc/hayato/default-password" \
	"rootfs-setup.sh writes the default-password marker"
assert_contains "$(cat scripts/install-emmc.sh)" 'rm -f "$MNT/etc/hayato/default-password"' \
	"install-emmc.sh does not carry the default-password marker to the target"
assert_contains "$DEB" "/usr/libexec/hayato/migrate-live-sudoers.sh || true" \
	"the hayato-core postinst runs the migration"

finish
