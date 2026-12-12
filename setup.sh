#!/bin/sh

# 1. Configure the interfaces
cat > /etc/network/interfaces <<'EOF'
auto lo
iface lo inet loopback

# Static, not DHCP: usb0 gets a random MAC each boot, so QEMU's DHCP hands out
# 10.0.2.16, .17, ... after a guest reboot, while the SSH port forward always
# targets 10.0.2.15. 10.0.2.2 = QEMU gateway, 10.0.2.3 = QEMU DNS.
auto usb0
iface usb0 inet static
	address 10.0.2.15/24
	gateway 10.0.2.2

auto eth0
iface eth0 inet dhcp
EOF
echo "nameserver 10.0.2.3" > /etc/resolv.conf

# 2. Start the networking service at boot
rc-update add networking boot

# 3. Bring it up now (optional)
rc-service networking start

# 3a. Set the clock (no RTC on the Pi): one-shot sync now, then keep ntpd running
timeout 30 ntpd -d -q -n -p pool.ntp.org || echo "NTP sync failed, continuing"
setup-ntp busybox       # enables + starts the busybox ntpd service (default runlevel)
# setup-ntp chrony
date

setup-lbu mmcblk0p1

# 4. Save the config to the SD card so it survives a reboot
# lbu commit -d

# 5. Setup repositories
setup-apkrepos -c -1    # -1: pick the first mirror (dl-cdn), -c: also enable community
apk update

setup-apkcache /media/mmcblk0p1/cache   # or: mkdir -p /media/mmcblk0p1/cache && ln -s /media/mmcblk0p1/cache /etc/apk/cache
apk cache sync                          # copy already-installed packages into it
# lbu commit -d                           # save repositories + world to the SD card

apk add openssh

# 6. SSH: key login only. run.sh put the public key on the boot partition.
KEYS=/media/mmcblk0p1/authorized_keys
if [ ! -s "$KEYS" ]; then
	echo "ERROR: $KEYS missing, refusing to disable password login" >&2
	exit 1
fi
install -d -m 700 /root/.ssh
install -m 600 "$KEYS" /root/.ssh/authorized_keys
lbu include /root/.ssh   # lbu saves only /etc by default

mkdir -p /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/10-key-only.conf <<'EOF'
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
AuthenticationMethods publickey
EOF
# sshd uses the first value it reads, so the drop-in must be included at the top
if ! grep -q '^Include /etc/ssh/sshd_config.d/' /etc/ssh/sshd_config; then
	sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
fi
ssh-keygen -A           # create missing host keys (in /etc/ssh, saved by lbu commit)
sshd -t && rc-service sshd restart

rc-update add sshd default

apk add nano

# 7. Storage partition (run.sh created it): f2fs on mmcblk0p2 at /mnt/storage0.
# f2fs is built into the rpi kernel; f2fs-tools is only needed for mkfs/fsck.
STORAGE_DEV=/dev/mmcblk0p2
STORAGE_MNT=/mnt/storage0
if [ -b "$STORAGE_DEV" ]; then
	apk add f2fs-tools
	# Format only if the partition has no filesystem yet, so a rerun keeps the data
	if ! blkid "$STORAGE_DEV" | grep -q 'TYPE='; then
		mkfs.f2fs -f -l storage0 "$STORAGE_DEV"
	fi
	# noauto: in diskless mode / is a tmpfs, so the mount point does not exist
	# when localmount runs. The local.d script creates it and mounts.
	if ! grep -q " $STORAGE_MNT " /etc/fstab; then
		echo "$STORAGE_DEV $STORAGE_MNT f2fs noauto,noatime 0 0" >> /etc/fstab
	fi
	cat > /etc/local.d/storage0.start <<EOF
#!/bin/sh
mkdir -p $STORAGE_MNT
mountpoint -q $STORAGE_MNT || mount $STORAGE_MNT
EOF
	chmod +x /etc/local.d/storage0.start
	rc-update add local default
	/etc/local.d/storage0.start
	df -h "$STORAGE_MNT"
else
	echo "WARNING: $STORAGE_DEV not found, skipping storage partition" >&2
fi

lbu commit -d