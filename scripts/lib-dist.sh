#!/bin/bash
# What a *published* artifact must not carry, shared by the scripts that produce
# one (make-image.sh, make-release.sh).
#
# Sourced after lib.sh, which provides die()/log()/warn() and $ROOTFS/$USERNAME.
#
# The build rootfs keeps state that belongs to the maintainer's machine on
# purpose: build-rootfs.sh imports the Wi-Fi profiles from $WIFI_DIR so the
# maintainer's own cards come up already knowing the networks. That state must
# never leave the machine it was built on:
#
#   * /etc/NetworkManager/system-connections/*.nmconnection holds the Wi-Fi PSK
#     in clear. Shipping one publishes the maintainer's Wi-Fi password.
#   * /var/lib/NetworkManager is the state NetworkManager built from them.
#   * /etc/ssh/ssh_host_* makes every installation of the image share one host
#     identity, so it stops identifying a machine at all.
#   * /etc/machine-id and /var/lib/dbus/machine-id are the same problem for
#     systemd, DHCP leases and journal files.
#   * the shipped agent's state: /home/*/.local/share/opencode holds OpenCode's
#     database, and its credential table holds the provider sign-ins of whoever
#     ran it. The image ships OpenCode signed out (tools/opencode/), so a release
#     built from a tree that has been used must not ship it signed in.
#   * the build root itself ($HOME/.cache/debian-aarch64) contains the exported
#     Wi-Fi profiles, so a copy of it inside an artifact leaks them too.
#   * Hayato Connect's identity key and paired-device list
#     (~/.local/share/hayato/connect, ~/.config/hayato/connect) and Cassette's
#     Spotify refresh token (~/.config/hayato/cassette/spotify.json): a used tree
#     would ship the maintainer's identity and sign-ins (G-019).
#   * browser profiles and keyrings (~/.config/chromium beyond the seed files
#     the desktop ships, ~/.mozilla, ~/.local/share/keyrings) hold cookies and
#     saved passwords.
#
# Two consequences shape this file:
#
# 1. Removing the state afterwards is NOT enough. Deleting a file inside an image
#    leaves its data in the filesystem's free blocks, and that is measurable: the
#    first v0.1.0 image had no *.nmconnection anywhere, `find` over the mounted
#    root found nothing, and `grep -a` over the .img still printed both SSIDs and
#    the PSK. So these paths are *excluded from the copy* (DIST_EXCLUDES) and the
#    finished artifact is searched for their contents
#    (dist_assert_no_profile_bytes), which is the check that would have caught
#    it.
# 2. /etc/machine-id is left empty rather than absent: systemd-machine-id-setup
#    generates a fresh one on first boot. The SSH host keys are simply not copied
#    because the image ships sshd-keygen.service (wanted by ssh.service), which
#    generates the ones it is missing.

