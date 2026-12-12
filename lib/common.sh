# Shared by run.sh and make-image.sh, which source it.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="$SCRIPT_DIR/build"            # everything that can be rebuilt
DISK="$BUILD/alpine.aarch64.qcow2"   # the disk run.sh builds and boots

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
