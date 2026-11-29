#!/bin/bash
# Unit tests for scripts/lib-dist.sh: what a published artifact must not carry.
# The sanitizer runs against a throwaway tree; `install -o root` is shimmed so
# the suite works unprivileged, which is how CI runs it.
set -u
cd "$(dirname "$0")/.." || exit 1
. tests/harness.sh

ROOT="$(pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

WORK_DIR="$TMP/work"
ROOTFS="$TMP/rootfs"
mkdir -p "$WORK_DIR" "$ROOTFS/etc/NetworkManager/system-connections"

die() {
	printf '[fail] %s\n' "$*" >&2
	exit 1
}
log() { :; }
warn() { printf '[warn] %s\n' "$*" >&2; }
# The rejection cases run lib-dist.sh in a child bash; exported functions keep
# its helpers (and the test's silent log) available there.
export -f log warn die

# shellcheck disable=SC1091
. "$ROOT/scripts/lib-dist.sh"

# dist_sanitize installs root-owned directories; a test user cannot. Strip the
# ownership flags and keep the mode, which is what the assertions read.
install() {
	local -a args=()
	while [ "$#" -gt 0 ]; do
		case "$1" in
		-o | -g) shift 2 ;;
		*) args+=("$1"); shift ;;
		esac
	done
	command install "${args[@]}"
}

# --- the exclude list ------------------------------------------------------
EXCLUDES="$TMP/excludes.txt"
dist_write_excludes "$EXCLUDES"
assert_true "the exclude file is written" test -s "$EXCLUDES"
assert_false "the exclude file has no blank lines" grep -qx '' "$EXCLUDES"
for pattern in \
	'/boot/efi' \
	'/etc/NetworkManager/system-connections/' \
	'/var/lib/NetworkManager/' \
	'/etc/ssh/ssh_host_*' \
	'/etc/machine-id' \
	'/home/*/.local/share/opencode/' \
	'/home/*/.config/opencode/service.json' \
	'/home/*/.config/opencode/auth.json' \
	'/home/*/.config/hayato/connect/' \
	'/home/*/.local/share/hayato/connect/' \
	'/home/*/.config/hayato/cassette/spotify.json' \
	'/home/*/.mozilla/' \
	'/home/*/.local/share/keyrings/' \
	'/root/.cache/' \
	'/root/.local/' \
	'/var/log/journal/*'; do
	assert_true "excludes $pattern" grep -qxF "$pattern" "$EXCLUDES"
done

