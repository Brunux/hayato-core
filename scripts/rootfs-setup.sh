#!/bin/bash
# Configure a freshly debootstrapped Debian rootfs. Runs INSIDE the chroot.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

: "${HOSTNAME:=hayato}"
: "${USERNAME:=brunux}"
USERPASS="${USERPASS-}"
: "${DEBIAN_SUITE:=forky}"
: "${DEBIAN_MIRROR:=http://deb.debian.org/debian}"
: "${DEBIAN_COMPONENTS:=main contrib non-free non-free-firmware}"
: "${VERSION:=0.0.0}"
: "${UI:=sway}"
: "${REPO_NAME:=Hayato}"
PKGDIR="/tmp/packages"

log() { printf '\n\033[1;34m[rootfs] ==> %s\033[0m\n' "$*"; }
warn() { printf '\n\033[1;33m[rootfs] WARN: %s\033[0m\n' "$*" >&2; }
pkgs() { grep -vE '^\s*(#|$)' "$1" 2>/dev/null | tr '\n' ' '; }

log "Configuring apt sources ($DEBIAN_SUITE)"
cat >/etc/apt/sources.list <<EOF
deb $DEBIAN_MIRROR $DEBIAN_SUITE $DEBIAN_COMPONENTS
EOF
apt-get update

log "Installing base packages"
# shellcheck disable=SC2046
apt-get install -y --no-install-recommends $(pkgs "$PKGDIR/base.list")

if [ -f "$PKGDIR/tools.list" ]; then
	log "Installing CLI tool packages"
	# shellcheck disable=SC2046
	apt-get install -y --no-install-recommends $(pkgs "$PKGDIR/tools.list")
fi

if [ -f "$PKGDIR/device.list" ]; then
	log "Installing device packages"
	# shellcheck disable=SC2046
	apt-get install -y --no-install-recommends $(pkgs "$PKGDIR/device.list")
fi

if [ -f "$PKGDIR/$UI.list" ]; then
	log "Installing UI packages ($UI)"
	# shellcheck disable=SC2046
	apt-get install -y --no-install-recommends $(pkgs "$PKGDIR/$UI.list")
fi

