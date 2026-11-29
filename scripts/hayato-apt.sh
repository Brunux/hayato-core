#!/bin/bash
# Manage the Hayato APT repository configuration (Cloudsmith + GitHub Releases)
# and generate signed APT repository metadata from staged .deb packages.
#
# Usage:
#   hayato-apt status
#   hayato-apt enable [--repo OWNER/REPO] [--url URI] [--suite SUITE] [--no-update] [--no-fetch-key]
#   hayato-apt disable
#   hayato-apt build-repo [--require-signature] <DIR>
#   hayato-apt upgrade-from-github [--repo OWNER/REPO] [--tag TAG] [--dir DIR] [--dry-run]
#
# upgrade-from-github fails closed: InRelease must carry a valid signature from
# the shipped keyring, Packages must match the signed Release hash, and every
# .deb must match its signed Packages SHA256 before anything is installed.
set -euo pipefail

SOURCES_FILE="${HAYATO_APT_SOURCES_FILE:-/etc/apt/sources.list.d/hayato.sources}"
KEYRING_FILE="${HAYATO_APT_KEYRING_FILE:-/usr/share/keyrings/hayato-archive-keyring.gpg}"
ASC_FILE="${HAYATO_APT_ASC_FILE:-/usr/share/keyrings/hayato-archive-keyring.asc}"
DEFAULT_CLOUDSMITH_REPO="${CLOUDSMITH_REPO:-hayato/hayato}"
DEFAULT_GITHUB_REPO="${HAYATO_GITHUB_REPO:-Brunux/Hayato}"
DEFAULT_SUITE="${DEBIAN_SUITE:-forky}"

