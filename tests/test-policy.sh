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

finish