# The exclude file is what rsync reads: copy a used tree through it and check
# what arrives (A-017, G-019). The seed Chromium profile stays, session state
# does not.
if command -v rsync >/dev/null 2>&1; then
	USED="$TMP/used"
	COPY="$TMP/copy"
	mkdir -p "$USED/home/b/.config/chromium/Default/Network" \
		"$USED/home/b/.config/hayato/connect" "$USED/home/b/.config/hayato/cassette" \
		"$USED/home/b/.local/share/hayato/connect" "$USED/var/log/journal/abc" \
		"$USED/root/.cache" "$COPY"
	for f in 'First Run' 'Local State' 'Default/Preferences' 'Default/Login Data' \
		'Default/Network/Cookies' 'Sessions'; do
		printf x >"$USED/home/b/.config/chromium/$f"
	done
	printf x >"$USED/home/b/.config/hayato/wordmark.txt"
	printf x >"$USED/home/b/.config/hayato/connect/devices.json"
	printf x >"$USED/home/b/.config/hayato/cassette/spotify.json"
	printf x >"$USED/home/b/.config/hayato/cassette/config.toml"
	printf x >"$USED/home/b/.local/share/hayato/connect/identity.key"
	printf x >"$USED/var/log/journal/abc/system.journal"
	printf x >"$USED/root/.cache/x"
	rsync -a --exclude-from="$EXCLUDES" "$USED"/ "$COPY"/
	assert_true "rsync keeps the shipped Chromium seed" \
		test -f "$COPY/home/b/.config/chromium/Default/Preferences"
	assert_true "rsync keeps Chromium First Run" test -f "$COPY/home/b/.config/chromium/First Run"
	assert_false "rsync drops Chromium saved passwords" test -e "$COPY/home/b/.config/chromium/Default/Login Data"
	assert_false "rsync drops Chromium cookies" test -e "$COPY/home/b/.config/chromium/Default/Network"
	assert_false "rsync drops Chromium sessions" test -e "$COPY/home/b/.config/chromium/Sessions"
	assert_true "rsync keeps shipped Hayato config" test -f "$COPY/home/b/.config/hayato/wordmark.txt"
	assert_false "rsync drops the Connect trust store" test -e "$COPY/home/b/.config/hayato/connect"
	assert_false "rsync drops the Connect identity key" test -e "$COPY/home/b/.local/share/hayato/connect"
	assert_false "rsync drops the Spotify token" test -e "$COPY/home/b/.config/hayato/cassette/spotify.json"
	assert_true "rsync keeps the Cassette config" test -f "$COPY/home/b/.config/hayato/cassette/config.toml"
	assert_false "rsync drops journal files" test -e "$COPY/var/log/journal/abc"
	assert_true "rsync keeps the journal directory" test -d "$COPY/var/log/journal"
	assert_false "rsync drops root's cache" test -e "$COPY/root/.cache"
	# The copy is what dist_assert_clean sees in make-image.sh.
	mkdir -p "$COPY/etc"
	: >"$COPY/etc/machine-id"
	expect_status 0 "a used tree copied through the excludes passes dist_assert_clean" \
		bash -c "ROOTFS='$ROOTFS' WORK_DIR='$WORK_DIR' . '$ROOT/scripts/lib-dist.sh'; dist_assert_clean '$COPY'"
fi

# --- dist_clear_outputs empties a reused release directory (A-019) ------
OUT="$TMP/release-out"
mkdir -p "$OUT"
for f in hayato-core_0.6.0-1hayato1_arm64.deb linux-image-hayato-other_1_arm64.deb SHA256SUMS \
	google-asurada.img google-asurada.img.xz notes.txt google-kukui.img.xz; do
	printf x >"$OUT/$f"
done
dist_clear_outputs "$OUT" google-asurada
assert_eq "" "$(ls "$OUT"/*.deb 2>/dev/null)" "stale .deb packages are removed"
assert_false "the old SHA256SUMS is removed" test -e "$OUT/SHA256SUMS"
assert_false "the old image is removed" test -e "$OUT/google-asurada.img.xz"
assert_true "unrelated files stay" test -f "$OUT/notes.txt"
assert_true "another device's image stays" test -f "$OUT/google-kukui.img.xz"
expect_status 0 "a missing output directory is not an error" \
	bash -c "ROOTFS='$ROOTFS' WORK_DIR='$WORK_DIR' . '$ROOT/scripts/lib-dist.sh'; dist_clear_outputs '$TMP/nope' x"

# --- dist_sanitize removes the maintainer's state -------------------------
SAN="$TMP/sanitize"
mkdir -p \
	"$SAN/etc/NetworkManager/system-connections" \
	"$SAN/var/lib/NetworkManager" \
	"$SAN/etc/ssh" \
	"$SAN/etc/hayato" \
	"$SAN/var/lib/hayato/greeter" \
	"$SAN/var/lib/dbus" \
	"$SAN/root/.ssh" \
	"$SAN/home/b/.cache/debian-aarch64" \
	"$SAN/home/b/.local/share/opencode" \
	"$SAN/home/b/.local/state/opencode" \
	"$SAN/home/b/.cache/opencode" \
	"$SAN/home/b/.config/opencode" \
	"$SAN/var/log/journal" \
	"$SAN/tmp/repo" \
	"$SAN/home/b/.config/hayato/connect" \
	"$SAN/home/b/.config/hayato/cassette" \
	"$SAN/home/b/.local/share/hayato/connect" \
	"$SAN/home/b/.config/chromium/Default/Network" \
	"$SAN/home/b/.mozilla" \
	"$SAN/root/.cache" \
	"$SAN/root/.local"