# rsync patterns, anchored at the transfer root (first match wins; a `+ ` line
# keeps a path a later rule would drop: the seed Chromium profile the desktop
# ships is kept, everything a browsing session adds is not). Also excludes the build
# leftovers that would otherwise be deleted after being copied (see above) and
# /boot/efi (FAT32 ESP mounted by boot/uefi.sh before rsync and populated by
# boot_install afterward).
DIST_EXCLUDES='
/boot/efi
/etc/NetworkManager/system-connections/
/var/lib/NetworkManager/
/etc/ssh/ssh_host_*
/etc/machine-id
/var/lib/dbus/machine-id
/etc/hayato/installation
/var/lib/hayato/greeter/state.toml
/var/lib/hayato/greeter/state.json
/var/lib/bluetooth/
/var/lib/systemd/random-seed
/root/.ssh/
/root/.bash_history
/home/*/.ssh/
/home/*/.bash_history
/home/*/.zsh_history
/home/*/.python_history
/home/*/.lesshst
/home/*/.viminfo
/home/*/.netrc
/home/*/.git-credentials
/home/*/.codex/
/home/*/.claude/
/home/*/.claude.json
/home/*/.gemini/
/home/*/.config/gh/
/home/*/.cache/debian-aarch64/
/home/*/.local/share/opencode/
/home/*/.local/state/opencode/
/home/*/.cache/opencode/
/home/*/.config/opencode/service.json
/home/*/.config/opencode/auth.json
/home/*/.config/hayato/connect/
/home/*/.local/share/hayato/connect/
/home/*/.config/hayato/cassette/spotify.json
/home/*/.cache/hayato/
+ /home/*/.config/chromium/First Run
+ /home/*/.config/chromium/Local State
+ /home/*/.config/chromium/Default/
+ /home/*/.config/chromium/Default/Preferences
- /home/*/.config/chromium/Default/*
- /home/*/.config/chromium/*
/home/*/.cache/chromium/
/home/*/.mozilla/
/home/*/.local/share/keyrings/
/root/.cache/
/root/.local/
/root/.config/gh/
/var/log/journal/*
/var/log/bootstrap.log
/var/cache/apt/archives/*.deb
/var/cache/apt/archives/partial/
/tmp/repo/
'

# Write the patterns where rsync can read them: rsync -aHAX --delete
# --exclude-from=<file> <rootfs>/ <destination>/
dist_write_excludes() {
	[ -n "${1:-}" ] || die "dist_write_excludes: no destination file given"
	printf '%s\n' "$DIST_EXCLUDES" | sed '/^$/d' >"$1"
}

# dist_clear_outputs <outdir> <device>: remove what a previous make-release run
# left in a reused output directory, so an old package version or another
# kernel flavor's .deb is never staged and checksummed again (A-019). Only the
# files make-release.sh writes are touched; anything else in the directory stays.
dist_clear_outputs() {
	_o="${1%/}"
	[ -n "$_o" ] && [ -n "${2:-}" ] || die "dist_clear_outputs: usage: dist_clear_outputs <outdir> <device>"
	[ -d "$_o" ] || return 0
	rm -f "$_o"/*.deb "$_o/SHA256SUMS" "$_o/$2.img" "$_o/$2.img.xz"
}

# Make sure the state above is absent from a rootfs tree (an image mount or a
# staging tree), for callers that did not use DIST_EXCLUDES. Destructive by
# design: it runs on a copy, never on $ROOTFS.
dist_sanitize() {
	_d="${1%/}"
	# "" or "/" makes "$_d/etc" the host's /etc: refuse before the first rm.
	[ -n "$_d" ] && [ "$(readlink -f "$_d")" != / ] ||
		die "dist_sanitize: refusing to sanitize the host root ('${1:-}')"
	[ -d "$_d/etc" ] || die "dist_sanitize: $_d does not look like a root filesystem"

	log "Sanitizing $_d for publication"
	rm -rf "$_d/etc/NetworkManager/system-connections"
	rm -rf "${_d:?}"/var/lib/NetworkManager
	# NetworkManager and dbus recreate these; keeping them (empty, 0700) leaves
	# an image that looks like a normal system.
	install -d -m700 -o root -g root "$_d/etc/NetworkManager/system-connections"
	install -d -m700 -o root -g root "$_d/var/lib/NetworkManager"
	rm -rf "${_d:?}"/home/*/.cache/debian-aarch64
	# The shipped agent's state, sign-ins included (see the header). The
	# configuration itself stays: opencode.json registers hayato mcp and
	# AGENTS.md carries the manifest pin, both written by this tree. Only the
	# files a signed-in run creates are stripped.
	rm -rf "${_d:?}"/home/*/.local/share/opencode "${_d:?}"/home/*/.local/state/opencode
	rm -rf "${_d:?}"/home/*/.cache/opencode
	rm -f "${_d:?}"/home/*/.config/opencode/service.json "${_d:?}"/home/*/.config/opencode/auth.json

	rm -f "$_d"/etc/ssh/ssh_host_*
	: >"$_d/etc/machine-id"
	rm -f "$_d/var/lib/dbus/machine-id"
	rm -f "$_d/etc/hayato/installation"
	rm -f "$_d/var/lib/hayato/greeter/state.toml" "$_d/var/lib/hayato/greeter/state.json"
	rm -rf "${_d:?}"/var/lib/bluetooth/*
	rm -f "$_d/var/lib/systemd/random-seed"

	rm -rf "$_d/root/.ssh" "${_d:?}"/home/*/.ssh
	rm -f "$_d/root/.bash_history" "${_d:?}"/home/*/.bash_history "${_d:?}"/home/*/.zsh_history \
		"${_d:?}"/home/*/.python_history "${_d:?}"/home/*/.lesshst "${_d:?}"/home/*/.viminfo \
		"${_d:?}"/home/*/.netrc "${_d:?}"/home/*/.git-credentials "${_d:?}"/home/*/.claude.json
	rm -rf "${_d:?}"/home/*/.codex "${_d:?}"/home/*/.claude "${_d:?}"/home/*/.gemini \
		"${_d:?}"/home/*/.config/gh
	# Hayato Connect identity + trust store, Cassette's Spotify token, browser
	# profiles and keyrings (see the header).
	rm -rf "${_d:?}"/home/*/.config/hayato/connect "${_d:?}"/home/*/.local/share/hayato/connect \
		"${_d:?}"/home/*/.cache/hayato "${_d:?}"/home/*/.cache/chromium \
		"${_d:?}"/home/*/.mozilla "${_d:?}"/home/*/.local/share/keyrings
	rm -f "${_d:?}"/home/*/.config/hayato/cassette/spotify.json
	for _c in "$_d"/home/*/.config/chromium; do
		[ -d "$_c" ] || continue
		find "$_c" -mindepth 1 -maxdepth 1 ! -name 'First Run' ! -name 'Local State' ! -name Default \
			-exec rm -rf {} +
		[ -d "$_c/Default" ] && find "$_c/Default" -mindepth 1 -maxdepth 1 ! -name Preferences -exec rm -rf {} +
	done
	rm -rf "$_d/root/.cache" "$_d/root/.local" "$_d/root/.config/gh"
	rm -rf "${_d:?}"/var/log/journal/*
	rm -f "$_d/var/log/bootstrap.log"
	rm -rf "$_d/tmp/repo"
}

# Refuse to publish <dir> if any of the state above is still in it, as files.
dist_assert_clean() {
	_d="${1%/}"
	_bad=""

	_bad="$_bad$(find "$_d" -xdev \( -name '*.nmconnection' -o -name '*.lease' \) -print 2>/dev/null | head -5)"
	_bad="$_bad$(find "$_d/etc/ssh" -name 'ssh_host_*' -print 2>/dev/null | head -3)"
	if [ -s "$_d/etc/machine-id" ]; then
		_bad="$_bad$_d/etc/machine-id (not empty)"
	fi
	if [ -e "$_d/var/lib/dbus/machine-id" ]; then
		_bad="$_bad$_d/var/lib/dbus/machine-id"
	fi
	if [ -e "$_d/etc/hayato/installation" ]; then
		_bad="$_bad$_d/etc/hayato/installation"
	fi
	if find "$_d/root/.ssh" "$_d"/home/*/.cache/debian-aarch64 -mindepth 1 -print -quit 2>/dev/null | grep -q .; then
		_bad="$_bad$_d/root/.ssh or $_d/home/*/.cache/debian-aarch64 (not empty)"
	fi
	# The agent the image ships keeps its sign-ins in a database; an artifact that
	# still has one was made from a used tree.  `|| true` is load-bearing: find
	# exits 1 for a path that does not exist, which is exactly the state
	# dist_sanitize leaves this one in, and with the message discarded by
	# 2>/dev/null and `set -e` in the callers the assignment would end the run
	# with no output at all (hit cutting v0.4.1).
	_oc_left="$(find "$_d"/home/*/.local/share/opencode -mindepth 1 -print -quit 2>/dev/null || true)"
	if [ -n "$_oc_left" ]; then
		_bad="$_bad$_d/home/*/.local/share/opencode (not empty)"
	fi

	# Every other path the header names: a file or a non-empty directory left
	# behind means DIST_EXCLUDES or dist_sanitize missed it (A-017, G-019).
	# Globs that match nothing stay literal, and `[ -e ]` is false for them.
	for _p in \
		"$_d"/root/.bash_history "$_d"/root/.cache "$_d"/root/.local "$_d"/root/.config/gh \
		"$_d"/home/*/.bash_history "$_d"/home/*/.zsh_history "$_d"/home/*/.python_history \
		"$_d"/home/*/.lesshst "$_d"/home/*/.viminfo "$_d"/home/*/.netrc "$_d"/home/*/.git-credentials \
		"$_d"/home/*/.codex "$_d"/home/*/.claude "$_d"/home/*/.claude.json "$_d"/home/*/.gemini \
		"$_d"/home/*/.config/gh "$_d"/home/*/.ssh \
		"$_d"/home/*/.local/state/opencode "$_d"/home/*/.cache/opencode \
		"$_d"/home/*/.config/opencode/service.json "$_d"/home/*/.config/opencode/auth.json \
		"$_d"/home/*/.config/hayato/connect "$_d"/home/*/.local/share/hayato/connect \
		"$_d"/home/*/.config/hayato/cassette/spotify.json "$_d"/home/*/.cache/hayato \
		"$_d"/home/*/.cache/chromium "$_d"/home/*/.mozilla \
		"$_d"/home/*/.local/share/keyrings \
		"$_d"/var/lib/hayato/greeter/state.toml "$_d"/var/lib/hayato/greeter/state.json; do
		[ -e "$_p" ] || continue
		if [ -d "$_p" ] && [ -z "$(find "$_p" -mindepth 1 -print -quit 2>/dev/null || true)" ]; then
			continue
		fi
		_bad="$_bad