log()  { printf '\033[1;34m[hayato-apt]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

need_root_reexec() {
	if [ "$(id -u)" -ne 0 ]; then
		exec sudo -n \
			HAYATO_APT_SOURCES_FILE="$SOURCES_FILE" \
			HAYATO_APT_KEYRING_FILE="$KEYRING_FILE" \
			HAYATO_APT_ASC_FILE="$ASC_FILE" \
			CLOUDSMITH_REPO="$DEFAULT_CLOUDSMITH_REPO" \
			HAYATO_GITHUB_REPO="$DEFAULT_GITHUB_REPO" \
			DEBIAN_SUITE="$DEFAULT_SUITE" \
			"$(readlink -f "$0")" "$@"
	fi
}

usage() {
	sed -n '2,14p' "$0" | cut -c3-
}

# Paths removed on exit. A global (not a function local) because the EXIT trap
# runs after the function that created them has returned, under `set -u`.
CLEANUP_PATHS=()
cleanup() {
	local p
	for p in "${CLEANUP_PATHS[@]+"${CLEANUP_PATHS[@]}"}"; do
		[ -n "$p" ] && rm -rf "$p"
	done
}
trap cleanup EXIT

# verify_clearsigned <signed-file> <keyring> <out-file>
# Succeeds only when <signed-file> carries a valid signature from a key in
# <keyring>, and writes the signed content (what the signature covers, never the
# text around it) to <out-file>. gpgv is the tool apt itself uses; gpg is the
# fallback on hosts without it, and then a VALIDSIG status line is required.
verify_clearsigned() {
	local signed="$1" keyring="$2" out="$3"
	[ -s "$keyring" ] || return 1
	keyring="$(readlink -f "$keyring")"
	rm -f "$out"
	if command -v gpgv >/dev/null 2>&1; then
		gpgv --keyring "$keyring" --output "$out" "$signed" >/dev/null 2>&1 || return 1
	elif command -v gpg >/dev/null 2>&1; then
		local home status
		home="$(mktemp -d "${TMPDIR:-/tmp}/hayato-apt-verify.XXXXXX")"
		chmod 700 "$home"
		status="$(GNUPGHOME="$home" gpg --batch --yes --no-default-keyring \
			--keyring "$keyring" --trust-model always --status-fd 1 \
			--output "$out" --decrypt "$signed" 2>/dev/null)" || {
			GNUPGHOME="$home" gpgconf --kill all >/dev/null 2>&1 || true
			rm -rf "$home"
			return 1
		}
		GNUPGHOME="$home" gpgconf --kill all >/dev/null 2>&1 || true
		rm -rf "$home"
		printf '%s\n' "$status" | grep -q '^\[GNUPG:\] VALIDSIG ' || return 1
	else
		die "neither gpgv nor gpg is installed: cannot authenticate the release"
	fi
	[ -s "$out" ]
}

# release_sha256 <Release> <name>: the SHA256 the Release file records for <name>.
release_sha256() {
	awk -v f="$2" '/^SHA256:/ { s = 1; next } /^[^ ]/ { s = 0 } s && $3 == f { print $1; exit }' "$1"
}

# packages_sha256 <Packages> <deb-basename>: the SHA256 of the stanza whose
# Filename has that basename.
packages_sha256() {
	awk -v want="$2" 'BEGIN { RS = ""; FS = "\n" }
	{
		fn = ""; sha = ""
		for (i = 1; i <= NF; i++) {
			if ($i ~ /^Filename:/) { fn = $i; sub(/^Filename:[ \t]*/, "", fn); n = split(fn, a, "/"); fn = a[n] }
			else if ($i ~ /^SHA256:/) { sha = $i; sub(/^SHA256:[ \t]*/, "", sha) }
		}
		if (fn == want && sha != "") { print sha; exit }
	}' "$1"
}

cmd_status() {
	local enabled="no" uri="" suite="" keyring="missing"
	if [ -f "$SOURCES_FILE" ]; then
		enabled="$(sed -n 's/^Enabled:[[:space:]]*//p' "$SOURCES_FILE" 2>/dev/null | head -n1 || true)"
		[ -n "$enabled" ] || enabled="yes"
		uri="$(sed -n 's/^URIs:[[:space:]]*//p' "$SOURCES_FILE" 2>/dev/null | head -n1 || true)"
		suite="$(sed -n 's/^Suites:[[:space:]]*//p' "$SOURCES_FILE" 2>/dev/null | head -n1 || true)"
	fi
	if [ -s "$KEYRING_FILE" ]; then
		keyring="present"
	fi
	printf 'enabled=%s\nuri=%s\nsuite=%s\nkeyring=%s\nsources=%s\n' \
		"$enabled" "${uri:-none}" "${suite:-none}" "$keyring" "$SOURCES_FILE"
}

cmd_enable() {
	local repo="$DEFAULT_CLOUDSMITH_REPO"
	local url=""
	local suite="$DEFAULT_SUITE"
	local do_update="yes"
	local fetch_key="yes"
	local orig_args=("enable" "$@")

	while [ "$#" -gt 0 ]; do
		case "$1" in
			--repo) repo="${2:-}"; shift 2 ;;
			--url) url="${2:-}"; shift 2 ;;
			--suite) suite="${2:-}"; shift 2 ;;
			--no-update) do_update="no"; shift ;;
			--no-fetch-key) fetch_key="no"; shift ;;
			*) die "unknown option for enable: $1" ;;
		esac
	done

	need_root_reexec "${orig_args[@]}"

	[ -n "$url" ] || url="https://dl.cloudsmith.io/public/${repo}/deb/debian"
	local arch
	arch="$(dpkg --print-architecture 2>/dev/null || echo arm64)"

	install -d -m 0755 "$(dirname "$SOURCES_FILE")" "$(dirname "$KEYRING_FILE")"

	if [ "$fetch_key" = "yes" ] && command -v curl >/dev/null 2>&1 && command -v gpg >/dev/null 2>&1; then
		local tmp_gpg
		tmp_gpg="$(mktemp -d /tmp/hayato-apt-gpg.XXXXXX)"
		chmod 700 "$tmp_gpg"
		if [ -f "$ASC_FILE" ]; then
			GNUPGHOME="$tmp_gpg" gpg --batch --yes --import "$ASC_FILE" >/dev/null 2>&1 || true
		elif [ -f "$KEYRING_FILE" ]; then
			GNUPGHOME="$tmp_gpg" gpg --batch --yes --import "$KEYRING_FILE" >/dev/null 2>&1 || true
		fi
		if curl -fsSL --connect-timeout 5 "https://dl.cloudsmith.io/public/${repo}/cfg/gpg/gpg.key" -o "$tmp_gpg/cs.key" 2>/dev/null ||
		   curl -fsSL --connect-timeout 5 "${url}/gpg.key" -o "$tmp_gpg/cs.key" 2>/dev/null; then
			GNUPGHOME="$tmp_gpg" gpg --batch --yes --import "$tmp_gpg/cs.key" >/dev/null 2>&1 || true
			log "Merged Cloudsmith signing key for $repo"
		fi
		if GNUPGHOME="$tmp_gpg" gpg --batch --yes --export >"$tmp_gpg/merged.gpg" 2>/dev/null && [ -s "$tmp_gpg/merged.gpg" ]; then
			install -m 0644 "$tmp_gpg/merged.gpg" "$KEYRING_FILE"
		fi
		rm -rf "$tmp_gpg"
	fi

	cat >"$SOURCES_FILE" <<EOF