printf 'trust\n' >"$SAN/home/b/.config/hayato/connect/devices.json"
printf 'token\n' >"$SAN/home/b/.config/hayato/cassette/spotify.json"
printf 'cfg\n' >"$SAN/home/b/.config/hayato/cassette/config.toml"
printf 'key\n' >"$SAN/home/b/.local/share/hayato/connect/identity.key"
printf '{}\n' >"$SAN/home/b/.config/chromium/Default/Preferences"
printf '{}\n' >"$SAN/home/b/.config/chromium/Local State"
printf 'c\n' >"$SAN/home/b/.config/chromium/Default/Network/Cookies"
printf 'p\n' >"$SAN/home/b/.config/chromium/Default/Login Data"
printf 'p\n' >"$SAN/home/b/.mozilla/profiles.ini"
printf 'j\n' >"$SAN/var/log/journal/system.journal"
printf 'c\n' >"$SAN/root/.cache/x"
printf '[wifi]\npsk=secret\n' >"$SAN/etc/NetworkManager/system-connections/home.nmconnection"
printf 'state\n' >"$SAN/var/lib/NetworkManager/NetworkManager.state"
printf 'key\n' >"$SAN/etc/ssh/ssh_host_ed25519_key"
printf 'machine\n' >"$SAN/etc/machine-id"
printf 'machine\n' >"$SAN/var/lib/dbus/machine-id"
printf 'installed\n' >"$SAN/etc/hayato/installation"
printf 'state\n' >"$SAN/var/lib/hayato/greeter/state.toml"
printf 'key\n' >"$SAN/root/.ssh/id_ed25519"
printf 'cache\n' >"$SAN/home/b/.cache/debian-aarch64/profile"
printf 'db\n' >"$SAN/home/b/.local/share/opencode/opencode.db"
printf 'db\n' >"$SAN/home/b/.local/state/opencode/state.db"
printf 'db\n' >"$SAN/home/b/.cache/opencode/cache.db"
printf '{}\n' >"$SAN/home/b/.config/opencode/opencode.json"
printf '# rules\n' >"$SAN/home/b/.config/opencode/AGENTS.md"
printf '{"password":"x"}\n' >"$SAN/home/b/.config/opencode/service.json"
printf '{"token":"x"}\n' >"$SAN/home/b/.config/opencode/auth.json"
printf 'log\n' >"$SAN/var/log/bootstrap.log"
printf 'repo\n' >"$SAN/tmp/repo/file"

dist_sanitize "$SAN"

assert_false "Wi-Fi profiles are gone" test -e "$SAN/etc/NetworkManager/system-connections/home.nmconnection"
assert_true "the profile directory is recreated" test -d "$SAN/etc/NetworkManager/system-connections"
assert_eq "700" "$(stat -c %a "$SAN/etc/NetworkManager/system-connections")" \
	"the profile directory is 0700"
