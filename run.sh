#!/bin/env bash

set -euo pipefail

ARCH="aarch64"

# All created files live here, next to this script
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DATA="$SCRIPT_DIR/data"
mkdir -p "$DATA"

SSH_PORT="2221"
KERNEL="$DATA/vmlinuz-rpi"
INITRD="$DATA/initramfs-rpi"
DTB="$DATA/bcm2711-rpi-4-b.dtb"
DTB_QEMU="$DATA/bcm2711-rpi-4-b-qemu.dtb"
DISK="$DATA/alpine.$ARCH.qcow2"
SSH_KEY="$DATA/id_ed25519"   # key for logging in to the guest; its .pub goes on the boot partition

step() {
	echo "*** $*"
}

# Command line: no argument = set up and run, "clean" = delete everything in $DATA
case "${1:-}" in
	"")
		;;
	clean)
		step "Deleting contents of $DATA"
		find "$DATA" -mindepth 1 -delete
		exit 0
		;;
	*)
		echo "Usage: $0 [clean]" >&2
		exit 1
		;;
esac

# Fail early if a required tool is missing
for cmd in wget gunzip partx sfdisk truncate shopt mcopy mdir mformat qemu-img qemu-system-aarch64 dtc fdtoverlay fdtget ssh-keygen; do
	if ! command -v "$cmd" >/dev/null; then
		step "Missing required command: $cmd"
		exit 1
	fi
done

# The setup config goes onto the disk when it is built, so it must be ready by then.
# An existing disk doesn't need it.
CONFIG="$SCRIPT_DIR/alpine.cfg"
if [ ! -f "$DISK" ] && [ ! -f "$CONFIG" ]; then
	cp "$SCRIPT_DIR/alpine.default.cfg" "$CONFIG"
	step "Created $CONFIG with the default settings"
	echo "    Edit it (hostname, time zone, users, ...), then run $0 again to build the disk."
	exit 1
fi

# Scratch dir for intermediate files; removed on exit, error or Ctrl-C
WORK="$(mktemp -d)"
cleanup() {
	rm -rf "$WORK"
}
trap cleanup EXIT

# SSH key pair for the guest (setup.sh disables password login)
if [ ! -f "$SSH_KEY" ]; then
	step "Generating SSH key: $SSH_KEY"
	ssh-keygen -q -t ed25519 -N "" -C "alpine-rpi4-qemu" -f "$SSH_KEY"
fi


make_qemu_dtb() {
    step "Patching DTB for QEMU"

    cat > "$WORK/qemu-patch.dts" <<'EOF'
/dts-v1/;
/plugin/;

/ {
    fragment@0 {
        target-path = "/soc/serial@7e201000/bluetooth";
/*
 * Disable the onboard Bluetooth device to prevent its driver from
 * claiming or configuring the PL011 UART used by QEMU's serial console.
 * Keep the UART node enabled so the serial console remains available.
 */
        __overlay__ {
            status = "disabled";
        };
    };

    fragment@1 {
        target-path = "/soc/usb@7e980000";
/*
 * Enable the DWC OTG USB controller. On a real Pi 4 USB goes through
 * PCIe (VL805), which QEMU does not emulate, so this node is disabled
 * by default. QEMU's raspi4b emulates the DWC2 controller instead,
 * needed for -device usb-net (SSH), usb-kbd and usb-tablet.
 */
        __overlay__ {
            status = "okay";
        };
    };

    fragment@2 {
        target-path = "/";
/*
 * Add the upper 1 GiB of RAM. On a real Pi the firmware adds it; QEMU only
 * fills in memory@0 (first 960 MiB), so the guest would see ~0.9 GiB of -m 2G.
 * reg = <addr-hi addr-lo size> (#address-cells = 2, #size-cells = 1).
 * Not named memory@...: QEMU deletes every /memory* node when loading the
 * DTB. Linux finds RAM by device_type = "memory", whatever the node name.
 */
        __overlay__ {
            #address-cells = <2>;   /* same as the base DTB; silences dtc warnings */
            #size-cells = <1>;
            highmem@40000000 {
                device_type = "memory";
                reg = <0x0 0x40000000 0x40000000>;
            };
        };
    };

    fragment@3 {
        target-path = "/aliases";
/*
 * Swap mmc0 and mmc1 so the SD card is mmcblk0, as on a real Pi 4. Linux
 * numbers the controllers by these aliases. The real board has the card on
 * emmc2 (mmc0); QEMU puts it on mmcnr (mmc1, Wi-Fi on the real board).
 */
        __overlay__ {
            mmc0 = "/soc/mmcnr@7e300000";
            mmc1 = "/emmc2bus/mmc@7e340000";
        };
    };
};
EOF

    dtc -@ -I dts -O dtb \
        -o "$WORK/qemu-patch.dtbo" \
        "$WORK/qemu-patch.dts"

    fdtoverlay \
        -i "$DTB" \
        -o "$DTB_QEMU" \
        "$WORK/qemu-patch.dtbo"

    STATUS=$(fdtget -t s "$DTB_QEMU" /soc/serial@7e201000/bluetooth status)
    if [ "$STATUS" != "disabled" ]; then
        step "ERROR: Bluetooth node status is '$STATUS'"
        exit 1
    fi

    STATUS=$(fdtget -t s "$DTB_QEMU" /soc/usb@7e980000 status)
    if [ "$STATUS" != "okay" ]; then
        step "ERROR: USB node status is '$STATUS'"
        exit 1
    fi

    STATUS=$(fdtget -t s "$DTB_QEMU" /aliases mmc0)
    if [ "$STATUS" != "/soc/mmcnr@7e300000" ]; then
        step "ERROR: mmc0 alias is '$STATUS'"
        exit 1
    fi
}

