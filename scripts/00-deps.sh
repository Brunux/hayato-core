#!/bin/bash
# Install host build dependencies.
#
# The build system targets an Alpine host (apk), which is what the reference
# machine ran when the first release was cut; the same tools are installable
# from Debian (apt), which is what a Hayato running *this* port is.  Both paths
# install the same set: a Linux kernel built with LLVM=1, debootstrap for the
# target rootfs, and the ChromeOS GPT / depthcharge tools.
#
# Run as a normal user (it re-execs itself through sudo) or as root.
set -euo pipefail
. "$(dirname "$0")/lib.sh"

if [ "$(id -u)" -ne 0 ]; then
	exec sudo -n "$(readlink -f "$0")" "$@"
fi

# imagemagick is only make-icons.sh's (the launcher, the command palette and the
# freedesktop names that script renders), rsvg-convert (librsvg2-bin) and
# JetBrains Mono are make-brand.sh's (the mark, the wallpaper, the SVG, the
# social card and both block-character wordmarks), and fontconfig and sha256sum
# are make-emojis.sh's and make-glyphs.sh's (fc-match/fc-query, the font whose
# glyphs a table is filtered against, and the pin its SHA256).  Every PNG and
# table those scripts produce is committed, so a build without them still builds
# - only an edit needs them.  Regenerating the emoji table also needs the font
# itself (fonts-noto-color-emoji) and the glyph table its own symbol font
# (fonts-nerd-symbols); both are desktop packages and live in
# uis/sway/packages.list, so the host only needs them installed where the
# scripts run.
if command -v apk >/dev/null 2>&1; then
	log "Installing host build dependencies (apk)"
	apk add --no-cache \
		bash bc bison flex \
		clang clang-libclang lld llvm \
		rust rust-bindgen rust-src rustfmt shellcheck \
		openssl openssl-dev elfutils-dev pahole \
		perl python3 \
		findutils rsync cpio patch \
		xz zstd lz4 gzip \
		git curl wget \
		dtc kmod \
		make gcc musl-dev binutils pkgconf \
		meson samurai scdoc \
		wlroots-dev wayland-protocols wayland-dev \
		pixman-dev libdrm-dev mesa-dev lcms2-dev \
		libxkbcommon-dev cairo-dev pango-dev gdk-pixbuf-dev \
		pcre2-dev json-c-dev libevdev-dev libinput-dev elogind-dev \
		xcb-util-wm-dev xcb-util-dev \
		debootstrap \
		cgpt vboot-utils depthcharge-tools \
		imagemagick librsvg fontconfig \
		e2fsprogs dosfstools parted gptfdisk \
		util-linux
elif command -v apt-get >/dev/null 2>&1; then
	# Debian names differ in a few places, all of them deliberate:
	#   * musl-dev has no role here - Debian's libc is glibc and build-essential
	#     already pulls libc6-dev in;
	#   * rust-bindgen is `bindgen`, elfutils-dev is `libelf-dev` (elfutils) +
	#     `dwarves` (pahole) + `libelf-dev`'s headers, openssl-dev is
	#     `libssl-dev`;
	#   * futility is `vboot-kernel-utils` and cgpt is `cgpt`: vboot-utils only
	#     ships crossystem, so installing it alone leaves both missing;
	#   * gptfdisk is `gdisk`, dtc is `device-tree-compiler`.
	# clang/lld/llvm build the kernel with LLVM=1; rustc/rust-src/bindgen are
	# needed by CONFIG_RUST=y and dwarves by CONFIG_DEBUG_INFO_BTF=y.
	# rust-clippy and rustfmt are what `.github/workflows/rust.yml` runs
	# (`cargo fmt --check`, `cargo clippy -D warnings`), so the same two
	# commands answer here before a push does.
	# The compositor (compositors/swayfx) is a meson project: its own build
	# needs meson/ninja/scdoc plus the wlroots 0.20 development files, which is
	# the version in forky and the one the fork is written against.
	log "Installing host build dependencies (apt)"
	export DEBIAN_FRONTEND=noninteractive
	apt-get update
	apt-get install -y \
		bash bc bison flex \
		build-essential clang lld llvm libclang-dev \
		rustc rust-src cargo bindgen rustfmt rust-clippy shellcheck \
		libssl-dev libelf-dev dwarves \
		perl python3 \
		findutils rsync cpio patch \
		xz-utils zstd lz4 gzip \
		git curl wget ca-certificates \
		device-tree-compiler kmod \
		make pkgconf \
		meson ninja-build scdoc \
		libwlroots-0.20-dev wayland-protocols libwayland-dev \
		libpixman-1-dev libdrm-dev libegl-dev libgles-dev libgbm-dev liblcms2-dev \
		libxkbcommon-dev libcairo2-dev libpango1.0-dev libgdk-pixbuf-2.0-dev \
		libpcre2-dev libjson-c-dev libevdev-dev libinput-dev libsystemd-dev \
		libxcb1-dev libxcb-icccm4-dev libxcb-composite0-dev libxcb-xkb-dev \
		libxcb-errors-dev \
		libgtk-4-dev libwebkitgtk-6.0-dev \
		libasound2-dev libpulse-dev libudev-dev libdrm-dev libfribidi-dev libass-dev \
		libzstd-dev liblzma-dev \
		debootstrap \
		cgpt vboot-kernel-utils depthcharge-tools \
		imagemagick librsvg2-bin fontconfig \
		e2fsprogs dosfstools parted gdisk \
		util-linux udev
else
	die "no supported package manager found (apk or apt-get)"
fi

log "Done. Tool versions:"
clang --version | head -1
ld.lld --version
rustc --version 2>/dev/null || true
bindgen --version 2>/dev/null || true
debootstrap --version 2>/dev/null || true
meson --version 2>/dev/null || true
