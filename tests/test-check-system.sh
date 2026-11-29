#!/bin/bash
# Unit tests for scripts/check-system.sh's argument handling and its root ->
# session-user re-exec. `id` and `su` are shimmed on PATH: `id -u` says root
# and `su` records what it would run, so nothing is checked on the host and no
# privilege is needed.
set -u
cd "$(dirname "$0")/.." || exit 1
. tests/harness.sh

ROOT="$(pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin"
cat >"$TMP/bin/id" <<'SHIM'
#!/bin/bash
case "$*" in
-u) echo 0 ;;
"-nu 1000") echo tester ;;
-nu) echo root ;;
*) exec /usr/bin/id "$@" ;;
esac
SHIM
cat >"$TMP/bin/su" <<'SHIM'
#!/bin/bash
printf '%s\n' "$@" >"$SU_LOG"
exit 0
SHIM
chmod +x "$TMP/bin/id" "$TMP/bin/su"

# make_socket <path>: a listening-free Unix socket file, which is all `-S` asks.
make_socket() {
	python3 -I -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$1"
}

run_as_fake_root() {
	PATH="$TMP/bin:$PATH" SU_LOG="$TMP/su.log" _CHECK_SYSTEM_RUN_USER="$1" \
		bash "$ROOT/scripts/check-system.sh" "${@:2}" >"$TMP/out.log" 2>&1
}

# --- swayfx's wayland-1 (no wayland-0) is found, --summary survives --------
RUN="$TMP/run-a"
mkdir -p "$RUN/1000"
make_socket "$RUN/1000/wayland-1"
: >"$RUN/1000/wayland-1.lock"
make_socket "$RUN/1000/sway-ipc.1000.42.sock"
rm -f "$TMP/su.log"
run_as_fake_root "$RUN" /some/repo --summary
assert_true "root re-execs as the session user" test -f "$TMP/su.log"
SU="$(cat "$TMP/su.log" 2>/dev/null)"
assert_contains "$SU" "tester" "the re-exec targets the socket's owner"
assert_contains "$SU" "WAYLAND_DISPLAY=wayland-1" "WAYLAND_DISPLAY names the socket that exists"
assert_contains "$SU" "SWAYSOCK=$RUN/1000/sway-ipc.1000.42.sock" "SWAYSOCK is passed along"
assert_contains "$SU" "--summary" "--summary is passed through the re-exec"
assert_contains "$SU" "/some/repo" "the repository argument is kept (not shifted away)"

# --- a sway IPC socket alone is enough -------------------------------------
RUN="$TMP/run-b"
mkdir -p "$RUN/1000"
make_socket "$RUN/1000/sway-ipc.1000.7.sock"
rm -f "$TMP/su.log"
run_as_fake_root "$RUN"
SU="$(cat "$TMP/su.log" 2>/dev/null)"
assert_contains "$SU" "SWAYSOCK=" "a sway IPC socket marks the session owner"
assert_not_contains "$SU" "WAYLAND_DISPLAY" "no WAYLAND_DISPLAY is invented"
assert_not_contains "$SU" "--summary" "--summary is not added when not asked"

# --- --help still works after the repository path -------------------------
OUT="$(bash "$ROOT/scripts/check-system.sh" /some/repo --help 2>&1)"
assert_contains "$OUT" "Usage:" "--help prints the usage in any position"

finish
