#!/usr/bin/env bash
# Build the emulated SD card if there isn't one yet, and boot it in QEMU.
#   ./run.sh                 boot the disk; changes are kept
#   ./run.sh image [file]    boot an image made by make-image.sh (default:
#                            build/sdcard.img), to check it; changes are dropped
#   ./run.sh clean           delete everything in build/

set -euo pipefail

source "$(dirname "$0")/lib/common.sh"
mkdir -p "$BUILD"

ARCH="aarch64"
KERNEL="$BUILD/vmlinuz-rpi"
INITRD="$BUILD/initramfs-rpi"
DTB="$BUILD/bcm2711-rpi-4-b.dtb"
# Key for logging in to the guest; its .pub goes on the boot partition. Not in $BUILD,
# so "clean" keeps it: cards already written accept only this key.
SSH_KEY="$SCRIPT_DIR/config/id_ed25519"
SSH_PORT="2221"   # forwarded to the guest; ssh.sh uses it too

# Scratch dir for intermediate files; removed on exit, error or Ctrl-C
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Patch a Pi 4 device tree for QEMU. Usage: make_qemu_dtb <input> <output>
make_qemu_dtb() {
	step "Patching DTB for QEMU"
	dtc -@ -I dts -O dtb -o "$WORK/qemu-patch.dtbo" "$SCRIPT_DIR/lib/qemu-patch.dts"
	fdtoverlay -i "$1" -o "$2" "$WORK/qemu-patch.dtbo"

	local status
	status=$(fdtget -t s "$2" /soc/serial@7e201000/bluetooth status)
	[ "$status" = "disabled" ] || die "Bluetooth node status is '$status'"
	status=$(fdtget -t s "$2" /soc/usb@7e980000 status)
	[ "$status" = "okay" ] || die "USB node status is '$status'"
	status=$(fdtget -t s "$2" /aliases mmc0)
	[ "$status" = "/soc/mmcnr@7e300000" ] || die "mmc0 alias is '$status'"
}

# Boot QEMU's Raspberry Pi 4.
# Usage: run_qemu <kernel> <initramfs> <device tree> <drive options>
run_qemu() {
	step "Starting QEMU (SSH: ./ssh.sh, monitor on telnet localhost:4444)"
	qemu-system-aarch64 \
		-accel tcg,thread=multi \
		-machine raspi4b \
		-cpu cortex-a72 -smp 4 \
		-m 2G \
		-kernel "$1" \
		-initrd "$2" \
		-dtb "$3" \
		-append "console=ttyAMA1,115200 console=tty1 modules=loop,squashfs,sd-mod,usb-storage usbdelay=5 modloop_verify=no logo.nologo" \
		-display gtk \
		-serial stdio \
		-monitor telnet:127.0.0.1:4444,server,nowait \
		-drive "if=sd,index=0,$4" \
		-usb \
		-device usb-kbd \
		-device usb-tablet \
		-netdev "user,id=net0,hostfwd=tcp::${SSH_PORT}-:22" \
		-device usb-net,netdev=net0 \
		-rtc base=utc,clock=host
}

# Boot an SD card image without changing it. Usage: run_image <image>
run_image() {
	need partx mcopy qemu-system-aarch64 dtc fdtoverlay fdtget
	[ -f "$1" ] || die "$1 not found, run ./make-image.sh first"

	# QEMU can't run the Pi firmware, so load the image's own boot files directly
	step "Extracting kernel, initramfs and DTB from $1"
	local fat
	fat="$(boot_partition "$1")"
	mcopy -n -i "$fat" ::boot/vmlinuz-rpi ::boot/initramfs-rpi "::$(basename "$DTB")" "$WORK/"
	make_qemu_dtb "$WORK/$(basename "$DTB")" "$WORK/qemu.dtb"

	step "Changes made in the guest are not saved"
	run_qemu "$WORK/vmlinuz-rpi" "$WORK/initramfs-rpi" "$WORK/qemu.dtb" "file=$1,format=raw,snapshot=on"
}

usage() {
	echo "Usage: $0 [image [file] | clean]" >&2
	exit 1
}

case "${1:-}" in
	"")
		;;
	image)
		[ $# -le 2 ] || usage
		case "${2:-}" in -*) usage ;; esac
		run_image "${2:-$BUILD/sdcard.img}"
		exit 0
		;;
	clean)
		step "Deleting contents of $BUILD"
		find "$BUILD" -mindepth 1 -delete
		exit 0
		;;
	*)
		usage
		;;
esac

need wget gunzip partx sfdisk truncate mcopy mdir mformat qemu-img qemu-system-aarch64 dtc fdtoverlay fdtget ssh-keygen

# The setup config goes onto the disk when it is built, so it must be ready by then.
# An existing disk doesn't need it.
CONFIG="$SCRIPT_DIR/config/alpine.cfg"
if [ ! -f "$DISK" ] && [ ! -f "$CONFIG" ]; then
	cp "$SCRIPT_DIR/config/alpine.default.cfg" "$CONFIG"
	step "Created $CONFIG with the default settings"
	echo "    Edit it (hostname, time zone, users, ...), then run $0 again to build the disk."
	exit 1
fi

# SSH key pair for the guest (setup.sh disables password login)
if [ ! -f "$SSH_KEY" ]; then
	step "Generating SSH key: $SSH_KEY"
	ssh-keygen -q -t ed25519 -N "" -C "alpine-rpi4-qemu" -f "$SSH_KEY"
fi


