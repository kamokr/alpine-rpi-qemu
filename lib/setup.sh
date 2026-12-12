#!/bin/sh
# Set up the guest (or a real Pi) from an answer file, without asking anything.
# Usage: sh setup.sh [config]     (default: alpine.cfg next to this script)
# Safe to run again after changing the config.

set -e

WARNINGS=""

step() {
	echo "*** $*"
}

warn() {
	echo "WARNING: $*" >&2
	WARNINGS="$WARNINGS
  $*"
}

die() {
	echo "ERROR: $*" >&2
	echo "Nothing was saved to the SD card. Fix the problem and run this script again." >&2
	exit 1
}

# True if an option has a value other than "none"
enabled() {
	[ -n "$1" ] && [ "$1" != none ]
}

[ "$(id -u)" = 0 ] || die "must run as root"

# 1. Read the config
CONFIG="${1:-$(dirname "$0")/alpine.cfg}"
[ -f "$CONFIG" ] || die "$CONFIG not found"
# The config is run as a shell script, so refuse other files, such as the
# Raspberry Pi firmware's config.txt, which is in the same directory on the card
grep -q '^[A-Z]*OPTS=' "$CONFIG" ||
	die "$CONFIG is not a setup.sh config (is it the Raspberry Pi firmware's config.txt?)"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
tr -d '\r' < "$CONFIG" > "$WORK/config"   # it may have been edited on Windows
sh -n "$WORK/config" || die "syntax error in $CONFIG"

# Only the config sets these, not the environment
unset KEYMAPOPTS HOSTNAMEOPTS DEVDOPTS INTERFACESOPTS WIFIOPTS DNSOPTS \
	TIMEZONEOPTS PROXYOPTS APKREPOSOPTS USEROPTS USERSSHKEY SSHDOPTS ROOTSSHKEY \
	NTPOPTS DISKOPTS LBUOPTS APKCACHEOPTS SSHKEYONLY PACKAGESOPTS STORAGEOPTS MOTDOPTS
. "$WORK/config"

# Check what can be checked before changing anything
! enabled "$DISKOPTS" || die "DISKOPTS is not supported, set it to none"
case "$SSHKEYONLY" in
	yes|no|none|"") ;;
	*) die "SSHKEYONLY must be yes or no" ;;
esac
if enabled "$SSHDOPTS" && [ "$SSHKEYONLY" = yes ]; then
	[ "$SSHDOPTS" = openssh ] || die "SSHKEYONLY=yes needs SSHDOPTS=openssh"
	enabled "$ROOTSSHKEY" || { enabled "$USEROPTS" && enabled "$USERSSHKEY"; } ||
		die "no SSH key in the config, refusing to disable password login"
fi
case "$ROOTSSHKEY" in
	/*) [ -s "$ROOTSSHKEY" ] || die "ROOTSSHKEY: $ROOTSSHKEY is missing or empty" ;;
esac
if enabled "$STORAGEOPTS"; then
	set -- $STORAGEOPTS
	[ $# -eq 2 ] || die "STORAGEOPTS must be \"<device> <mount point>\""
	STORAGE_DEV="$1"
	STORAGE_MNT="$2"
fi

# The options below are left unquoted on purpose: they hold several arguments.

# 2. Hostname
if enabled "$HOSTNAMEOPTS"; then
	step "Hostname: $HOSTNAMEOPTS"
	setup-hostname $HOSTNAMEOPTS || die "setup-hostname failed"
	hostname -F /etc/hostname   # now, because lbu names its file after it
	sed -i "s/^127\.0\.0\.1.*/127.0.0.1\t$(hostname) localhost.localdomain localhost/" /etc/hosts
fi

# The message shown after login. Unlike other options, an empty value is not
# skipped: it clears the message.
if [ "${MOTDOPTS-none}" != none ]; then
	step "Login message (/etc/motd)"
	printf '%s' "$MOTDOPTS" > /etc/motd
	[ -z "$MOTDOPTS" ] || echo >> /etc/motd