log "Linking the short names Debian's bat and fd-find packages do not install"
# Both binaries were renamed in Debian to avoid a name clash (bat -> batcat,
# fd-find -> fdfind), and every shell alias, the MANPAGER and
# FZF_DEFAULT_COMMAND call them by their upstream names. Deboma's setup.sh does
# the same thing. ln is guarded: a tree without packages/tools.list keeps
# building, it just does not get the aliases' targets.
for _pair in bat:batcat fd:fdfind; do
	_name=${_pair%%:*}
	_target=${_pair#*:}
	if [ -x "/usr/bin/$_target" ]; then
		ln -sfn "/usr/bin/$_target" "/usr/local/bin/$_name"
	fi
done
unset _pair _name _target

# imv installs no /usr/bin/imv either: Debian's package ships imv-wayland and
# imv-x11 plus a /usr/libexec/imv/imv wrapper that picks one from
# $WAYLAND_DISPLAY. rofi-files, hayato-view and xdg-open all call `imv`, and so
# does anyone typing it, so the short name is a symlink to the package's own
# dispatcher rather than a guess at which backend this session runs.
if [ -x /usr/libexec/imv/imv ]; then
	ln -sfn /usr/libexec/imv/imv /usr/local/bin/imv
fi

if command -v depthchargectl >/dev/null 2>&1; then
	log "Disabling depthcharge-tools' system hooks"
	# depthcharge-tools ships /etc/kernel/postinst.d and
	# /etc/initramfs/post-update.d hooks that build a depthcharge image and write
	# it to a kernel partition on every kernel/initramfs change. They know
	# nothing about this port: the board and the command line come from our
	# deviceinfo and are applied by scripts/make-kpart.sh, and the write goes
	# through scripts/install-kpart.sh, which resolves the partition from
	# kern_guid. Left enabled they also break the *build*: update-initramfs runs
	# inside the chroot, where /proc/cmdline is the host's (on this machine Nura's,
	# which does contain cros_secure), so the hook believes it is on a depthcharge
	# system, finds no kernel partition and exits 1 - and run-parts makes
	# install-kernel.sh fail. This is the switch the package provides.
	install -d /etc/depthcharge-tools
	cat >/etc/depthcharge-tools/config <<'EOF'
[depthchargectl/write]
enable-system-hooks = False
EOF
fi

log "Locale / timezone / hostname"
# Both are build inputs (scripts/lib.sh); the defaults here keep the script
# usable on its own.
LOCALE="${LOCALE:-en_US.UTF-8}"
TIMEZONE="${TIMEZONE:-America/Mexico_City}"

# /etc/locale.gen ships every entry commented out.  Uncomment the requested
# locale and generate it: a name that is not in the file makes locale-gen
# produce nothing at all, silently leaving the image without a UTF-8 locale.
if grep -q "^# *$LOCALE " /etc/locale.gen; then
	sed -i "s|^# *$LOCALE |$LOCALE |" /etc/locale.gen
elif ! grep -q "^$LOCALE " /etc/locale.gen; then
	warn "locale '$LOCALE' is not in /etc/locale.gen, using en_US.UTF-8"
	LOCALE=en_US.UTF-8
	sed -i 's|^# *en_US.UTF-8 |en_US.UTF-8 |' /etc/locale.gen
fi
locale-gen
echo "LANG=$LOCALE" >/etc/default/locale

# A bad name would leave /etc/localtime a dangling symlink (and every timestamp
# wrong), so check it against the tzdata database first.
if [ ! -e "/usr/share/zoneinfo/$TIMEZONE" ]; then
	warn "unknown timezone '$TIMEZONE', using UTC"
	TIMEZONE=UTC
fi
ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
# /etc/timezone is what dpkg-reconfigure tzdata reads; keep it in sync.
printf '%s\n' "$TIMEZONE" >/etc/timezone
echo "$HOSTNAME" >/etc/hostname
cat >/etc/hosts <<EOF
127.0.0.1	localhost
127.0.1.1	$HOSTNAME
::1		localhost ip6-localhost ip6-loopback
EOF

# The distribution's identity.  Debian ships /etc/os-release as a symlink to
# /usr/lib/os-release, which base-files owns: writing through the link would
# edit a package file, so the link is replaced by a regular file.  A base-files
# upgrade can put the symlink back, which is why check-system.sh FAILs when the
# brand disappears instead of trusting this line to have been the last word.
rm -f /etc/os-release
cat >/etc/os-release <<EOF
PRETTY_NAME="Hayato $VERSION"
NAME="Hayato"
VERSION_ID="$VERSION"
VERSION="Hayato $VERSION"
ID=hayato
ID_LIKE=debian
HOME_URL="https://github.com/Brunux/Hayato"
BUG_REPORT_URL="https://github.com/Brunux/Hayato/issues"
LOGO=hayato
EOF

# The virtual terminals' banner: agetty expands \n (node name) and \l (line).
# greetd owns vt 7, so the gettys on vt 1-6 are the ones that show this.
cat >/etc/issue <<EOF
Hayato $VERSION · light. fast. fun.
\n · \l
EOF

log "Creating user $USERNAME"
if ! id "$USERNAME" >/dev/null 2>&1; then
	# plugdev is for the udev auto-mount helper: it mounts a plugged USB drive
	# as this user (a root mount would be /run/media/root with uid=0 on vfat),
	# and polkit authorizes a session-less caller by its *group* -
	# /etc/polkit-1/rules.d/49-hayato-automount.rules names plugdev and nothing
	# else. The group ships with base-passwd (gid 46); without the membership
	# the rule matches nobody and a plugged stick stays unmounted.
	useradd -m -s /bin/bash -G sudo,video,audio,input,render,netdev,plugdev "$USERNAME"
	if [ -z "$USERPASS" ]; then
		passwd -d "$USERNAME"
	else
		echo "$USERNAME:$USERPASS" | chpasswd
	fi
fi
# Marker contract (core/AGENTS.md "Sudo and default-password policy"): this
# file means "the account still has the live empty/default password". Settings
# reads it to warn before enabling SSH, deletes it after a successful password
# change, and no installer copies it to a target.
if [ -z "$USERPASS" ] || [ "$USERPASS" = debian ]; then
	install -d -m 0755 /etc/hayato
	printf '# %s still has the live passwordless/default login; removed when changed.\n' "$USERNAME" \
		>/etc/hayato/default-password
	chown root:root /etc/hayato/default-password
	chmod 0644 /etc/hayato/default-password
else
	rm -f /etc/hayato/default-password
fi
chmod 0700 "/home/$USERNAME" 2>/dev/null || true
# Passwordless sudo is a LIVE-IMAGE-ONLY policy (core/AGENTS.md "Sudo and
# default-password policy"): it lives in this one named drop-in so every
# installer can remove it (drop_live_sudoers in lib.sh, `hayato installer`) and
# leave Debian's password-requiring `%sudo ALL=(ALL:ALL) ALL` in effect.
rm -f "/etc/sudoers.d/99-$USERNAME"
cat >/etc/sudoers.d/90-hayato-live <<'EOF'
# Hayato live image only: removed by the installer. An installed system asks
# for the user's password. See core/AGENTS.md "Sudo and default-password policy".
%sudo ALL=(ALL) NOPASSWD:ALL
EOF
chmod 0440 /etc/sudoers.d/90-hayato-live

log "System tuning for this device (see docs/optimization.md)"
# zram: swap in compressed RAM. systemd-zram-generator reads this file, and the
# three lines are this port's decision, so their reasons travel into the image.
#
# zram-size = ram / 2, i.e. 1.9 GiB on this machine.
# The size is the capacity of the *swap*, not of the memory it spends: pages enter
# uncompressed and are kept compressed, and this machine measured 4.4:1 resident
# (427 MiB of pages in 97.7 MiB, docs/optimization.md section 12). Half of RAM
# therefore gives 1.9 GiB of fast swap for about 0.44 GiB of memory, which held the
# measured heavy load (1.4 GB of a 1.9 GB device, 72 %) without spilling - and it
# bounds the other end, which is what half was chosen for: pages that do not compress
# (already-compressed media, encrypted blobs) cost 1:1, so a device sized to all of
# RAM could hold 3.7 GiB resident, the whole machine, before one page reached the
# card. At half, the store can never take more than the other half leaves free.
# The overflow past the cap goes to the auxiliary swap at priority 10 (a card, ~1-2
# MB/s of random writes), which is the tier that partition exists for.
#
# The three kernel settings below are why a cap of any size is usable at all - with
# the kernel's own defaults the swap-in path itself was the latency:
# 1) vm.page-cluster=3 read ahead 8 pages (32 KB), which blew out the 32 KB L1 data
#    cache of the Cortex-A55 LITTLE cores on every swap-in; 0 decompresses one 4 KB
#    page (~1 us on an A76) and leaves the cache alone;
# 2) vm.vfs_cache_pressure=50 hoarded directory/inode caches and forced application
#    memory into swap; 100 reclaims the clean cache first;
# 3) vm.watermark_boost_factor=15000 started kswapd churn during allocation bursts; 0
#    stops it.
# Plus lz4 (~1 us decompress on an A76, and no zstd trade on the in-order A55s) and
# the MMC interrupts moved off CPU0 (hayato-irq-balance), so swap-in never competes
# with the ChromeOS EC that reads the keyboard.
#
# No zram-resident-limit, deliberately. It reads like the valve for incompressible
# data, but a limit fails the store with BLK_STS_IOERR (zram_bio_write) and the swap
# allocator keeps choosing zram anyway: it picks by slot exhaustion, not by write
# success. The overflow would become an I/O error on swapped-out data instead of a
# page handed to the card at priority 10, and the auxiliary swap this port ships
# would become hibernate-only. Only the nominal cap falls through cleanly.
#
# The algorithm stays lz4: it compresses and decompresses fast, which is what
# matters when the machine is already under pressure. Wholesale zstd trades
# 2-4x CPU on the in-order A55 cluster for a modest ratio gain.
#
# The measurements are docs/optimization.md, "zram sizing".
install -d /etc/systemd
cat >/etc/systemd/zram-generator.conf <<'EOF'
[zram0]
zram-size = min(ram / 2, 4096)
compression-algorithm = lz4
swap-priority = 100
EOF

# Disable initramfs-tools RESUME=auto so an unplugged external SD/USB auxiliary
# swap partition never stalls initramfs for 30s on boot (explicit kernel cmdline
# resume= still works when hibernation is configured).
install -d /etc/initramfs-tools/conf.d
printf 'RESUME=none\n' >/etc/initramfs-tools/conf.d/resume
printf 'COMPRESS=lz4\n' >/etc/initramfs-tools/conf.d/hayato-compress

# Bound journald RAM/disk footprint and batch flash flushes.
install -d /etc/systemd/journald.conf.d
cat >/etc/systemd/journald.conf.d/90-hayato.conf <<'EOF'
[Journal]
RuntimeMaxUse=16M
SystemMaxUse=64M
MaxRetentionSec=14day
Compress=yes
SyncIntervalSec=15m
EOF

# Cap /tmp tmpfs so temporary files cannot exhaust RAM on 4 GB devices.
install -d /etc/systemd/system/tmp.mount.d
cat >/etc/systemd/system/tmp.mount.d/90-size.conf <<'EOF'
[Mount]
Options=mode=1777,strictatime,nosuid,nodev,size=512M
EOF

# Memory and writeback policy for ARM64 flash + zram systems (4 GB RAM class).
# vm.page-cluster = 0 prevents 8-page readahead cache pollution on zram swap.
# vm.watermark_boost_factor = 0 stops kswapd churn during memory spikes.
# vm.compaction_proactiveness = 0 disables background kcompactd CPU cycles.
install -d /etc/sysctl.d
cat >/etc/sysctl.d/90-zram-emmc.conf <<'EOF'
vm.swappiness = 160
vm.vfs_cache_pressure = 100
vm.page-cluster = 0
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = 125
vm.compaction_proactiveness = 0
vm.dirty_bytes = 67108864
vm.dirty_background_bytes = 16777216
vm.dirty_writeback_centisecs = 1500
EOF

# Allow unprivileged ICMP echo sockets (SOCK_DGRAM) so `ping` works cleanly
# even if rootfs copies/installers do not preserve cap_net_raw file xattrs.
cat >/etc/sysctl.d/95-hayato-net.conf <<'EOF'
net.ipv4.ping_group_range = 0 2147483647
EOF

# MGLRU runtime tuning: protect active working sets from swap thrashing
install -d /etc/tmpfiles.d
cat >/etc/tmpfiles.d/mglru.conf <<'EOF'
w /sys/kernel/mm/lru_gen/min_ttl_ms - - - - 1000
EOF

# I/O scheduler: kyber for eMMC/SD/USB flash (low latency under mixed load),
# none for NVMe (hardware multi-queue).
install -d /etc/udev/rules.d
cat >/etc/udev/rules.d/60-io-scheduler.rules <<'EOF'
ACTION=="add|change", KERNEL=="mmcblk[0-9]*|sd[a-z]", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="kyber"
ACTION=="add|change", KERNEL=="nvme[0-9]*n[0-9]*", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="none"
EOF

install -d /usr/local/sbin

if [ -d /tmp/hayato-etc ]; then
	install -d -m 755 /etc/hayato
	( cd /tmp/hayato-etc && cp -a . /etc/hayato/ )
	chmod 644 /etc/hayato/device /etc/hayato/deviceinfo /etc/hayato/kernel /etc/hayato/kernel-cmdline.conf 2>/dev/null || true
fi

if [ -d /tmp/hayato-runtime ]; then
	install -d -m 755 /usr/libexec/hayato
	( cd /tmp/hayato-runtime && cp -a . /usr/libexec/hayato/ )
	chmod 755 /usr/libexec/hayato/*.sh 2>/dev/null || true
	chmod 755 /usr/libexec/hayato/boot/*.sh 2>/dev/null || true
	chmod 755 /usr/libexec/hayato/check/*.sh 2>/dev/null || true
	ln -sfn /usr/libexec/hayato/check-system.sh /usr/sbin/check-system.sh
	ln -sfn /usr/libexec/hayato/check-system.sh /usr/local/sbin/check-system.sh
	if [ -x /usr/libexec/hayato/hayato-apt.sh ]; then
		ln -sfn /usr/libexec/hayato/hayato-apt.sh /usr/sbin/hayato-apt
		ln -sfn /usr/libexec/hayato/hayato-apt.sh /usr/local/sbin/hayato-apt
	fi
fi

if [ -d /tmp/hayato-apt ]; then
	install -d -m 755 /usr/share/keyrings /etc/apt/keyrings /etc/apt/sources.list.d
	if [ -f /tmp/hayato-apt/hayato-archive-keyring.gpg ]; then
		install -m 644 /tmp/hayato-apt/hayato-archive-keyring.gpg /usr/share/keyrings/hayato-archive-keyring.gpg
		install -m 644 /tmp/hayato-apt/hayato-archive-keyring.gpg /etc/apt/keyrings/hayato-archive-keyring.gpg
	fi
	if [ -f /tmp/hayato-apt/hayato-archive-keyring.asc ]; then
		install -m 644 /tmp/hayato-apt/hayato-archive-keyring.asc /usr/share/keyrings/hayato-archive-keyring.asc
	fi
	if [ -f /tmp/hayato-apt/hayato.sources ]; then
		install -m 644 /tmp/hayato-apt/hayato.sources /etc/apt/sources.list.d/hayato.sources
	fi
fi

install -d /etc/kernel/postinst.d /etc/initramfs/post-update.d
# The hook is scripts/zz-hayato-boot, staged by build-rootfs.sh (one source,
# shared with the hayato-core .deb).
install -m 0755 /tmp/hayato-hooks/zz-hayato-boot /etc/kernel/postinst.d/zz-hayato-boot
install -m 0755 /etc/kernel/postinst.d/zz-hayato-boot /etc/initramfs/post-update.d/zz-hayato-boot

log "Enabling services"
# ssh.service is deliberately left disabled on fresh images so default credentials
# are never exposed over the network out-of-the-box; enable via Settings -> SSH.
systemctl enable NetworkManager 2>/dev/null || true
systemctl disable ssh 2>/dev/null || true
# systemd-oomd (PSI-based; Debian's defaults configure it) and the zram swap the
# generator creates. systemd-zram-generator needs no enabling - it is a systemd
# generator, and dev-zram0.swap exists from the moment the unit files are
# generated at boot. zramswap is zram-tools' unit and is gone with the package.
systemctl enable systemd-oomd 2>/dev/null || true
# openvpn.service only starts openvpn@<name> for /etc/openvpn/*.conf, of which
# the image has none; NetworkManager's plugin runs openvpn itself. Not at boot.
systemctl disable openvpn.service 2>/dev/null || true
# Periodic flash discard; skip e2scrub background LVM/ext4 scans on flash devices.
systemctl enable fstrim.timer 2>/dev/null || true
systemctl disable e2scrub_reap.service e2scrub_all.timer 2>/dev/null || true
systemctl set-default graphical.target 2>/dev/null || true

# Defer heavy periodic maintenance jobs until on AC power.
for _svc in apt-daily.service apt-daily-upgrade.service man-db.service; do
	install -d "/etc/systemd/system/${_svc}.d"
	cat >"/etc/systemd/system/${_svc}.d/90-ac-power.conf" <<'EOF'
[Unit]
ConditionACPower=true
EOF
done
unset _svc

log "Generating ssh host keys whenever they are missing"
# Debian's sshd-keygen.service runs only when ConditionFirstBoot=yes, i.e. when
# /etc/machine-id was empty at boot. Everything built here ships as a copy of an
# image (write-sd.sh, install-emmc.sh) and a copy is routinely written from a
# tree that already generated its id, so the condition is false, ssh-keygen
# never runs and ssh.service dies on every boot with
# "sshd: no hostkeys available -- exiting." (hit on both the card and the eMMC
# install). Reset the inherited condition list and key on the thing that
# actually matters, the host keys being absent. It is a no-op - one stat - from
# the boot that creates them on.
install -d /etc/systemd/system/sshd-keygen.service.d
cat >/etc/systemd/system/sshd-keygen.service.d/90-run-when-keys-are-missing.conf <<'EOF'
[Unit]
ConditionFirstBoot=
ConditionPathExists=!/etc/ssh/ssh_host_ed25519_key
EOF

# Boot speed: do not block sysinit.target on eager binfmt_misc mounting (~0.75s)
# and do not block greetd/systemd-user-sessions.service on NetworkManager (~0.4s)
# so the login greeter appears immediately while Wi-Fi and SSH start in parallel.
systemctl mask systemd-binfmt.service 2>/dev/null || ln -sfn /dev/null /etc/systemd/system/systemd-binfmt.service
systemctl mask NetworkManager-wait-online.service 2>/dev/null || ln -sfn /dev/null /etc/systemd/system/NetworkManager-wait-online.service
# A drop-in cannot do this: "Dependencies (After=, etc.) cannot be reset to an
# empty list" (systemd.unit(5)), so the old 90-no-network-wait.conf left
# network.target in place. The unit is overridden whole: systemd's own, minus
# network.target. check-core.sh asserts the resulting After= list.
rm -f /etc/systemd/system/systemd-user-sessions.service.d/90-no-network-wait.conf
rmdir /etc/systemd/system/systemd-user-sessions.service.d 2>/dev/null || true
cat >/etc/systemd/system/systemd-user-sessions.service <<'EOF'
# Hayato: systemd's unit without After=network.target, so greetd does not wait
# for NetworkManager (core/AGENTS.md "Boot-speed defaults").
[Unit]
Description=Permit User Sessions
Documentation=man:systemd-user-sessions.service(8)
After=remote-fs.target nss-user-lookup.target home.mount

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/lib/systemd/systemd-user-sessions start
ExecStop=/usr/lib/systemd/systemd-user-sessions stop
EOF

# Debian's libpam reads /etc/pam.d only and logs "/usr/lib/pam.d is not
# supported" for a service found in the vendor directory alone (systemd-user,
# polkit-1), which then runs with /etc/pam.d/other: the user manager loses
# pam_limits (PipeWire's rtprio/memlock) and pam_keyinit. Copy what is missing;
# an existing /etc file is the administrator's and is kept.
for _v in /usr/lib/pam.d/*; do
	[ -f "$_v" ] || continue
	[ -e "/etc/pam.d/${_v##*/}" ] || install -m 0644 "$_v" "/etc/pam.d/${_v##*/}"
done
unset _v

if [ -f "$PKGDIR/$UI.list" ] && [ "$UI" = "sway" ]; then
	log "Configuring greetd"
	# Debian's greetd package creates the '_greetd' system user while the
	# upstream documentation uses 'greetd'. Pick whichever exists, otherwise
	# greetd exits with "configured default session user 'greetd' not found".
	GREETD_USER=_greetd
	grep -q "^$GREETD_USER:" /etc/passwd || GREETD_USER=greetd
	grep -q "^$GREETD_USER:" /etc/passwd || GREETD_USER=root
	mkdir -p /etc/greetd
	# vt 7: Debian's greetd.service declares Conflicts=getty@tty7.service, so it
	# expects to own tty7; on vt 1 it collides with getty@tty1.
	#
	# `/var/lib/hayato/greeter` stores remembered username, session, and theme
	# state for the native `hayato-greeter` (spec 021), owned by `_greetd`.
	install -d -o "$GREETD_USER" -g "$GREETD_USER" -m 0755 /var/lib/hayato/greeter
	cat >/etc/greetd/config.toml <<EOF
[terminal]
vt = 7

[default_session]
command = "/usr/bin/hayato-greeter --session"
user = "$GREETD_USER"
EOF

	# greetd does not pass its own environment to the session: its worker execs
	# /bin/sh with the PAM environment alone (pam_getenvlist()), and Debian's
	# common-session only brings in pam_systemd. Without pam_env the session
	# therefore starts with no LANG at all - every terminal prints
	# "warning: foot: 'C' is not a UTF-8 locale, falling back to 'C.UTF-8'" - and
	# sorting, matching and non-ASCII text are C instead of UTF-8. These are the
	# two lines Debian's /etc/pam.d/login uses for the same job, and pam_systemd
	# passes what they set on to the user manager as well.
	if ! grep -q 'pam_env\.so.*envfile=/etc/default/locale' /etc/pam.d/greetd; then
		cat >>/etc/pam.d/greetd <<'EOF'
# Locale for the session: greetd builds the session environment from PAM alone.
session	required	pam_env.so readenv=1
session	required	pam_env.so readenv=1 envfile=/etc/default/locale
EOF
	fi
	systemctl enable greetd 2>/dev/null || true
fi

log "Installing UI files ($UI)"
# uis/<ui>/files is a tree: everything but home/ is copied over / as root,
# home/ is merged into the user's home directory.
if [ -d /tmp/device-files ]; then
	log "Installing device files overlay"
	for entry in /tmp/device-files/*; do
		[ -e "$entry" ] || continue
		cp -a "$entry" /
	done
fi

if [ -d /tmp/ui-files ]; then
	# The shipped configuration is written against the default user's home;
	# rewrite it when a different USERNAME was requested.
	if [ "$USERNAME" != "brunux" ]; then
		grep -rlZ --binary-files=without-match '/home/brunux' /tmp/ui-files 2>/dev/null |
			xargs -0 -r sed -i "s|/home/brunux|/home/$USERNAME|g"
	fi
	for entry in /tmp/ui-files/*; do
		[ -e "$entry" ] || continue
		[ "$(basename "$entry")" = home ] && continue
		cp -a "$entry" /
	done
	if [ -d /tmp/ui-files/home ]; then
		install -d -o "$USERNAME" -g "$USERNAME" "/home/$USERNAME"
		cp -a /tmp/ui-files/home/. "/home/$USERNAME/"
		chown -R "$USERNAME:$USERNAME" "/home/$USERNAME"
	fi
	# The folders a desktop is expected to have.  The overlay ships Pictures
	# (the wallpapers live there) and nothing else, because git cannot carry an
	# empty directory - and Places lists only what exists, so Documents,
	# Downloads, Music and Videos were four missing rows, and yt-dlp had no
	# ~/Downloads to write into.  Created here, owned by the user, so the tree
	# stays the truth about *files* and the build owns the *folders*.
	if [ -d "/home/$USERNAME" ]; then
		for _d in Documents Downloads Music Videos; do
			install -d -o "$USERNAME" -g "$USERNAME" "/home/$USERNAME/$_d"
		done
	fi
	# Debian's fonts-nerd-symbols package ships /etc/fonts/conf.d/10-nerd-font-symbols.conf,
	# which uses <alias binding="same"> for 50+ monospace families to Symbols Nerd Font.
	# Because Symbols Nerd Font has zero Latin alphanumeric glyphs, web browsers (Chromium)
	# and editors resolve code blocks to a symbols-only font and fail to render text.
	# Foot and kitty configure Symbols Nerd Font Mono explicitly in their own fallback
	# chains, so disabling this fontconfig symlink restores proper monospace resolution.
	rm -f /etc/fonts/conf.d/10-nerd-font-symbols.conf

	# The two caches the first session would otherwise build, built here once:
	# fontconfig's system cache (`fc-cache -s`) and the icon theme's index.  Both
	# are the kind of cost nobody attributes to a cold cache - the first
	# terminal takes noticeably longer to draw its first glyph and the first
	# `rofi -show drun` walks 220 icons before it shows a row - and both are
	# free to remove now that the chroot has the theme and the fonts.  A tool
	# that is missing (or a failed run) is a warning, not a build failure: the
	# result is still a correct image, just a slower first launch, and
	# `check-system.sh` reports which cache is absent.
	if command -v fc-cache >/dev/null 2>&1; then
		fc-cache -f -s >/dev/null 2>&1 ||
			warn "fc-cache failed: the first font lookup will walk every font directory"
	fi
	if command -v gtk-update-icon-cache >/dev/null 2>&1 &&
		[ -d /usr/share/icons/Hayato ]; then
		gtk-update-icon-cache -q -t -f /usr/share/icons/Hayato 2>/dev/null ||
			warn "gtk-update-icon-cache failed: the first launcher scan will walk the theme"
	fi
	if command -v plymouth-set-default-theme >/dev/null 2>&1 &&
		[ -f /usr/share/plymouth/themes/hayato/hayato.plymouth ]; then
		plymouth-set-default-theme hayato >/dev/null 2>&1 ||
			warn "plymouth-set-default-theme hayato failed"
	fi
	# A script without the execute bit is the quietest bug in this tree: it is
	# in the image, `-r` passes, and the key that runs it does nothing at all
	# (sway's `exec` gets EACCES and the message goes to the journal, which
	# nobody reads after a keypress). Three menus of the batch that answered the
	# card's report were committed that way, and only a booted card found it, so
	# the build refuses it here.
	if [ -d "/home/$USERNAME/.config/bin" ]; then
		_noexec=""
		for _f in "/home/$USERNAME"/.config/bin/*; do
			[ -f "$_f" ] || continue
			[ -x "$_f" ] || _noexec="$_noexec ${_f##*/}"
		done
		if [ -n "$_noexec" ]; then
			warn "not executable:$_noexec"
			warn "the key or menu row that runs one of those would do nothing (exec gets EACCES)"
			exit 1
		fi
	fi
