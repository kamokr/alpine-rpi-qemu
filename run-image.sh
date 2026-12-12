#!/usr/bin/env bash
# Boot the SD card image made by make-image.sh in QEMU, to check it before
# writing it to a card. Usage: ./run-image.sh [image]   (default: build/sdcard.img)
# The image is not changed: everything the guest writes is dropped on exit.

set -euo pipefail

source "$(dirname "$0")/lib/common.sh"

case "${1:-}" in
	-*)
		echo "Usage: $0 [image]" >&2
		exit 1
		;;
esac
IMG="${1:-$BUILD/sdcard.img}"

need partx mcopy qemu-system-aarch64
[ -f "$IMG" ] || die "$IMG not found, run ./make-image.sh first"
[ -f "$DTB_QEMU" ] || die "$DTB_QEMU not found, run ./run.sh first"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# QEMU can't run the Pi firmware, so load the image's own kernel and initramfs directly
step "Extracting kernel and initramfs from $IMG"
FAT="$(boot_partition "$IMG")"
mcopy -n -i "$FAT" ::boot/vmlinuz-rpi ::boot/initramfs-rpi "$WORK/"

step "Starting QEMU (SSH: ./ssh.sh, monitor on telnet localhost:4444); changes are not saved"
run_qemu "$WORK/vmlinuz-rpi" "$WORK/initramfs-rpi" "file=$IMG,format=raw,snapshot=on"