assert_false "NetworkManager state is gone" test -e "$SAN/var/lib/NetworkManager/NetworkManager.state"
assert_true "the NetworkManager state directory is recreated" test -d "$SAN/var/lib/NetworkManager"
assert_false "SSH host keys are gone" test -e "$SAN/etc/ssh/ssh_host_ed25519_key"
assert_true "machine-id exists and is empty" test -f "$SAN/etc/machine-id"
assert_eq "" "$(cat "$SAN/etc/machine-id")" "machine-id is emptied, not deleted"
assert_false "the dbus machine-id is gone" test -e "$SAN/var/lib/dbus/machine-id"
assert_false "the installation marker is gone" test -e "$SAN/etc/hayato/installation"
assert_false "the greeter state is gone" test -e "$SAN/var/lib/hayato/greeter/state.toml"
assert_false "root's SSH directory is gone" test -e "$SAN/root/.ssh"
assert_false "the build cache is gone" test -e "$SAN/home/b/.cache/debian-aarch64"
assert_false "the OpenCode database is gone" test -e "$SAN/home/b/.local/share/opencode"
assert_false "the OpenCode state is gone" test -e "$SAN/home/b/.local/state/opencode"
assert_false "the OpenCode cache is gone" test -e "$SAN/home/b/.cache/opencode"
assert_true "the OpenCode registration stays" test -f "$SAN/home/b/.config/opencode/opencode.json"
assert_true "the agent instructions stay" test -f "$SAN/home/b/.config/opencode/AGENTS.md"
assert_false "the OpenCode service password is gone" test -e "$SAN/home/b/.config/opencode/service.json"
assert_false "the OpenCode auth file is gone" test -e "$SAN/home/b/.config/opencode/auth.json"
assert_false "the bootstrap log is gone" test -e "$SAN/var/log/bootstrap.log"
assert_false "the copied repository is gone" test -e "$SAN/tmp/repo"
assert_false "the Connect trust store is gone" test -e "$SAN/home/b/.config/hayato/connect"
assert_false "the Connect identity is gone" test -e "$SAN/home/b/.local/share/hayato/connect"
assert_false "the Spotify token is gone" test -e "$SAN/home/b/.config/hayato/cassette/spotify.json"
assert_true "the Cassette config stays" test -f "$SAN/home/b/.config/hayato/cassette/config.toml"
assert_true "the Chromium seed preferences stay" test -f "$SAN/home/b/.config/chromium/Default/Preferences"
assert_true "the Chromium seed Local State stays" test -f "$SAN/home/b/.config/chromium/Local State"
assert_false "Chromium cookies are gone" test -e "$SAN/home/b/.config/chromium/Default/Network"
assert_false "Chromium saved passwords are gone" test -e "$SAN/home/b/.config/chromium/Default/Login Data"
assert_false "the Firefox profile is gone" test -e "$SAN/home/b/.mozilla"
assert_false "journal files are gone" test -e "$SAN/var/log/journal/system.journal"
assert_false "root's cache is gone" test -e "$SAN/root/.cache"
expect_status 0 "a sanitized tree passes dist_assert_clean" \
	bash -c "ROOTFS='$ROOTFS' WORK_DIR='$WORK_DIR' . '$ROOT/scripts/lib-dist.sh'; dist_assert_clean '$SAN'"

# --- dist_assert_clean accepts a clean tree and rejects each leak ---------
CLEAN="$TMP/clean"
mkdir -p "$CLEAN/etc/ssh" "$CLEAN/etc/hayato" "$CLEAN/root" "$CLEAN/home/b"
: >"$CLEAN/etc/machine-id"

expect_status 0 "a clean tree passes dist_assert_clean" \
	bash -c "ROOTFS='$ROOTFS' WORK_DIR='$WORK_DIR' . '$ROOT/scripts/lib-dist.sh'; dist_assert_clean '$CLEAN'"

reject_n=0
check_rejected() {
	local what="$1" setup="$2"
	local tree
	reject_n=$((reject_n + 1))
	tree="$TMP/reject-$reject_n"
	cp -a "$CLEAN" "$tree"
	setup="${setup//__TREE__/$tree}"
	eval "$setup"
	expect_status 1 "$what" \
		bash -c "ROOTFS='$ROOTFS' WORK_DIR='$WORK_DIR' . '$ROOT/scripts/lib-dist.sh'; dist_assert_clean '$tree'"
}