fi

# 3. Network
if enabled "$INTERFACESOPTS"; then
	step "Network interfaces"
	set -- -i
	if enabled "$WIFIOPTS"; then
		set -- "$@" -w "$WIFIOPTS"
	fi
	printf '%s\n' "$INTERFACESOPTS" | setup-interfaces "$@" || die "setup-interfaces failed"
fi
if enabled "$DNSOPTS"; then
	step "DNS: $DNSOPTS"
	setup-dns $DNSOPTS || die "setup-dns failed"
fi
rc-update add networking boot
# Interfaces that don't exist here (eth0 in QEMU, usb0 on a Pi) are no problem
if [ -n "$SSH_CONNECTION" ]; then
	step "Running over SSH: network changes apply after a reboot"
else
	rc-service networking restart || echo "Some interfaces did not come up, continuing"
fi

if enabled "$PROXYOPTS"; then
	step "Proxy: $PROXYOPTS"
	# It also installs wget, which can fail until the repositories are set (below)
	setup-proxy -q $PROXYOPTS || true
	. /etc/profile.d/proxy.sh
elif [ "$PROXYOPTS" = none ]; then
	rm -f /etc/profile.d/proxy.sh
fi

# 4. Clock (no RTC on the Pi). setup-ntp waits forever if no server answers, so
# try a sync with a time limit first.
if enabled "$NTPOPTS"; then
	step "NTP: $NTPOPTS"
	if timeout 30 ntpd -d -q -n -p pool.ntp.org; then
		setup-ntp $NTPOPTS || die "setup-ntp failed"
	else
		warn "NTP sync failed, $NTPOPTS was not set up; run this script again to retry"
	fi
	date
fi

# 5. Where to save the config, package repositories and cache
if enabled "$LBUOPTS"; then
	step "Config storage: $LBUOPTS"
	setup-lbu $LBUOPTS || die "setup-lbu failed"
fi
if enabled "$APKREPOSOPTS"; then
	step "Package repositories: $APKREPOSOPTS"
	setup-apkrepos $APKREPOSOPTS || die "setup-apkrepos failed"
	# It adds the mirror again on every run: drop repeated lines
	awk '!seen[$0]++' /etc/apk/repositories > "$WORK/repositories"
	cat "$WORK/repositories" > /etc/apk/repositories
fi
if enabled "$APKCACHEOPTS"; then
	step "Package cache: $APKCACHEOPTS"
	setup-apkcache $APKCACHEOPTS || die "setup-apkcache failed"
	apk cache sync || die "apk cache sync failed"   # add already installed packages
fi
if enabled "$PROXYOPTS"; then
	apk add wget || die "cannot install wget"
fi

# 6. Options that install packages, so they need the repositories
if enabled "$KEYMAPOPTS"; then
	step "Keymap: $KEYMAPOPTS"
	setup-keymap $KEYMAPOPTS </dev/null || die "setup-keymap failed"
fi
if enabled "$TIMEZONEOPTS"; then
	step "Time zone: $TIMEZONEOPTS"
	setup-timezone $TIMEZONEOPTS || die "setup-timezone failed"
fi
if enabled "$DEVDOPTS"; then
	step "Device manager: $DEVDOPTS"
	setup-devd $DEVDOPTS || die "setup-devd failed"
fi
if enabled "$PACKAGESOPTS"; then
	step "Packages: $PACKAGESOPTS"
	apk add $PACKAGESOPTS || die "cannot install packages"
fi

# 7. User
if enabled "$USEROPTS"; then
	for USERNAME in $USEROPTS; do :; done   # the last word
	if id "$USERNAME" >/dev/null 2>&1; then
		step "User $USERNAME already exists, not changed"
	else
		step "User: $USERNAME"
		setup-user ${USERSSHKEY:+-k "$USERSSHKEY"} $USEROPTS || die "setup-user failed"
	fi
	lbu include "/home/$USERNAME"   # lbu saves only /etc by default
