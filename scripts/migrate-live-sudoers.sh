#!/bin/bash
# Remove passwordless sudo from an INSTALLED system (core/AGENTS.md "Sudo and
# default-password policy"). Run by the hayato-core postinst on every upgrade.
#
# Usage: migrate-live-sudoers.sh [--dry-run] [ROOT]
#
# Does nothing on the live image (no /etc/hayato/installation): there
# 90-hayato-live is the policy. On an installed system it removes every
# /etc/sudoers.d file whose only rule is `%sudo ALL=(ALL) NOPASSWD:ALL` (the
# live drop-in, and the per-user 99-<user> file older installers wrote), unless
# an account that rule serves has no usable password (empty, `!` or `*`
# locked): removing it then would leave nobody able to use sudo, so the file is
# kept and a warning says what to do.
#
# Exit status: 0 nothing (left) to remove, 1 a file was (or, with --dry-run,
# would be) removed, 2 a file was kept because an account has no usable password.
set -u

DRY=0
ROOT=""
for _a in "$@"; do
	case "$_a" in
	--dry-run) DRY=1 ;;
	*) ROOT="${_a%/}" ;;
	esac
done

RULE='%sudo ALL=(ALL) NOPASSWD:ALL'
say() { printf 'hayato-core: %s\n' "$*"; }

[ -e "$ROOT/etc/hayato/installation" ] || exit 0

# The members of group sudo, read from the files so this works on any root.
sudo_members() {
	awk -F: '$1 == "sudo" { gsub(",", " ", $4); print $4 }' "$ROOT/etc/group" 2>/dev/null
}
# usable_password <user>: a hash that is not empty and not locked.
usable_password() {
	local h
	h="$(awk -F: -v u="$1" '$1 == u { print $2; found = 1 } END { if (!found) print "*" }' \
		"$ROOT/etc/shadow" 2>/dev/null)"
	case "$h" in
	"" | '!'* | '*'*) return 1 ;;
	esac
	return 0
}

status=0
for f in "$ROOT"/etc/sudoers.d/*; do
	[ -f "$f" ] || continue
	body="$(grep -vE '^[[:space:]]*(#|$)' "$f" 2>/dev/null || true)"
	[ "$body" = "$RULE" ] || continue
	users="$(sudo_members)"
	case "${f##*/}" in 99-*) users="$users ${f##*/99-}" ;; esac
	bad=""
	for u in $users; do
		usable_password "$u" || bad="$bad $u"
	done
	if [ -n "$bad" ]; then
		say "WARN: keeping passwordless sudo in ${f#"$ROOT"} because these accounts have no usable password:$bad"
		say "      set one with 'sudo passwd <user>', then run $0 (or reinstall hayato-core)"
		status=2
		continue
	fi
	if [ "$DRY" = 1 ]; then
		say "would remove passwordless sudo: ${f#"$ROOT"}"
	else
		rm -f "$f" && say "removed passwordless sudo: ${f#"$ROOT"} (sudo now asks for your password)"
	fi
	[ "$status" = 2 ] || status=1
done
exit "$status"