$_p"
	done
	# Chromium: only the seed profile the desktop ships may be present.
	_cr="$(find "$_d"/home/*/.config/chromium -mindepth 1 \
		! -path '*/chromium/First Run' ! -path '*/chromium/Local State' \
		! -path '*/chromium/Default' ! -path '*/chromium/Default/Preferences' \
		-print -quit 2>/dev/null || true)"
	if [ -n "$_cr" ]; then
		_bad="$_bad
$_cr (Chromium profile state beyond the shipped seed)"
	fi
	if [ -n "$(find "$_d/var/log/journal" -type f -print -quit 2>/dev/null || true)" ]; then
		_bad="$_bad
$_d/var/log/journal (has journal files)"
	fi

	if [ -n "$_bad" ]; then
		printf '%s\n' "$_bad" | sed '/^$/d; s/^/  /' >&2
		die "refusing to publish: $_d still carries state that is not meant to leave this machine"
	fi
	dist_warn_unknown_home "$_d"
	log "Clean: no Wi-Fi profile, host key, machine id or credential store in $_d"
}

# The lists above are a deny-list: a credential directory nobody added to them
# ships. Name every top-level entry of a home that the image does not put there
# itself (desktop uis/*/files/home, the XDG folders, ~/.opencode, ~/Dev), so a
# new one is seen at release time.
DIST_HOME_ALLOW='.bashrc .bash_logout .profile .config .local .cache .opencode Dev Pictures Documents Downloads Music Videos'
dist_warn_unknown_home() {
	_d="${1%/}"
	_unknown=""
	for _h in "$_d"/home/*; do
		[ -d "$_h" ] || continue
		for _e in "$_h"/.[!.]* "$_h"/*; do
			[ -e "$_e" ] || continue
			case " $DIST_HOME_ALLOW " in
			*" ${_e##*/} "*) ;;
			*) _unknown="$_unknown ${_e#"$_d"}" ;;
			esac
		done
	done
	if [ -n "$_unknown" ]; then
		warn "unexpected entries in the shipped home (review them for credentials):$_unknown"
	fi
	return 0
}

