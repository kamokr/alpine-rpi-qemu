Yes, you don't need it. `setup-alpine` only runs a series of `setup-*` helper scripts in order, and your script calls the ones you need:

| setup-alpine step | your setup.sh |
|---|---|
| network interfaces, DNS | written by hand ✔ |
| NTP | `setup-ntp` ✔ |
| package repositories | `setup-apkrepos` ✔ |
| SSH server | openssh + key-only config ✔ |
| where settings are saved, package cache | `setup-lbu`, `setup-apkcache` ✔ |
| install to disk | not needed: you run diskless and save settings with `lbu` ✔ |

These steps are still missing, so the defaults stay in place:
- **Root password**: root has no password, so anyone at the HDMI or serial console can log in. SSH is safe because it only accepts your key. Add `passwd root` (interactive) or `echo 'root:…' | chpasswd` if that matters to you.
- **Hostname** stays `localhost`: add `setup-hostname -n rpi4 && rc-service hostname restart`.
- **Timezone** stays UTC: add `setup-timezone -z Europe/Warsaw`, or another zone.
- **Keyboard layout** stays US: add `setup-keymap pl pl`, only if you need another layout on the HDMI console.

There's also a likely problem with the `eth0` block you just added, which you should check. In QEMU there's no `eth0`, so bringing it up fails, and that may mark the whole `networking` service as failed. `sshd` needs the network, so it wouldn't start at boot. After the next boot, run `rc-status boot` and check whether `networking` shows as failed.