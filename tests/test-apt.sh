#!/bin/bash
# Unit tests for scripts/hayato-apt.sh and scripts/build-core-deb.sh.
set -u
cd "$(dirname "$0")/.." || exit 1
. tests/harness.sh

ROOT="$(pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# --- hayato-apt status reads the DEB822 source and keyring ----------------
SRC_FILE="$TMP/hayato.sources"
KEY_FILE="$TMP/hayato-archive-keyring.gpg"
cp "$ROOT/apt/hayato.sources" "$SRC_FILE"
cp "$ROOT/apt/hayato-archive-keyring.gpg" "$KEY_FILE"

out="$(HAYATO_APT_SOURCES_FILE="$SRC_FILE" HAYATO_APT_KEYRING_FILE="$KEY_FILE" \
	bash "$ROOT/scripts/hayato-apt.sh" status)"
assert_contains "$out" "enabled=no" "default Cloudsmith source starts disabled until enabled"
assert_contains "$out" "uri=https://dl.cloudsmith.io/public/hayato/hayato/deb/debian" "default URI points to Cloudsmith"
assert_contains "$out" "suite=forky" "default suite is forky"
assert_contains "$out" "keyring=present" "committed GPG keyring is detected"

# --- build-core-deb.sh produces hayato-core.deb and hayato-apt build-repo indexes it ---
if command -v dpkg-deb >/dev/null 2>&1; then
	export BUILD_ROOT="$TMP/build"
	export HAYATO_ALLOW_NO_DEVICE=1
	REPO_DIR="$TMP/apt-repo"
	mkdir -p "$REPO_DIR"

	bash "$ROOT/scripts/build-core-deb.sh" "$REPO_DIR" >/dev/null
	cdeb="$(ls "$REPO_DIR"/hayato-core_*.deb 2>/dev/null | head -n1)"
	assert_true "hayato-core .deb is built" test -f "$cdeb"
	assert_contains "$(dpkg-deb -c "$cdeb")" "./etc/kernel/postinst.d/zz-hayato-boot" \
		"hayato-core .deb ships kernel postinst hook"
	assert_contains "$(dpkg-deb -c "$cdeb")" "./etc/initramfs/post-update.d/zz-hayato-boot" \
		"hayato-core .deb ships initramfs post-update hook"
	assert_contains "$(dpkg-deb -c "$cdeb")" "./usr/sbin/hayato-apt" \
		"hayato-core .deb ships hayato-apt in /usr/sbin (sudo PATH)"
	assert_contains "$(dpkg-deb -c "$cdeb")" "./usr/share/keyrings/hayato-archive-keyring.gpg" \
		"hayato-core .deb ships the APT archive keyring"
	ctrl="$(dpkg-deb -f "$cdeb" Depends)"
	for dep in rsync e2fsprogs dosfstools parted kmod initramfs-tools gpgv; do
		assert_contains "$ctrl" "$dep" "hayato-core Depends on $dep"
		assert_true "$dep (a Depends) is in packages/base.list" grep -qx "$dep" "$ROOT/packages/base.list"
	done
	assert_contains "$(dpkg-deb -f "$cdeb" Recommends)" "depthcharge-tools" \
		"hayato-core Recommends the depthcharge tools"
	conff="$(dpkg-deb --ctrl-tarfile "$cdeb" | tar -xO ./conffiles)"
	assert_contains "$conff" "/etc/sysctl.d/90-zram-emmc.conf" "sysctl tuning is a conffile"
	assert_contains "$conff" "/etc/sysctl.d/95-hayato-net.conf" "network ping sysctl is a conffile"
	assert_contains "$conff" "/etc/systemd/zram-generator.conf" "zram tuning is a conffile"
	assert_contains "$conff" "/etc/initramfs-tools/conf.d/hayato-compress" "initramfs compression tuning is a conffile"
	assert_contains "$conff" "/etc/systemd/journald.conf.d/90-hayato.conf" "journald tuning is a conffile"
	assert_contains "$conff" "/etc/systemd/system/tmp.mount.d/90-size.conf" "tmp.mount size cap is a conffile"
	assert_not_contains "$conff" "zz-hayato-boot" "the boot hooks are not conffiles"

	bash "$ROOT/scripts/hayato-apt.sh" build-repo "$REPO_DIR" >/dev/null
	assert_true "Packages index is generated" test -s "$REPO_DIR/Packages"
	assert_true "Packages.gz index is generated" test -s "$REPO_DIR/Packages.gz"
	assert_true "Release file is generated" test -s "$REPO_DIR/Release"
	assert_contains "$(cat "$REPO_DIR/Packages")" "Package: hayato-core" \
		"Packages index lists hayato-core"
	assert_contains "$(cat "$REPO_DIR/Release")" "Suite: forky" \
		"Release metadata targets forky"

	# The unsigned repository builds (with a warning) but --require-signature,
	# which release CI uses, refuses it.
	expect_status 1 "build-repo --require-signature refuses an unsigned repository" \
		env -u GNUPGHOME -u HAYATO_APT_GPG_PRIVATE_KEY \
		bash "$ROOT/scripts/hayato-apt.sh" build-repo --require-signature "$REPO_DIR"
	assert_false "no InRelease without a signing key" test -e "$REPO_DIR/InRelease"

	# upgrade-from-github fails closed on an unsigned release (A-012).
	(
		cd "$REPO_DIR" || exit 1
		sha256sum *.deb >SHA256SUMS
	)
	expect_status 1 "upgrade-from-github refuses a release without InRelease" \
		env HAYATO_APT_KEYRING_FILE="$KEY_FILE" \
		bash "$ROOT/scripts/hayato-apt.sh" upgrade-from-github --dir "$REPO_DIR" --dry-run

	# --- signed chain with a throwaway key ---------------------------------
	if command -v gpg >/dev/null 2>&1; then
		GH="$(mktemp -d /tmp/hayato-gpg-test.XXXXXX)"
		OTHER="$(mktemp -d /tmp/hayato-gpg-other.XXXXXX)"
		chmod 700 "$GH" "$OTHER"
		trap 'GNUPGHOME="$GH" gpgconf --kill all 2>/dev/null; GNUPGHOME="$OTHER" gpgconf --kill all 2>/dev/null; rm -rf "$TMP" "$GH" "$OTHER"' EXIT
		GNUPGHOME="$GH" gpg --batch --passphrase '' --quick-gen-key \
			'Hayato Test <test@example.invalid>' ed25519 sign never >/dev/null 2>&1
		GNUPGHOME="$OTHER" gpg --batch --passphrase '' --quick-gen-key \
			'Other Key <other@example.invalid>' ed25519 sign never >/dev/null 2>&1
		TEST_RING="$TMP/test-keyring.gpg"
		OTHER_RING="$TMP/other-keyring.gpg"
		GNUPGHOME="$GH" gpg --batch --export >"$TEST_RING"
		GNUPGHOME="$OTHER" gpg --batch --export >"$OTHER_RING"
		SECRET="$(GNUPGHOME="$GH" gpg --batch --armor --export-secret-keys)"

		SIGNED="$TMP/signed-repo"
		mkdir -p "$SIGNED"
		cp "$cdeb" "$SIGNED/"
		# The release ships this keyring; build-repo keeps one already present.
		cp "$TEST_RING" "$SIGNED/hayato-archive-keyring.gpg"
		expect_status 0 "build-repo --require-signature signs with the CI key" \
			env -u GNUPGHOME HAYATO_APT_GPG_PRIVATE_KEY="$SECRET" \
			bash "$ROOT/scripts/hayato-apt.sh" build-repo --require-signature "$SIGNED"
		assert_true "InRelease is produced" test -s "$SIGNED/InRelease"
		assert_true "Release.gpg is produced" test -s "$SIGNED/Release.gpg"

		WRONG="$TMP/wrong-key-repo"
		mkdir -p "$WRONG"
		cp "$cdeb" "$WRONG/"
		cp "$OTHER_RING" "$WRONG/hayato-archive-keyring.gpg"
		expect_status 1 "build-repo --require-signature refuses a key that is not in the shipped keyring" \
			env -u GNUPGHOME HAYATO_APT_GPG_PRIVATE_KEY="$SECRET" \
			bash "$ROOT/scripts/hayato-apt.sh" build-repo --require-signature "$WRONG"

		up() {
			local dir="$1" ring="$2"
			env HAYATO_APT_KEYRING_FILE="$ring" \
				bash "$ROOT/scripts/hayato-apt.sh" upgrade-from-github --dir "$dir" --dry-run
		}
		up_out="$(up "$SIGNED" "$TEST_RING" 2>&1)"
		assert_contains "$up_out" "hayato-core_" "upgrade-from-github matches hayato-core .deb from a signed release"
		assert_contains "$up_out" "against the signed Packages index" "upgrade-from-github verifies each .deb"

		expect_status 1 "upgrade-from-github refuses a release signed by another key" \
			up "$SIGNED" "$OTHER_RING"
		expect_status 1 "upgrade-from-github refuses a missing keyring" \
			up "$SIGNED" "$TMP/no-such-keyring.gpg"

		tamper() {
			rm -rf "$TMP/tamper"
			cp -a "$SIGNED" "$TMP/tamper"
			eval "$2"
		}
		tamper deb 'printf x >>"$TMP/tamper/$(basename "$cdeb")"; (cd "$TMP/tamper" && sha256sum *.deb >SHA256SUMS)'
		expect_status 1 "upgrade-from-github refuses a tampered .deb even with a matching SHA256SUMS" \
			up "$TMP/tamper" "$TEST_RING"
		tamper packages 'printf "\n" >>"$TMP/tamper/Packages"'
		expect_status 1 "upgrade-from-github refuses a Packages index that is not the signed one" \
			up "$TMP/tamper" "$TEST_RING"
		tamper inrelease 'sed -i "s/^Suite: .*/Suite: evil/" "$TMP/tamper/InRelease"'
		expect_status 1 "upgrade-from-github refuses a modified InRelease" \
			up "$TMP/tamper" "$TEST_RING"
		tamper nopackages 'rm -f "$TMP/tamper/Packages"'
		expect_status 1 "upgrade-from-github refuses a release without Packages" \
			up "$TMP/tamper" "$TEST_RING"
		tamper extra 'cp "$cdeb" "$TMP/tamper/hayato-extra_1.0_arm64.deb"'
		expect_status 1 "upgrade-from-github refuses a .deb the signed index does not list" \
			up "$TMP/tamper" "$TEST_RING"
	fi
fi

finish