fi

# 8. SSH
if enabled "$SSHDOPTS"; then
	step "SSH server: $SSHDOPTS"
	if enabled "$ROOTSSHKEY"; then
		case "$ROOTSSHKEY" in
			/*) cat "$ROOTSSHKEY" > "$WORK/keys" ;;
			http://*|https://*|ftp://*)
				wget -qO "$WORK/keys" "$ROOTSSHKEY" || die "cannot download $ROOTSSHKEY" ;;
			*) printf '%s\n' "$ROOTSSHKEY" > "$WORK/keys" ;;
		esac
		grep -Eq '(ssh|ecdsa|sk)-[^ ]+ +AAAA' "$WORK/keys" || die "no SSH key found in ROOTSSHKEY"
		install -d -m 700 /root/.ssh
		install -m 600 "$WORK/keys" /root/.ssh/authorized_keys
		lbu include /root/.ssh
	fi

	setup-sshd -k none $SSHDOPTS || die "setup-sshd failed"   # root's key is set above

	if [ "$SSHDOPTS" = openssh ]; then
		KEY_ONLY_CONF=/etc/ssh/sshd_config.d/10-key-only.conf
		if [ "$SSHKEYONLY" = yes ]; then
			mkdir -p /etc/ssh/sshd_config.d
			cat > "$KEY_ONLY_CONF" <<'END'
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
AuthenticationMethods publickey
END
			# sshd uses the first value it reads, so the drop-in must be included at the top
			if ! grep -q '^Include /etc/ssh/sshd_config.d/' /etc/ssh/sshd_config; then
				sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
			fi
		else
			rm -f "$KEY_ONLY_CONF"
		fi
		ssh-keygen -A   # create missing host keys (in /etc/ssh, saved by lbu commit)
		sshd -t || die "sshd rejects its configuration"
		rc-service sshd restart || die "cannot restart sshd"
	fi
fi

# 9. Storage partition (run.sh created it), formatted as f2fs.
# f2fs is built into the rpi kernel; f2fs-tools is only needed for mkfs/fsck.
if enabled "$STORAGEOPTS"; then
	if [ -b "$STORAGE_DEV" ]; then
		step "Storage: $STORAGE_DEV at $STORAGE_MNT"
		NAME="$(basename "$STORAGE_MNT")"
		apk add f2fs-tools || die "cannot install f2fs-tools"
		# Format only if the partition has no filesystem yet, so a rerun keeps the data
		if ! blkid "$STORAGE_DEV" | grep -q 'TYPE='; then
			mkfs.f2fs -f -l "$NAME" "$STORAGE_DEV" || die "cannot format $STORAGE_DEV"
		fi
		# noauto: in diskless mode / is a tmpfs, so the mount point does not exist
		# when localmount runs. The local.d script creates it and mounts.
		if ! grep -q " $STORAGE_MNT " /etc/fstab; then
			echo "$STORAGE_DEV $STORAGE_MNT f2fs noauto,noatime 0 0" >> /etc/fstab
		fi
		cat > "/etc/local.d/$NAME.start" <<END
#!/bin/sh
mkdir -p $STORAGE_MNT
mountpoint -q $STORAGE_MNT || mount $STORAGE_MNT
END
		chmod +x "/etc/local.d/$NAME.start"
		rc-update add local default
		"/etc/local.d/$NAME.start" || die "cannot mount $STORAGE_DEV at $STORAGE_MNT"
		df -h "$STORAGE_MNT"
	else
		warn "$STORAGE_DEV not found, skipped the storage partition"
	fi
fi

# 10. Save everything to the SD card
if enabled "$LBUOPTS"; then
	step "Saving the configuration"
	lbu commit -d || die "lbu commit failed"
else
	warn "LBUOPTS is not set: nothing was saved, all changes are lost at reboot"
fi

if [ -n "$WARNINGS" ]; then
	step "Done, with warnings:$WARNINGS"
else
	step "Done"
fi