else
	warn "no UI files staged for '$UI'"
fi

log "Installing editxr (the Notes editor)"
# editxr is not in Debian: build-rootfs.sh fetched the pinned static aarch64
# release and verified it, and the tarball is one file. It lands in
# /usr/local/bin because it has no self-updater to keep working from a user
# directory; the image is rebuilt to move it.
if [ -f /tmp/editxr.tgz ]; then
	install -d -m 0755 /usr/local/bin
	tar -xzf /tmp/editxr.tgz -C /usr/local/bin editxr
	chmod 0755 /usr/local/bin/editxr
	rm -f /tmp/editxr.tgz
	if [ ! -x /usr/local/bin/editxr ]; then
		warn "editxr did not extract: /usr/local/bin/editxr is missing"
		exit 1
	fi
fi

log "Installing OpenCode (the agent the menu launches, already installed)"
# The Agents menu's other CLIs are installed by the user with npm into ~/.local;
# OpenCode ships with the image instead (tools/opencode/ pins the arm64 tarball,
# and build-rootfs.sh fetched it, verified it and left it here). It lands in
# ~/.opencode/bin, owned by the user, because that is the layout its own updater
# recognises: `opencode upgrade` prints "Using method: curl" for a binary there
# and rewrites it in place, while from /usr/local it answers "installation
# method not found" and asks for a package manager - a root-owned copy could only
# be moved by rebuilding the image. Nothing is signed in: the credentials live in
# the agent's data directory, which this never creates.
if [ -f /tmp/opencode.tgz ] && [ -d "/home/$USERNAME" ]; then
	_oc_bin="/home/$USERNAME/.opencode/bin"
	install -d -o "$USERNAME" -g "$USERNAME" "$_oc_bin"
	tar -xzf /tmp/opencode.tgz -C "$_oc_bin" --strip-components=2 --no-same-owner \
		package/bin/opencode
	chown "$USERNAME:$USERNAME" "$_oc_bin/opencode"
	chmod 0755 "$_oc_bin/opencode"
	rm -f /tmp/opencode.tgz
	# A tarball that did not extract leaves the Agents menu offering to install
	# an agent the image claims to carry, so stop the build instead.
	if [ ! -x "$_oc_bin/opencode" ]; then
		warn "OpenCode did not extract: $_oc_bin/opencode is missing"
		exit 1
	fi
fi

log "Installing the repository copy ($REPO_NAME)"
# The device-side scripts (install-emmc.sh, install-kpart.sh) source
# scripts/lib.sh and read devices/, kernels/ and uis/, so the checkout has to be
# on the booted system for them to run there at all.  build-rootfs.sh stages it
# from git (HEAD) and writes /etc/debian-aarch64-revision, which also travels
# with the copy.
if [ -d /tmp/repo ]; then
	DEST="/home/$USERNAME/Dev/$REPO_NAME"
	install -d -o "$USERNAME" -g "$USERNAME" "${DEST%/*}"
	rm -rf "$DEST"
	cp -a /tmp/repo "$DEST"
	[ -f /etc/debian-aarch64-revision ] && cp /etc/debian-aarch64-revision "$DEST/REVISION"
	chown -R "$USERNAME:$USERNAME" "$DEST"
fi

log "Rootfs configuration done"
