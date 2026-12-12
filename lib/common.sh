# Shared by run.sh, make-image.sh and run-image.sh, which source it.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="$SCRIPT_DIR/build"                   # everything that can be rebuilt
DISK="$BUILD/alpine.aarch64.qcow2"          # the disk run.sh builds and boots
DTB_QEMU="$BUILD/bcm2711-rpi-4-b-qemu.dtb"  # Pi 4 device tree patched by run.sh
SSH_PORT="2221"                             # forwarded to the guest; ssh.sh uses it too

step() {
	echo "*** $*"
}

die() {
	echo "ERROR: $*" >&2
	exit 1
}

# Fail early if a required tool is missing
need() {
	local cmd
	for cmd in "$@"; do
		command -v "$cmd" >/dev/null || die "Missing required command: $cmd"
	done
}

# The FAT boot partition of a raw image, as mtools' -i option wants it
boot_partition() {
	local start
	start=$(partx -g -o START -n 1 "$1") || return
	echo "$1@@$(( start * 512 ))"
}

# Boot QEMU's Raspberry Pi 4. Usage: run_qemu <kernel> <initramfs> <drive options>
run_qemu() {
	qemu-system-aarch64 \
		-accel tcg,thread=multi \
		-machine raspi4b \
		-cpu cortex-a72 -smp 4 \
		-m 2G \
		-kernel "$1" \
		-initrd "$2" \
		-dtb "$DTB_QEMU" \
		-append "console=ttyAMA1,115200 console=tty1 modules=loop,squashfs,sd-mod,usb-storage usbdelay=5 modloop_verify=no logo.nologo" \
		-display gtk \
		-serial stdio \
		-monitor telnet:127.0.0.1:4444,server,nowait \
		-drive "if=sd,index=0,$3" \
		-usb \
		-device usb-kbd \
		-device usb-tablet \
		-netdev "user,id=net0,hostfwd=tcp::${SSH_PORT}-:22" \
		-device usb-net,netdev=net0 \
		-rtc base=utc,clock=host
}