# Download Alpine image and convert it for QEMU
if [ ! -f "$DISK" ] || [ ! -f "$KERNEL" ] || [ ! -f "$INITRD" ] || [ ! -f "$DTB" ]; then
	# Look up the latest version only here, so an existing disk boots without a network
	step "Looking up the latest Alpine version"
	LAST_ISO=$(wget -qO- "https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/$ARCH/latest-releases.yaml" | grep "iso: alpine-rpi" | cut -d':' -f2- | tr -d '[:space:]') || true
	VERSION=$(echo "$LAST_ISO" | cut -d'-' -f3)
	if [ -z "$VERSION" ]; then
		step "ERROR: cannot get the latest Alpine version, check the internet connection"
		exit 1
	fi
	IMG_NAME="alpine-rpi-$VERSION-$ARCH.img"
	IMG="$DATA/$IMG_NAME"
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
		OFFSET=$(( $(partx -g -o START -n 1 "$IMG") * 512 ))
		mcopy -n -i "$IMG@@$OFFSET" \
      ::boot/vmlinuz-rpi \
      ::boot/initramfs-rpi \
      "::$(basename "$DTB")" \
      ::overlays/disable-bt.dtbo \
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

		# # Verify that the firmware overlay exists in the boot partition.
		# if ! mdir -i "$IMG@@$OFFSET" ::overlays/disable-bt.dtbo >/dev/null 2>&1; then
		# 	step "ERROR: overlays/disable-bt.dtbo not found"
		# 	exit 1
		# fi

		# # Preserve an existing usercfg.txt, if present.
		# if ! mcopy -i "$IMG@@$OFFSET" ::usercfg.txt "$WORK/usercfg.txt" 2>/dev/null; then
		# 	: > "$WORK/usercfg.txt"
		# fi

		# # Add the directive only if it isn't already present.
		# if ! grep -qxF 'dtoverlay=disable-bt' "$WORK/usercfg.txt"; then
		# 	printf '\ndtoverlay=disable-bt\n' >> "$WORK/usercfg.txt"
		# fi

		# # Write the updated configuration back to the FAT partition.
		# mcopy -o -i "$IMG@@$OFFSET" "$WORK/usercfg.txt" ::usercfg.txt

		# Put the setup script and its config on the boot partition (mounted in the guest at /media/mmcblk0p1)
		step "Copying setup.sh and alpine.cfg to the boot partition"
		mcopy -o -i "$IMG@@$OFFSET" "$SCRIPT_DIR/setup.sh" "$CONFIG" ::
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

make_qemu_dtb

# -append "console=ttyAMA1,115200 earlycon=pl011,mmio32,0xfe201000 modules=loop,squashfs,sd-mod,usb-storage usbdelay=5 module_blacklist=hci_uart" \

step "Starting QEMU (SSH: ssh -i $SSH_KEY -p $SSH_PORT root@localhost, monitor on telnet localhost:4444)"
qemu-system-aarch64 \
  -accel tcg,thread=multi \
  -machine raspi4b \
  -cpu cortex-a72 -smp 4 \
  -m 2G \
  -kernel "$KERNEL" \
  -initrd "$INITRD" \
  -dtb "$DTB_QEMU" \
  -append "console=ttyAMA1,115200 console=tty1 modules=loop,squashfs,sd-mod,usb-storage usbdelay=5 modloop_verify=no logo.nologo" \
  -display gtk \
  -serial stdio \
  -monitor telnet:127.0.0.1:4444,server,nowait \
  -drive "file=${DISK},if=sd,index=0,format=qcow2" \
  -usb \
  -device usb-kbd \
  -device usb-tablet \
  -netdev "user,id=net0,hostfwd=tcp::${SSH_PORT}-:22" \
  -device usb-net,netdev=net0 \
  -rtc base=utc,clock=host
