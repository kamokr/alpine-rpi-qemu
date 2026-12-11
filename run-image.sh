#!/usr/bin/env bash
# Boot the SD card image made by make-image.sh in QEMU, to check it before
# writing it to a card. Usage: ./run-image.sh [image]   (default: data/sdcard.img)
# The card shows up as mmcblk0, as on a real Pi 4 (run.sh: mmcblk1).
# The image is not changed: everything the guest writes is dropped on exit.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DATA="$SCRIPT_DIR/data"
DTB_QEMU="$DATA/bcm2711-rpi-4-b-qemu.dtb"   # made by run.sh
SSH_PORT="2221"   # same as run.sh, so ssh.sh works; don't run both at once

step() {
	echo "*** $*"
}

die() {
	echo "ERROR: $*" >&2
	exit 1
}

case "${1:-}" in
	-*)
		echo "Usage: $0 [image]" >&2
		exit 1
		;;
esac
IMG="${1:-$DATA/sdcard.img}"

for cmd in partx mcopy fdtput qemu-system-aarch64; do
	command -v "$cmd" >/dev/null || die "Missing required command: $cmd"
done
[ -f "$IMG" ] || die "$IMG not found, run ./make-image.sh first"
[ -f "$DTB_QEMU" ] || die "$DTB_QEMU not found, run ./run.sh first"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# QEMU can't run the Pi firmware, so load the image's own kernel and initramfs directly
step "Extracting kernel and initramfs from $IMG"
FAT="$IMG@@$(( $(partx -g -o START -n 1 "$IMG") * 512 ))"
mcopy -n -i "$FAT" ::boot/vmlinuz-rpi ::boot/initramfs-rpi "$WORK/"

# Linux numbers SD controllers by these aliases. A real Pi 4 has the card on emmc2
# (mmc0), QEMU has it on mmcnr (mmc1). Swap them so the card becomes mmcblk0.
step "Swapping mmc0 and mmc1 in a copy of the device tree"
cp "$DTB_QEMU" "$WORK/pi.dtb"
fdtput -t s "$WORK/pi.dtb" /aliases mmc0 /soc/mmcnr@7e300000
fdtput -t s "$WORK/pi.dtb" /aliases mmc1 /emmc2bus/mmc@7e340000

step "Starting QEMU (SSH: ./ssh.sh, monitor on telnet localhost:4444); changes are not saved"
qemu-system-aarch64 \
  -accel tcg,thread=multi \
  -machine raspi4b \
  -cpu cortex-a72 -smp 4 \
  -m 2G \
  -kernel "$WORK/vmlinuz-rpi" \
  -initrd "$WORK/initramfs-rpi" \
  -dtb "$WORK/pi.dtb" \
  -append "console=ttyAMA1,115200 console=tty1 modules=loop,squashfs,sd-mod,usb-storage usbdelay=5 modloop_verify=no logo.nologo" \
  -display gtk \
  -serial stdio \
  -monitor telnet:127.0.0.1:4444,server,nowait \
  -drive "file=${IMG},if=sd,index=0,format=raw,snapshot=on" \
  -usb \
  -device usb-kbd \
  -device usb-tablet \
  -netdev "user,id=net0,hostfwd=tcp::${SSH_PORT}-:22" \
  -device usb-net,netdev=net0 \
  -rtc base=utc,clock=host