Types: deb
URIs: $url
Suites: $suite
Components: main
Architectures: $arch
Signed-By: $KEYRING_FILE
Enabled: yes
EOF
	chmod 0644 "$SOURCES_FILE"
	log "Enabled Hayato APT source ($url $suite)"

	if [ "$do_update" = "yes" ]; then
		apt-get update
	fi
}

cmd_disable() {
	need_root_reexec "disable" "$@"
	if [ -f "$SOURCES_FILE" ]; then
		if grep -q '^Enabled:' "$SOURCES_FILE"; then
			sed -i 's/^Enabled:.*/Enabled: no/' "$SOURCES_FILE"
		else
			printf 'Enabled: no\n' >>"$SOURCES_FILE"
		fi
		log "Disabled Hayato APT source ($SOURCES_FILE)"
	fi
}

cmd_build_repo() {
	local dir=""
	local require_sig="${HAYATO_APT_REQUIRE_SIGNATURE:-no}"
	while [ "$#" -gt 0 ]; do
		case "$1" in
			--require-signature) require_sig="yes"; shift ;;
			-*) die "unknown option for build-repo: $1" ;;
			*) dir="$1"; shift ;;
		esac
	done
	[ "$require_sig" = "1" ] && require_sig="yes"
	[ -n "$dir" ] && [ -d "$dir" ] || die "usage: hayato-apt build-repo [--require-signature] <DIR>"
	local _here
	_here="$(cd "$(dirname "$0")" && pwd)"
	local _core_dir
	_core_dir="$(cd "$_here/.." && pwd)"

	for _k in hayato-archive-keyring.gpg hayato-archive-keyring.asc; do
		if [ -f "$_core_dir/apt/$_k" ] && [ ! -f "$dir/$_k" ]; then
			cp "$_core_dir/apt/$_k" "$dir/$_k"
		elif [ -f "/usr/share/keyrings/$_k" ] && [ ! -f "$dir/$_k" ]; then
			cp "/usr/share/keyrings/$_k" "$dir/$_k"
		fi
	done

	(
		cd "$dir"
		rm -f Packages Packages.gz Release InRelease Release.gpg
		if command -v apt-ftparchive >/dev/null 2>&1; then
			apt-ftparchive packages . >Packages
		elif command -v dpkg-scanpackages >/dev/null 2>&1; then
			dpkg-scanpackages -m . /dev/null >Packages
		else
			: >Packages
			for deb in *.deb; do
				[ -f "$deb" ] || continue
				dpkg-deb -f "$deb" | sed '/^$/d' >>Packages
				printf 'Filename: ./%s\n' "$deb" >>Packages
				printf 'Size: %s\n' "$(stat -c %s "$deb")" >>Packages
				printf 'SHA256: %s\n\n' "$(sha256sum "$deb" | awk '{print $1}')" >>Packages
			done
		fi
		gzip -9cn Packages >Packages.gz

		if command -v apt-ftparchive >/dev/null 2>&1; then
			apt-ftparchive \
				-o APT::FTPArchive::Release::Origin="Hayato" \
				-o APT::FTPArchive::Release::Label="Hayato" \
				-o APT::FTPArchive::Release::Suite="$DEFAULT_SUITE" \
				-o APT::FTPArchive::Release::Codename="$DEFAULT_SUITE" \
				-o APT::FTPArchive::Release::Architectures="arm64 amd64" \
				-o APT::FTPArchive::Release::Components="main" \
				-o APT::FTPArchive::Release::Description="Hayato Debian repository" \
				release . >Release
		else
			local p_size p_gz_size p_sha p_gz_sha p_md5 p_gz_md5
			p_size="$(stat -c %s Packages)"
			p_gz_size="$(stat -c %s Packages.gz)"
			p_sha="$(sha256sum Packages | awk '{print $1}')"
			p_gz_sha="$(sha256sum Packages.gz | awk '{print $1}')"
			p_md5="$(md5sum Packages | awk '{print $1}')"
			p_gz_md5="$(md5sum Packages.gz | awk '{print $1}')"
			cat >Release <<EOF
Origin: Hayato
Label: Hayato
Suite: $DEFAULT_SUITE
Codename: $DEFAULT_SUITE
Date: $(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S UTC')
Architectures: arm64 amd64
Components: main
Description: Hayato Debian repository
MD5Sum:
 $p_md5 $p_size Packages
 $p_gz_md5 $p_gz_size Packages.gz
SHA256:
 $p_sha $p_size Packages
 $p_gz_sha $p_gz_size Packages.gz
EOF
		fi

		local sign_homedir="" cleanup_gpg="no"
		if [ -n "${HAYATO_APT_GPG_PRIVATE_KEY:-}" ]; then
			sign_homedir="$(mktemp -d /tmp/hayato-sign.XXXXXX)"
			chmod 700 "$sign_homedir"
			cleanup_gpg="yes"
			trap '[ "$cleanup_gpg" = "yes" ] && rm -rf "$sign_homedir"' EXIT
			# stderr stays visible: a bad or passphrase-protected key must say so
			# instead of silently producing an unsigned repository (A-013).
			printf '%s\n' "$HAYATO_APT_GPG_PRIVATE_KEY" |
				GNUPGHOME="$sign_homedir" gpg --batch --yes --import >/dev/null ||
				die "could not import HAYATO_APT_GPG_PRIVATE_KEY"
		elif [ -n "${GNUPGHOME:-}" ] && gpg --batch --list-secret-keys >/dev/null 2>&1; then
			sign_homedir="$GNUPGHOME"
		fi

		if [ -n "$sign_homedir" ] && GNUPGHOME="$sign_homedir" gpg --batch --list-secret-keys | grep -q 'sec'; then
			GNUPGHOME="$sign_homedir" gpg --batch --yes --digest-algo SHA256 --clearsign -o InRelease Release 2>/dev/null ||
				GNUPGHOME="$sign_homedir" gpg --batch --yes --clearsign -o InRelease Release
			GNUPGHOME="$sign_homedir" gpg --batch --yes -abs -o Release.gpg Release
			log "Signed APT metadata (InRelease, Release.gpg)"
		fi
		if [ "$cleanup_gpg" = "yes" ]; then
			GNUPGHOME="$sign_homedir" gpgconf --kill all >/dev/null 2>&1 || true
			rm -rf "$sign_homedir"
		fi

		if [ ! -s InRelease ]; then
			[ "$require_sig" = "yes" ] &&
				die "no InRelease was produced: a published release must carry signed APT metadata (set HAYATO_APT_GPG_PRIVATE_KEY)"
			warn "APT metadata is UNSIGNED: hayato-apt upgrade-from-github and apt will refuse this repository"
		elif [ "$require_sig" = "yes" ]; then
			# Clients verify against the keyring the release ships; a release
			# signed by any other key is as unusable as an unsigned one.
			local _ring="$dir/hayato-archive-keyring.gpg"
			[ -s "$_ring" ] || _ring="$KEYRING_FILE"
			local _check
			_check="$(mktemp "${TMPDIR:-/tmp}/hayato-apt-release.XXXXXX")"
			if ! verify_clearsigned InRelease "$_ring" "$_check"; then
				rm -f "$_check"
				die "InRelease does not verify against $_ring: the signing key is not the shipped archive key"
			fi
			cmp -s "$_check" Release || { rm -f "$_check"; die "InRelease does not carry this Release file"; }
			rm -f "$_check"
			log "Verified InRelease against $_ring"
		fi
	)
	log "Built APT repository index in $dir"
}

