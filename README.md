# alpine-rpi-qemu

Build a bootable SD card image of Alpine Linux for the Raspberry Pi, already configured
and ready to write to a card. The system is set up and tested in QEMU, so you don't need
a Raspberry Pi until the image is done.

1. `run.sh` downloads the official Alpine Raspberry Pi image, prepares it for QEMU's
   emulated Raspberry Pi 4 (`raspi4b`) and boots it.
2. `lib/setup.sh`, run once inside the guest, configures networking, NTP, package
   repositories, key-only SSH and more, using the settings in `config/alpine.cfg`. It saves
   everything to the emulated SD card with `lbu`.
3. `make-image.sh` turns the result into an
   [image for a real SD card](#sd-card-image-for-a-real-pi-4).

The system is diskless: it runs from RAM and loads its saved configuration from the SD
card at boot.

Currently supported: Raspberry Pi 4 (aarch64). The image also boots on a Raspberry Pi 3 B+.
Other models are planned.

## Files

| Path | Contents |
|---|---|
| `run.sh`, `make-image.sh`, `ssh.sh` | the commands you run on the host |
| `config/` | settings (`alpine.cfg` for the system, `usercfg.txt` for the Pi's firmware) and the SSH key pair |
| `lib/` | `setup.sh`, which is copied to the SD card and runs on the Pi; code shared by the scripts; the device tree patch for QEMU |
| `docs/` | guides for GUI apps |
| `reference/` | third-party files, for reference only |
| `build/` | downloads, the QEMU disk and the SD card image; everything here can be rebuilt |

## Requirements

A Linux host (tested on Debian 13 under WSL2) with:

```sh
sudo apt install wget gzip util-linux mtools qemu-utils qemu-system-arm \
                 device-tree-compiler openssh-client
```

`run.sh` checks for every tool it needs before it starts. QEMU opens a GTK window
for the emulated HDMI screen.

## Quick start

1. Create the config file, `config/alpine.cfg`:

   ```sh
   ./run.sh
   ```

   If there is no `alpine.cfg` yet, `run.sh` creates it with the default settings and
   exits. Edit it to choose the hostname, time zone, users and so on
   (see [below](#configuration-configalpinecfg)). The defaults work as they are.

2. Build the disk and boot the guest:

   ```sh
   ./run.sh
   ```

   This run downloads the image (into `build/`), builds the disk and generates an
   SSH key pair. Later runs boot the existing disk.

3. Log in as `root` (no password) on the QEMU window or in the terminal running
   `run.sh` (serial console), then run the setup script from the boot partition:

   ```sh
   sh /media/mmcblk0p1/setup.sh
   ```

4. From the host, connect over SSH:

   ```sh
   ./ssh.sh
   # or: ssh -i config/id_ed25519 -p 2221 root@localhost
   ```

5. Build the SD card image. In the guest, save any later changes and shut down:

   ```sh
   lbu commit -d
   poweroff
   ```

   Then, on the host:

   ```sh
   ./make-image.sh            # writes build/sdcard.img
   ```

   See [below](#sd-card-image-for-a-real-pi-4) for how to check the image and write it
   to a card.

To start over, delete everything in `build/` (`config/`, with your settings and SSH key, is kept) and run it again:

```sh
./run.sh clean
./run.sh
```

## What `run.sh` does

`run.sh` builds the emulated SD card if there isn't one yet, then boots it in QEMU. It
needs no root, and keeps everything it creates in `build/`, except `config/alpine.cfg` and
the SSH key pair.

### Building the disk

This happens on the first run, and again after `./run.sh clean`:

1. If `config/alpine.cfg` is missing, creates it with the default settings and exits, so you can
   edit it first.
2. Generates an SSH key pair, `config/id_ed25519`, for logging in to the guest, if there
   isn't one yet.
3. Downloads the latest stable Alpine image for the Raspberry Pi.
4. Copies the kernel, initramfs and Pi 4 device tree out of the image. QEMU can't run the
   Pi's firmware, so it loads these files directly.
5. Grows the image to 2 GiB, because QEMU needs an SD card size that is a power of two:

   | Partition | Size | Contents |
   |---|---|---|
   | `mmcblk0p1` | 1 GiB, FAT32 | boot files, saved configuration, package cache |
   | `mmcblk0p2` | 1 GiB | storage, formatted as f2fs by `setup.sh` |

6. Copies `lib/setup.sh`, `config/alpine.cfg` and the public SSH key (as `authorized_keys`) to the
   boot partition.
7. Converts the image to `build/alpine.aarch64.qcow2`, the disk that QEMU uses.

### Booting it

Every run starts QEMU with 4 cores, 2 GiB of RAM and a USB keyboard, mouse and network
adapter. See [Connecting](#connecting) for the ways to reach the guest.

QEMU's Raspberry Pi 4 differs from the real board, so `run.sh` first makes a patched copy
of the device tree. Only QEMU uses it; the SD card keeps the original.

| Change | Reason |
|---|---|
| Bluetooth off | its driver would take over the serial port used for the console |
| DWC2 USB controller on | the real board's USB is on PCIe, which QEMU doesn't emulate |
| upper 1 GiB of RAM added | QEMU leaves it out, so the guest would see only about 0.9 GiB |
| `mmc0` and `mmc1` swapped | makes the SD card `mmcblk0`, as on a real Pi 4; QEMU attaches it to a different controller |

Only building the disk needs an internet connection; an existing disk boots without one.
`run.sh` never upgrades an existing disk: to get a newer Alpine release, rebuild it.

## What `setup.sh` does

`setup.sh` configures the running system from `alpine.cfg`, without asking anything, and
saves the result to the SD card. It goes through these steps in order:

| Step | Options in `alpine.cfg` | Default |
|---|---|---|
| Hostname | `HOSTNAMEOPTS` | not changed (`localhost`) |
| Login message | `MOTDOPTS` | not changed (Alpine's `/etc/motd`) |
| Network | `INTERFACESOPTS`, `WIFIOPTS`, `DNSOPTS` | `eth0` with DHCP for a real Pi; `usb0` with static `10.0.2.15` and DNS `10.0.2.3` for QEMU ([why](#notes-and-limitations)) |
| Proxy | `PROXYOPTS` | none |
| Clock | `NTPOPTS` | sync now, then BusyBox `ntpd` at boot (the Pi has no clock battery) |
| Config storage | `LBUOPTS` | boot partition (`mmcblk0p1`) |
| Package repositories | `APKREPOSOPTS` | first mirror, main and community |
| Package cache | `APKCACHEOPTS` | on the boot partition, so the Pi can boot without a network |
| Keyboard, time zone, device manager | `KEYMAPOPTS`, `TIMEZONEOPTS`, `DEVDOPTS` | not changed (US, UTC, `mdev`) |
| Extra packages | `PACKAGESOPTS` | `nano` |
| User | `USEROPTS`, `USERSSHKEY` | none, only `root` |
| SSH | `SSHDOPTS`, `ROOTSSHKEY`, `SSHKEYONLY` | OpenSSH, login with `config/id_ed25519` only, passwords disabled |
| Storage | `STORAGEOPTS` | `mmcblk0p2`, mounted at `/mnt/storage0` at boot; formatted as f2fs if it has no filesystem yet |
| Save | | `lbu commit -d` |

It stops at the first serious error, before saving anything. You can run it again after
fixing the problem or changing the config: an existing user or storage filesystem is kept.

The root filesystem lives in RAM, so anything you change later is lost at reboot unless
you run `lbu commit -d`. `lbu` saves `/etc`, root's SSH key and the extra user's home
directory; add other paths with `lbu include <path>`.

**`setup.sh` doesn't set a root password**, so anyone at the screen or serial console can
log in. To set one, run `passwd root`, then `lbu commit -d`.

### Configuration: `config/alpine.cfg`

Edit `config/alpine.cfg` before building the disk: `run.sh` copies it to the boot partition, next
to `setup.sh`. If it is missing, `run.sh` creates it from `config/alpine.default.cfg`. Git ignores
it, so your settings stay out of the repository. To use another file, pass it as an
argument: `sh setup.sh <config file>`.

The format is that of a `setup-alpine` answer file, and the comments in it describe every
option. The differences are:

- An option that is `none`, empty or missing is skipped; `setup-alpine` would ask.
  Only `MOTDOPTS` differs: if it is empty, the login message is removed.
- `SSHKEYONLY`, `MOTDOPTS`, `PACKAGESOPTS` and `STORAGEOPTS` are additions.
- `ROOTSSHKEY` can also be a file.
- `DISKOPTS` must be `none`, because `setup.sh` sets up diskless systems only.

## Connecting

| What | Where |
|---|---|
| Screen, keyboard and mouse | QEMU GTK window |
| Serial console | the terminal running `run.sh` |
| SSH | `localhost:2221`, key `config/id_ed25519` |
| QEMU monitor | `telnet localhost 4444` |

## SD card image for a real Pi 4

`make-image.sh` turns the QEMU disk, with everything saved by `lbu`, into an image for
a real SD card. Save and shut down the guest first (`lbu commit -d`, then `poweroff`):

```sh
./make-image.sh            # writes build/sdcard.img
sudo dd if=build/sdcard.img of=/dev/sdX bs=4M conv=fsync status=progress   # erases sdX
```

To check the image in QEMU before writing it, run `./run.sh image` (not while the
QEMU disk is running: both use the same ports). `./ssh.sh` connects to it as usual. To
check another file, add its name: `./run.sh image <file>`.

**Changes made under `./run.sh image` are lost when QEMU exits, even after
`lbu commit -d`**: the image is attached as a temporary snapshot. To change the image,
boot the QEMU disk with `./run.sh`, make the change there and rebuild the image. For
example, to set the hostname, in the guest:

```sh
echo mypi > /etc/hostname
hostname -F /etc/hostname   # apply now; lbu names its file after the current hostname
lbu commit -d               # -d also removes the file saved under the old name
poweroff
```

Then run `./make-image.sh` on the host. On a real Pi, `lbu commit -d` writes straight to
the SD card.

The script also adapts the image to real hardware; the QEMU disk is not changed:

- It removes `quiet` from `cmdline.txt`, so kernel messages show on the screen at boot.
- It removes the login on QEMU's serial console (`ttyAMA1`) from the saved
  `/etc/inittab`. On a real Pi that port belongs to Bluetooth, and the login would
  only print `can't open /dev/ttyAMA1`.
- It copies `config/usercfg.txt`, if it exists, to the boot partition.

### Display resolution: `config/usercfg.txt`

Put your own [firmware settings](https://www.raspberrypi.com/documentation/computers/config_txt.html)
in `config/usercfg.txt` (git ignores it). The most likely use is a small HDMI LCD that comes up
in 640x480 because the firmware finds no usable mode in what the display reports. For a
1024x600 panel:

```
hdmi_group=2
hdmi_mode=87
hdmi_cvt=1024 600 60 6 0 0 0
```

To change it on a card already in use, edit the file on its boot partition and reboot.

### Notes

The script needs `python3`, but not root. The image contains the guest's SSH host keys,
so don't publish it.

## GUI apps on the framebuffer

Each guide builds the same small example app, which draws straight to the screen without
X11 or Wayland:

| Guide | Toolkit |
|---|---|
| [docs/qt5.md](docs/qt5.md) | PyQt5 |
| [docs/lvgl.md](docs/lvgl.md) | LVGL in C |
| [docs/lvgl-python.md](docs/lvgl-python.md) | LVGL from Python |
| [docs/avalonia.md](docs/avalonia.md) | Avalonia (C#) |

## Notes and limitations

- Emulation is slow: everything runs on QEMU's software CPU (TCG).
- QEMU emulates no GPU, so graphics go through the plain framebuffer (`/dev/fb0`).
  See [GUI apps](#gui-apps-on-the-framebuffer) for what works on it.
- QEMU's `raspi4b` supports at most 2 GiB of RAM.
- The guest uses a static address because its USB network device gets a random MAC
  on every boot. With DHCP, a reboot inside the guest would get a new address, and
  QEMU's SSH port forward (fixed to `10.0.2.15`) would stop working.
- On a real Pi the wired port `eth0` gets its address by DHCP. The `usb0` settings
  are only used in QEMU, and the fixed DNS server `10.0.2.3` is replaced when DHCP
  on `eth0` supplies one.
- `setup.sh` and `alpine.cfg` are copied to the disk only when the disk is built. After
  editing them, run `./run.sh clean` or copy the new versions into the guest yourself.
- `config/id_ed25519` is the SSH private key, the only one your Pi accepts. Back it up, and
  keep it out of the repository (git ignores it). `./run.sh clean` doesn't delete it.