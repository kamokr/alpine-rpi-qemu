#!/usr/bin/env bash
# Build a raw SD card image for a real Raspberry Pi 4 from the QEMU disk.
# Usage: ./make-image.sh [output.img]     (default: data/sdcard.img)
# Needs no root. The QEMU disk is only read; shut the guest down first.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DATA="$SCRIPT_DIR/data"
DISK="$DATA/alpine.aarch64.qcow2"
USERCFG="$SCRIPT_DIR/usercfg.txt"   # optional, goes on the boot partition

step() {
	echo "*** $*"
}

die() {
	echo "ERROR: $*" >&2
	exit 1
}

case "${1:-}" in
	-*)
		echo "Usage: $0 [output.img]" >&2
		exit 1
		;;
esac
OUT="${1:-$DATA/sdcard.img}"

for cmd in qemu-img partx mcopy mdir python3; do
	command -v "$cmd" >/dev/null || die "Missing required command: $cmd"
done
[ -f "$DISK" ] || die "$DISK not found, run ./run.sh first"
if [ -e "$OUT" ]; then
	[ -f "$OUT" ] || die "$OUT is not a regular file (write the image to a card with dd afterwards)"
	[ ! "$OUT" -ef "$DISK" ] || die "output is the QEMU disk itself"
fi

# Build in .part first so an interrupted run never leaves a broken image
PART="$OUT.part"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK" "$PART"' EXIT
umask 077   # the image contains the guest's SSH host keys

# QEMU locks the disk while the guest runs; a copy taken then could be corrupt
if ! qemu-img info "$DISK" >/dev/null 2>"$WORK/err"; then
	cat "$WORK/err" >&2
	die "cannot open the disk. If the guest is running: 'lbu commit -d', then 'poweroff'"
fi

step "Converting $DISK to a raw image"
qemu-img convert -p -f qcow2 -O raw "$DISK" "$PART"

FAT="$PART@@$(( $(partx -g -o START -n 1 "$PART") * 512 ))"

# Only for disks made before run.sh named the SD card mmcblk0 (it was mmcblk1):
# rename it in setup.sh and in the config saved by lbu (fstab, lbu.conf, apk
# repositories and cache link). Newer disks have nothing to rename.
step "Renaming any old mmcblk1 to mmcblk0 in the saved config"
mcopy -n -m -i "$FAT" ::setup.sh "$WORK/setup.sh"
sed -i 's/mmcblk1/mmcblk0/g' "$WORK/setup.sh"
mcopy -o -m -i "$FAT" "$WORK/setup.sh" ::setup.sh

# Show the kernel and initramfs messages at boot. QEMU doesn't read cmdline.txt.
step "Removing 'quiet' from cmdline.txt"
mcopy -n -m -i "$FAT" ::cmdline.txt "$WORK/cmdline.txt"
sed -i -E 's/(^| )quiet( |$)/\1/' "$WORK/cmdline.txt"
mcopy -o -m -i "$FAT" "$WORK/cmdline.txt" ::cmdline.txt

# Optional firmware settings, such as the mode of a display that isn't detected
if [ -f "$USERCFG" ]; then
	step "Copying usercfg.txt"
	mcopy -o -i "$FAT" "$USERCFG" ::usercfg.txt
fi

# In the saved config, also remove the login on QEMU's serial console: Alpine's
# initramfs adds it to inittab for console=ttyAMA1, and lbu saves it. On a real Pi
# Bluetooth uses that port, so getty would fail again and again. If the Pi's own
# cmdline.txt has a serial console, the initramfs adds the login for it.
step "Cleaning up the saved config for a real Pi"
mdir -b -i "$FAT" ::/ | tr -d '\r' | grep '\.apkovl\.tar\.gz$' > "$WORK/overlays" || true
if [ ! -s "$WORK/overlays" ]; then
	step "WARNING: no saved config (setup.sh not run, or no 'lbu commit'); run setup.sh on the Pi"
fi
while read -r ovl; do
	mcopy -n -m -i "$FAT" "$ovl" "$WORK/in.tar.gz" </dev/null
	# Edit the archive directly: unpacking without root would lose file owners
	python3 -I - "$WORK/in.tar.gz" "$WORK/out.tar.gz" <<'EOF'
import io, re, sys, tarfile

OLD, NEW = "mmcblk1", "mmcblk0"
INITTAB_GETTY = re.compile(rb"^(?:# enable login on alternative console\n)?ttyAMA1:.*\n?", re.M)
with tarfile.open(sys.argv[1]) as src, tarfile.open(sys.argv[2], "w:gz", format=src.format) as dst:
    for m in src:
        if m.issym() and OLD in m.linkname:
            print(f"    {m.name} (link)")
            m.linkname = m.linkname.replace(OLD, NEW)
            m.pax_headers.pop("linkpath", None)
        if not m.isreg():
            dst.addfile(m)
            continue
        data = src.extractfile(m).read()
        if m.name == "etc/inittab":
            new = INITTAB_GETTY.sub(b"", data)
            if new != data:
                print(f"    {m.name} (serial login)")
                data = new
                m.size = len(data)
        if OLD.encode() in data and b"\0" not in data:
            print(f"    {m.name}")
            data = data.replace(OLD.encode(), NEW.encode())
            m.size = len(data)
        dst.addfile(m, io.BytesIO(data))
EOF
	mcopy -o -i "$FAT" "$WORK/out.tar.gz" "$ovl" </dev/null
	rm -f "$WORK/in.tar.gz" "$WORK/out.tar.gz"
done < "$WORK/overlays"

mv "$PART" "$OUT"

step "Done: $OUT"
cat <<EOF
Write it to an SD card of 4 GB or more (this ERASES the card; find it with lsblk):
  sudo dd if="$OUT" of=/dev/sdX bs=4M conv=fsync status=progress
The image contains SSH host keys: don't publish it.
EOF