# Download Alpine image and convert it for QEMU
if [ ! -f "$DISK" ] || [ ! -f "$KERNEL" ] || [ ! -f "$INITRD" ] || [ ! -f "$DTB" ]; then
	# Look up the latest version only here, so an existing disk boots without a network
	step "Looking up the latest Alpine version"
	LAST_ISO=$(wget -qO- "https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/$ARCH/latest-releases.yaml" | grep "iso: alpine-rpi" | cut -d':' -f2- | tr -d '[:space:]') || true
	VERSION=$(echo "$LAST_ISO" | cut -d'-' -f3)
	if [ -z "$VERSION" ]; then
		die "cannot get the latest Alpine version, check the internet connection"
	fi
	IMG_NAME="alpine-rpi-$VERSION-$ARCH.img"
	IMG="$BUILD/$IMG_NAME"
	URL_DISTR="https://dl-cdn.alpinelinux.org/alpine/v${VERSION%.*}/releases/$ARCH/$IMG_NAME.gz"   # 3.25.0 -> v3.25

	if [ ! -f "$IMG" ]; then
		if [ ! -f "$IMG.gz" ]; then
			step "Downloading Alpine image: $URL_DISTR"
			# Download to .part first so an interrupted download is never reused
			wget -O "$IMG.gz.part" "$URL_DISTR"
			mv "$IMG.gz.part" "$IMG.gz"
		else
			step "Reusing downloaded $IMG.gz"
		fi
		step "Decompressing $IMG.gz"
		gunzip "$IMG.gz"
	fi

	# Copy kernel, initramfs and DTB from the image's FAT boot partition (no root needed)
	if [ ! -f "$KERNEL" ] || [ ! -f "$INITRD" ] || [ ! -f "$DTB" ]; then
		step "Extracting kernel, initramfs and DTB from the image"
		FAT="$(boot_partition "$IMG")"
		mcopy -n -i "$FAT" \
			::boot/vmlinuz-rpi \
			::boot/initramfs-rpi \
			"::$(basename "$DTB")" \
			"$WORK/"
		mv "$WORK/vmlinuz-rpi" "$KERNEL"
		mv "$WORK/initramfs-rpi" "$INITRD"
		mv "$WORK/$(basename "$DTB")" "$DTB"
	fi

	if [ ! -f "$DISK" ]; then

		OFFSET=$(( $(partx -g -o START -n 1 "$IMG") * 512 ))

		# QEMU's emulated SD card must be a power of 2 in size: round up
		SIZE=$(stat -c %s "$IMG")
		POW2=1
		while [ "$POW2" -lt "$SIZE" ]; do
			POW2=$(( POW2 * 2 ))
		done
		# Override: 1 GiB boot partition + 1 GiB storage partition = 2 GiB
		BOOT_END=$(( 1024 * 1024 * 1024 ))   # boot partition ends (storage starts) here
		POW2=$(( 2 * BOOT_END ))
		step "Resizing disk to $(( POW2 / 1024 / 1024 )) MiB (SD card size must be a power of 2)"
		truncate -s "$POW2" "$IMG"

		# Grow the boot partition and its FAT filesystem to end at 1 GiB.
		# FAT can't be grown in place without root, so save the files,
		# enlarge the partition, reformat it as FAT32 and copy the files back.
		step "Growing boot partition and filesystem to $(( BOOT_END / 1024 / 1024 )) MiB"
		mkdir "$WORK/boot"
		mcopy -s -p -m -i "$IMG@@$OFFSET" '::*' "$WORK/boot/"
		echo ",$(( (BOOT_END - OFFSET) / 512 )),c" | sfdisk -q --no-reread -N 1 "$IMG"

		# Second partition (Linux) fills the rest of the disk. It is left
		# unformatted here: setup.sh formats it as f2fs inside the guest
		# (no mkfs.f2fs or root needed on the host) and mounts it at /mnt/storage0.
		step "Adding storage partition (formatted as f2fs by setup.sh)"
		echo "$(( BOOT_END / 512 )),+,83" | sfdisk -q --no-reread --append "$IMG"
		SECTORS=$(partx -g -o SECTORS -n 1 "$IMG")
		mformat -i "$IMG@@$OFFSET" -T "$SECTORS" -h 255 -s 63 -H $(( OFFSET / 512 )) -F -v PIBOOT ::
		(shopt -s dotglob; mcopy -s -p -m -i "$IMG@@$OFFSET" "$WORK/boot/"* ::/)
		rm -rf "$WORK/boot"

		# Put the setup script and its config on the boot partition (mounted in the guest at /media/mmcblk0p1)
		step "Copying setup.sh and alpine.cfg to the boot partition"
		mcopy -o -i "$IMG@@$OFFSET" "$SCRIPT_DIR/lib/setup.sh" "$CONFIG" ::
		mcopy -o -i "$IMG@@$OFFSET" "$SSH_KEY.pub" ::authorized_keys

		step "Converting image to qcow2: $DISK"
		# Convert to .part first so an interrupted conversion is never used as the disk
		qemu-img convert -f raw -O qcow2 "$IMG" "$DISK.part"
		mv "$DISK.part" "$DISK"
	fi

	step "Removing $IMG"
	rm -f "$IMG"
else
	step "Disk and boot files already present, skipping image download"
fi

DTB_QEMU="$BUILD/bcm2711-rpi-4-b-qemu.dtb"
make_qemu_dtb "$DTB" "$DTB_QEMU"
run_qemu "$KERNEL" "$INITRD" "$DTB_QEMU" "file=$DISK,format=qcow2"