check_rejected "a Wi-Fi profile is rejected" "mkdir -p '__TREE__/etc/NetworkManager/system-connections'; printf x >'__TREE__/etc/NetworkManager/system-connections/a.nmconnection'"
check_rejected "a DHCP lease is rejected" "printf x >'__TREE__/var.lease'"
check_rejected "an SSH host key is rejected" "printf x >'__TREE__/etc/ssh/ssh_host_rsa_key'"
check_rejected "a non-empty machine-id is rejected" "printf x >'__TREE__/etc/machine-id'"
check_rejected "a dbus machine-id is rejected" "mkdir -p '__TREE__/var/lib/dbus'; printf x >'__TREE__/var/lib/dbus/machine-id'"
check_rejected "an installation marker is rejected" "printf x >'__TREE__/etc/hayato/installation'"
check_rejected "a non-empty root SSH directory is rejected" "mkdir -p '__TREE__/root/.ssh'; printf x >'__TREE__/root/.ssh/id'"
check_rejected "a non-empty OpenCode database is rejected" "mkdir -p '__TREE__/home/b/.local/share/opencode'; printf x >'__TREE__/home/b/.local/share/opencode/db'"
check_rejected "an OpenCode auth file is rejected" "mkdir -p '__TREE__/home/b/.config/opencode'; printf x >'__TREE__/home/b/.config/opencode/auth.json'"
check_rejected "an OpenCode service password is rejected" "mkdir -p '__TREE__/home/b/.config/opencode'; printf x >'__TREE__/home/b/.config/opencode/service.json'"
check_rejected "a Claude credential directory is rejected" "mkdir -p '__TREE__/home/b/.claude'; printf x >'__TREE__/home/b/.claude/creds'"
check_rejected "a Codex directory is rejected" "mkdir -p '__TREE__/home/b/.codex'; printf x >'__TREE__/home/b/.codex/auth.json'"
check_rejected "a gh token is rejected" "mkdir -p '__TREE__/home/b/.config/gh'; printf x >'__TREE__/home/b/.config/gh/hosts.yml'"
check_rejected "a .netrc is rejected" "printf x >'__TREE__/home/b/.netrc'"
check_rejected "git credentials are rejected" "printf x >'__TREE__/home/b/.git-credentials'"
check_rejected "a shell history is rejected" "printf x >'__TREE__/home/b/.bash_history'"
check_rejected "a user SSH key is rejected" "mkdir -p '__TREE__/home/b/.ssh'; printf x >'__TREE__/home/b/.ssh/id_ed25519'"
check_rejected "a Connect trust store is rejected" "mkdir -p '__TREE__/home/b/.config/hayato/connect'; printf x >'__TREE__/home/b/.config/hayato/connect/devices.json'"
check_rejected "a Connect identity key is rejected" "mkdir -p '__TREE__/home/b/.local/share/hayato/connect'; printf x >'__TREE__/home/b/.local/share/hayato/connect/identity.key'"
check_rejected "a Spotify token is rejected" "mkdir -p '__TREE__/home/b/.config/hayato/cassette'; printf x >'__TREE__/home/b/.config/hayato/cassette/spotify.json'"
check_rejected "Chromium cookies are rejected" "mkdir -p '__TREE__/home/b/.config/chromium/Default/Network'; printf x >'__TREE__/home/b/.config/chromium/Default/Network/Cookies'"
check_rejected "a keyring is rejected" "mkdir -p '__TREE__/home/b/.local/share/keyrings'; printf x >'__TREE__/home/b/.local/share/keyrings/login.keyring'"
check_rejected "journal files are rejected" "mkdir -p '__TREE__/var/log/journal/m'; printf x >'__TREE__/var/log/journal/m/system.journal'"
check_rejected "root's cache is rejected" "mkdir -p '__TREE__/root/.cache'; printf x >'__TREE__/root/.cache/x'"

# The shipped Chromium seed profile is product, not state.
mkdir -p "$CLEAN/home/b/.config/chromium/Default"
printf '{}\n' >"$CLEAN/home/b/.config/chromium/Default/Preferences"
printf x >"$CLEAN/home/b/.config/chromium/First Run"
expect_status 0 "the shipped Chromium seed passes dist_assert_clean" \
	bash -c "ROOTFS='$ROOTFS' WORK_DIR='$WORK_DIR' . '$ROOT/scripts/lib-dist.sh'; dist_assert_clean '$CLEAN'"