# Search the artifact itself (an image file, a staging tree) for the *contents*
# of the maintainer's profiles: their SSIDs and their PSKs, one pattern per line.
# The patterns come from the build rootfs, which is where those profiles live -
# the artifact is not supposed to contain them at all, in a file or in the free
# space of a filesystem.
dist_assert_no_profile_bytes() {
	_d="${1%/}"
	[ -e "$_d" ] || die "dist_assert_no_profile_bytes: $_d does not exist"
	# The profiles live in a 0700 root-only directory, so as an ordinary user the
	# glob below matches nothing and the check would pass without looking at
	# anything. Refuse the ambiguous case instead of trusting it.
	if [ -d "$ROOTFS/etc/NetworkManager/system-connections" ] &&
		! ls -A "$ROOTFS/etc/NetworkManager/system-connections" >/dev/null 2>&1; then
		die "dist_assert_no_profile_bytes: cannot read $ROOTFS/etc/NetworkManager/system-connections (run as root), so the check would be empty"
	fi
	_pat="$(umask 077 && mktemp "${TMPDIR:-/tmp}/hayato-dist-patterns.XXXXXX")"
	for _p in "$ROOTFS"/etc/NetworkManager/system-connections/*.nmconnection; do
		[ -f "$_p" ] || continue
		basename "$_p" .nmconnection >>"$_pat"
		sed -n 's/^ssid=//p' "$_p" >>"$_pat"
		sed -n 's/^psk=//p' "$_p" >>"$_pat"
		sed -n 's/^password=//p' "$_p" >>"$_pat"
	done
	sed -i '/^$/d' "$_pat"

	if [ ! -s "$_pat" ]; then
		log "No Wi-Fi profile in $ROOTFS: nothing to look for in $_d"
		rm -f "$_pat"
		return 0
	fi
	# -l: report the file that matched and stop, not the matching bytes (the
	# artifact is 4 GiB of mostly zeros).
	_hits="$(grep -raF -l -f "$_pat" "$_d" 2>/dev/null | head -3 || true)"
	rm -f "$_pat"
	if [ -n "$_hits" ]; then
		printf '%s\n' "$_hits" | sed 's/^/  /' >&2
		die "$_d still contains Wi-Fi credentials: deleting a profile after copying it leaves its bytes in the image"
	fi
	log "Byte-checked: no SSID and no PSK anywhere in $_d"
}