cmd_upgrade_from_github() {
	local repo="$DEFAULT_GITHUB_REPO"
	local tag="latest"
	local dir=""
	local dry_run="no"
	local orig_args=("upgrade-from-github" "$@")

	while [ "$#" -gt 0 ]; do
		case "$1" in
			--repo) repo="${2:-}"; shift 2 ;;
			--tag) tag="${2:-}"; shift 2 ;;
			--dir) dir="${2:-}"; shift 2 ;;
			--dry-run) dry_run="yes"; shift ;;
			*) die "unknown option for upgrade-from-github: $1" ;;
		esac
	done

	if [ "$dry_run" != "yes" ]; then
		need_root_reexec "${orig_args[@]}"
	fi

	local dev="google-asurada"
	if [ -f /etc/hayato/device ]; then
		dev="$(tr -d ' \t\r\n' </etc/hayato/device)"
	fi
	local kfam=""
	if [ -f /etc/hayato/kernel ]; then
		kfam="$(tr -d ' \t\r\n' </etc/hayato/kernel)"
	fi
	if [ -z "$kfam" ] && [ -f /etc/hayato/deviceinfo ]; then
		kfam="$(sed -n 's/^deviceinfo_kernel_family=["'\'']*\([^"'\'' ]*\).*/\1/p' /etc/hayato/deviceinfo | head -n1)"
	fi
	if [ -z "$kfam" ] && command -v dpkg-query >/dev/null 2>&1; then
		kfam="$(dpkg-query -W -f='${Package}\n' 'linux-image-hayato-*' 2>/dev/null | sed -n 's/^linux-image-hayato-//p' | head -n1 || true)"
	fi
	if [ -z "$kfam" ]; then
		case "$dev" in
			google-asurada|google-kukui) kfam="mediatek-mt81" ;;
			*) kfam="debian-arm64" ;;
		esac
	fi

	local tmp_dir=""
	if [ -z "$dir" ]; then
		tmp_dir="$(mktemp -d /var/tmp/hayato-gh-upgrade.XXXXXX)"
		CLEANUP_PATHS+=("$tmp_dir")
		dir="$tmp_dir"
		log "Fetching release assets from GitHub ($repo, tag=$tag) for device $dev"
		if command -v gh >/dev/null 2>&1; then
			local gh_tag=()
			[ "$tag" != "latest" ] && gh_tag=("$tag")
			gh release download "${gh_tag[@]}" --repo "$repo" --dir "$dir" \
				--pattern "SHA256SUMS" --pattern "InRelease" --pattern "Release*" \
				--pattern "Packages" --pattern "*.deb"
		else
			die "gh CLI is required to download release assets (or pass --dir <LOCAL_DIR>)"
		fi
	fi

	[ -d "$dir" ] || die "directory not found: $dir"

	# Authenticity chain (A-012), failing closed at every link:
	#   shipped keyring --gpgv--> InRelease --SHA256--> Packages --SHA256--> .deb
	# SHA256SUMS is downloaded with the packages and is unsigned, so it only
	# detects corruption and never stands in for the signature.
	[ -s "$KEYRING_FILE" ] || die "archive keyring not found: $KEYRING_FILE (cannot authenticate the release)"
	[ -f "$dir/InRelease" ] || die "no InRelease in $dir: refusing unsigned release packages"
	[ -f "$dir/Packages" ] || die "no Packages index in $dir: refusing packages without signed hashes"
	local verify_dir
	verify_dir="$(mktemp -d "${TMPDIR:-/tmp}/hayato-apt-chain.XXXXXX")"
	CLEANUP_PATHS+=("$verify_dir")
	local release="$verify_dir/Release"
	verify_clearsigned "$dir/InRelease" "$KEYRING_FILE" "$release" ||
		die "GPG signature verification failed on $dir/InRelease (keyring $KEYRING_FILE)"
	local want got
	want="$(release_sha256 "$release" Packages)"
	[ -n "$want" ] || die "signed Release has no SHA256 for Packages"
	got="$(sha256sum "$dir/Packages" | awk '{print $1}')"
	[ "$want" = "$got" ] || die "Packages does not match the signed Release (expected $want, got $got)"
	log "Verified InRelease signature and Packages index"

	if [ -f "$dir/SHA256SUMS" ]; then
		(
			cd "$dir"
			sha256sum -c --ignore-missing --quiet SHA256SUMS
		) || die "SHA256SUMS verification failed in $dir"
	fi

	local -a debs=()
	for f in "$dir"/*.deb; do
		[ -f "$f" ] || continue
		local base
		base="$(basename "$f")"
		case "$base" in
			hayato-device-*)
				case "$base" in
					"hayato-device-${dev}_"*) debs+=("$f") ;;
				esac
				;;
			linux-image-hayato-*)
				case "$base" in
					"linux-image-hayato-${kfam}_"*) debs+=("$f") ;;
				esac
				;;
			*)
				debs+=("$f")
				;;
		esac
	done

	[ "${#debs[@]}" -gt 0 ] || die "no matching .deb packages found in $dir"
	local d
	for d in "${debs[@]}"; do
		want="$(packages_sha256 "$dir/Packages" "$(basename "$d")")"
		[ -n "$want" ] || die "$(basename "$d") is not listed in the signed Packages index"
		got="$(sha256sum "$d" | awk '{print $1}')"
		[ "$want" = "$got" ] || die "$(basename "$d") does not match the signed Packages index (expected $want, got $got)"
	done
	log "Verified ${#debs[@]} package(s) against the signed Packages index"
	log "Matched ${#debs[@]} package(s) for $dev (kernel=$kfam):"
	printf '  %s\n' "${debs[@]}"

	if [ "$dry_run" = "yes" ]; then
		log "Dry run complete (no packages installed)"
		return 0
	fi

	DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
		-o Dpkg::Options::=--force-confdef \
		-o Dpkg::Options::=--force-confold \
		"${debs[@]}"
	log "Upgrade from GitHub release packages complete"
}

sub="${1:-status}"
[ "$#" -gt 0 ] && shift

case "$sub" in
	-h|--help|help) usage ;;
	status) cmd_status "$@" ;;
	enable) cmd_enable "$@" ;;
	disable) cmd_disable "$@" ;;
	build-repo) cmd_build_repo "$@" ;;
	upgrade-from-github) cmd_upgrade_from_github "$@" ;;
	*) die "unknown subcommand '$sub' (try: hayato-apt --help)" ;;
esac