# Unknown home entries are named, not fatal (the deny-list cannot know them).
mkdir -p "$CLEAN/home/b/.someapp"
out="$(ROOTFS="$ROOTFS" WORK_DIR="$WORK_DIR" bash -c ". '$ROOT/scripts/lib-dist.sh'; dist_assert_clean '$CLEAN'" 2>&1)"
assert_contains "$out" "/home/b/.someapp" "an unexpected home entry is named for review"
rmdir "$CLEAN/home/b/.someapp"

# An empty directory is the state sanitize leaves behind, so it must pass.
mkdir -p "$CLEAN/root/.ssh" "$CLEAN/home/b/.cache/debian-aarch64" \
	"$CLEAN/home/b/.local/share/opencode"
expect_status 0 "empty leftover directories still pass dist_assert_clean" \
	bash -c "ROOTFS='$ROOTFS' WORK_DIR='$WORK_DIR' . '$ROOT/scripts/lib-dist.sh'; dist_assert_clean '$CLEAN'"

# --- backup-system.sh writes its secret-carrying archives 0600 (A-024) ----
# The script needs root and real disks, so this is a static witness: the umask
# is set before the first archive, and the README it writes warns about secrets.
B="$ROOT/scripts/backup-system.sh"
umask_line="$(grep -n '^umask 077$' "$B" | head -n1 | cut -d: -f1)"
archive_line="$(grep -n '^archive "' "$B" | head -n1 | cut -d: -f1)"
assert_true "backup-system.sh sets umask 077" test -n "$umask_line"
assert_true "the umask precedes the first archive" test "${umask_line:-99999}" -lt "${archive_line:-0}"
assert_true "the backup README warns that it holds secrets" grep -q 'This backup holds secrets' "$B"

# --- dist_assert_no_profile_bytes searches the artifact's bytes -----------
PROFILE_ROOTFS="$TMP/profile-rootfs"
mkdir -p "$PROFILE_ROOTFS/etc/NetworkManager/system-connections"
printf '[wifi]\npsk=supersecret123\n' \
	>"$PROFILE_ROOTFS/etc/NetworkManager/system-connections/HomeNet.nmconnection"

ARTIFACT_CLEAN="$TMP/artifact-clean"
mkdir -p "$ARTIFACT_CLEAN"
printf 'ordinary image bytes\n' >"$ARTIFACT_CLEAN/blob"

expect_status 0 "an artifact without the profile passes the byte check" \
	env ROOTFS="$PROFILE_ROOTFS" WORK_DIR="$WORK_DIR" \
	bash -c ". '$ROOT/scripts/lib-dist.sh'; dist_assert_no_profile_bytes '$ARTIFACT_CLEAN'"

ARTIFACT_LEAK="$TMP/artifact-leak"
mkdir -p "$ARTIFACT_LEAK"
printf 'free space still holds supersecret123\n' >"$ARTIFACT_LEAK/blob"

out="$(ROOTFS="$PROFILE_ROOTFS" WORK_DIR="$WORK_DIR" bash -c \
	". '$ROOT/scripts/lib-dist.sh'; dist_assert_no_profile_bytes '$ARTIFACT_LEAK'" 2>&1)"
status=$?
assert_eq "1" "$status" "an artifact carrying the PSK is rejected"
assert_contains "$out" "Wi-Fi credentials" "the refusal explains the leaked bytes"

EMPTY_ROOTFS="$TMP/empty-rootfs"
mkdir -p "$EMPTY_ROOTFS/etc/NetworkManager/system-connections"
expect_status 0 "no profiles means nothing to look for" \
	env ROOTFS="$EMPTY_ROOTFS" WORK_DIR="$WORK_DIR" \
	bash -c ". '$ROOT/scripts/lib-dist.sh'; dist_assert_no_profile_bytes '$ARTIFACT_LEAK'"

finish
