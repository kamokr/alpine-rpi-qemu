# LVGL from Python on the framebuffer

The example from [lvgl.md](lvgl.md), written in Python with
[omnipython-lvgl](https://github.com/PyDevices/omnipython-lvgl), a binding that
gives Python `import lvgl as lv` with LVGL's own API (`lv_label_create(parent)`
becomes `lv.label(parent)`). It uses omnipython-lvgl 9.6.3, which is LVGL 9.6.

The binding leaves out LVGL's framebuffer and evdev drivers, so the program brings
its own, in plain Python: it maps `/dev/fb0` into memory and reads `/dev/input`.

## Build

PyPI has no wheel for Alpine (musl), so pip builds the binding from source, which
means compiling all of LVGL. On the guest (or a real Pi):

```sh
apk add python3 python3-dev build-base linux-headers
python3 -m venv ~/lvpy
~/lvpy/bin/pip install setuptools
mkdir ~/lvgl-py && cd ~/lvgl-py
~/lvpy/bin/pip download --no-deps --no-binary :all: -d . omnipython-lvgl==9.6.3
tar xzf omnipython_lvgl-9.6.3.tar.gz
cd omnipython_lvgl-9.6.3
~/lvpy/bin/python setup.py build_ext -j4
~/lvpy/bin/pip install --no-build-isolation .
cd ..
```

`build_ext -j4` compiles on all four cores. Under QEMU it still takes about 40
minutes. The last `pip install` reuses the compiled files and takes seconds. Plain
`~/lvpy/bin/pip install omnipython-lvgl` also works, but it compiles one file at a
time, so it takes several times longer.

Check it:

```sh
~/lvpy/bin/python -c "import lvgl as lv; lv.init(); lv.deinit(); print('ok')"
```

Save the program as `main.py`:

```python
import fcntl
import glob
import mmap
import os
import signal
import struct
import time

import lvgl as lv

# ioctl numbers from <linux/kd.h>
KDSETMODE, KD_TEXT, KD_GRAPHICS = 0x4B3A, 0, 1
KDGKBMODE, KDSKBMODE, K_OFF = 0x4B44, 0x4B45, 4
# From <linux/fb.h>
FBIOGET_VSCREENINFO = 0x4600

# From <linux/input.h>. An event is a timeval, type, code and value.
EVENT = struct.Struct("llHHi")
EV_KEY, EV_REL, EV_ABS = 1, 2, 3
REL_X, REL_Y, ABS_X, ABS_Y = 0, 1, 0, 1
BTN_LEFT, BTN_TOUCH = 0x110, 0x14A
KEYS = {   # Linux key code -> LVGL key, as LVGL's own evdev driver maps them
    1: lv.KEY.ESC, 14: lv.KEY.BACKSPACE, 15: lv.KEY.NEXT, 28: lv.KEY.ENTER,
    96: lv.KEY.ENTER, 102: lv.KEY.HOME, 103: lv.KEY.UP, 105: lv.KEY.LEFT,
    106: lv.KEY.RIGHT, 107: lv.KEY.END, 108: lv.KEY.DOWN, 111: lv.KEY.DEL,
}

running = True   # also cleared by Ctrl-C
count = 0


def stop(*_):
    global running
    running = False   # leave the main loop, so console_on() still runs


# The text console on the screen shares the framebuffer: it would draw its cursor,
# kernel messages and typed keys over the app. Switch it to graphics mode (it stops
# drawing) and turn off its keyboard (the program still reads keys from /dev/input).
def console_off():
    tty = open("/dev/tty0", "wb")   # the console currently on screen
    old = bytearray(4)
    fcntl.ioctl(tty, KDGKBMODE, old)
    fcntl.ioctl(tty, KDSKBMODE, K_OFF)
    fcntl.ioctl(tty, KDSETMODE, KD_GRAPHICS)
    return tty, struct.unpack("i", old)[0]


def console_on(tty, old_kb_mode):
    fcntl.ioctl(tty, KDSETMODE, KD_TEXT)   # the console redraws its text
    fcntl.ioctl(tty, KDSKBMODE, old_kb_mode)
    tty.close()


# The binding has no framebuffer driver, so this is one. LVGL draws into a buffer
# the size of the screen, and each flush copies the rows that changed into
# /dev/fb0, mapped into memory.
def open_framebuffer():
    with open("/sys/class/graphics/fb0/stride") as f:
        stride = int(f.read())   # bytes per line
    with open("/dev/fb0", "r+b") as f:
        # struct fb_var_screeninfo: resolution, bits per pixel, then where red,
        # green and blue sit in a pixel
        info = bytearray(160)
        fcntl.ioctl(f, FBIOGET_VSCREENINFO, info)
        width, height = struct.unpack_from("II", info, 0)
        bpp, red, blue = (struct.unpack_from("I", info, o)[0] for o in (24, 32, 56))
        fb = mmap.mmap(f.fileno(), stride * height)

    # LVGL writes red above blue. QEMU's Pi framebuffer is the other way round
    # (BGR), so there each flush swaps the two bytes in every pixel.
    swap = red < blue
    if bpp != 32 and (bpp != 16 or swap):
        raise SystemExit(f"/dev/fb0 is {bpp}-bit {'BGR' if swap else 'RGB'}: "
                         "only 32-bit, or 16-bit RGB, works")
    size = bpp // 8
    buf = bytearray(stride * height)

    def flush(disp, area, px):
        left, width = area.x1 * size, (area.x2 - area.x1 + 1) * size
        for y in range(area.y1, area.y2 + 1):
            start = y * stride + left
            row = buf[start:start + width]
            if swap:
                row[0::4], row[2::4] = row[2::4], row[0::4]
            fb[start:start + width] = row
        disp.flush_ready()

    disp = lv.display_create(width, height)
    disp.set_color_format(lv.COLOR_FORMAT.XRGB8888 if bpp == 32 else lv.COLOR_FORMAT.RGB565)
    # DIRECT: buf holds the whole screen, and LVGL redraws only what changed
    disp.set_buffers_with_stride(buf, None, len(buf), stride, lv.DISPLAY_RENDER_MODE.DIRECT)
    disp.set_flush_cb(flush)
    return disp, buf, fb


# The binding has no evdev driver either. This one reads every device in
# /dev/input into one pointer (mouse or touchscreen) and one keypad.
class Input:
    def __init__(self, width, height):
        self.width, self.height = width, height
        self.x, self.y, self.pressed = width // 2, height // 2, False
        self.keys = []   # (LVGL key, pressed) not yet passed to LVGL
        self.devices = {}   # path -> (file, {axis: (min, max)})

        self.pointer = lv.indev_create()
        self.pointer.set_type(lv.INDEV_TYPE.POINTER)
        self.pointer.set_read_cb(self.read_pointer)

        self.keypad = lv.indev_create()
        self.keypad.set_type(lv.INDEV_TYPE.KEYPAD)
        self.keypad.set_read_cb(self.read_keypad)
        # Keys go to the focused button: Tab moves focus, Enter presses
        self.keypad.set_group(lv.group_get_default())

        # LVGL draws no pointer itself: use a small red dot, shown once there is a mouse
        self.cursor = lv.obj(lv.layer_sys())
        self.cursor.remove_flag(lv.obj.FLAG.CLICKABLE)
        self.cursor.set_size(12, 12)
        self.cursor.set_style_radius(lv.RADIUS_CIRCLE, 0)
        self.cursor.set_style_bg_color(lv.palette_main(lv.PALETTE.RED), 0)
        self.cursor.set_style_border_width(0, 0)
        self.cursor.add_flag(lv.obj.FLAG.HIDDEN)
        self.pointer.set_cursor(self.cursor)

        self.scan()
        lv.timer_create(lambda t: self.scan(), 2000, None)   # devices plugged in later

    def scan(self):
        for path in glob.glob("/dev/input/event*"):
            if path in self.devices:
                continue
            try:
                f = open(path, "rb", buffering=0)
            except OSError:
                continue
            os.set_blocking(f.fileno(), False)
            self.devices[path] = (f, {a: self.abs_range(f, a) for a in (ABS_X, ABS_Y)})

    @staticmethod
    def abs_range(f, axis):
        # EVIOCGABS(axis) fills struct input_absinfo: value, minimum, maximum, ...
        info = bytearray(24)
        try:
            fcntl.ioctl(f, 0x80184540 + axis, info)
        except OSError:
            return None
        _, lo, hi = struct.unpack_from("iii", info)
        return (lo, hi) if hi > lo else None

    def poll(self):
        for path, (f, ranges) in list(self.devices.items()):
            try:
                data = f.read(EVENT.size * 64)
            except OSError:   # unplugged
                f.close()
                del self.devices[path]
                continue
            for _, _, kind, code, value in EVENT.iter_unpack(data or b""):
                self.handle(kind, code, value, ranges)

    def handle(self, kind, code, value, ranges):
        if kind == EV_REL and code in (REL_X, REL_Y):
            if code == REL_X:
                self.x = min(max(self.x + value, 0), self.width - 1)
            else:
                self.y = min(max(self.y + value, 0), self.height - 1)
            self.cursor.remove_flag(lv.obj.FLAG.HIDDEN)
        elif kind == EV_ABS and code in (ABS_X, ABS_Y) and ranges.get(code):
            lo, hi = ranges[code]
            size = self.width if code == ABS_X else self.height
            pos = (value - lo) * (size - 1) // (hi - lo)
            if code == ABS_X:
                self.x = pos
            else:
                self.y = pos
            self.cursor.remove_flag(lv.obj.FLAG.HIDDEN)
        elif kind == EV_KEY and code in (BTN_LEFT, BTN_TOUCH):
            self.pressed = value != 0
        elif kind == EV_KEY and code in KEYS and value in (0, 1):   # not repeats
            self.keys.append((KEYS[code], value == 1))

    def read_pointer(self, indev, data):
        data.point.x, data.point.y = self.x, self.y
        data.state = lv.INDEV_STATE.PRESSED if self.pressed else lv.INDEV_STATE.RELEASED

    def read_keypad(self, indev, data):
        if self.keys:
            key, pressed = self.keys.pop(0)
            data.key = key
            data.state = lv.INDEV_STATE.PRESSED if pressed else lv.INDEV_STATE.RELEASED
            data.continue_reading = bool(self.keys)
        else:
            data.state = lv.INDEV_STATE.RELEASED


def update_clock(timer=None):
    clock_label.set_text(time.strftime("%H:%M:%S"))


def on_press(e):
    global count
    count += 1
    info_label.set_text(f"Button pressed {count} times")


def on_key(e):
    if e.get_key() == lv.KEY.ESC:
        stop()


def add_button(parent, text, cb):
    btn = lv.button(parent)   # also joins the default group
    btn.set_size(220, 70)
    btn.add_event_cb(cb, lv.EVENT.CLICKED, None)
    btn.add_event_cb(on_key, lv.EVENT.KEY, None)

    label = lv.label(btn)
    label.set_text(text)
    label.set_style_text_font(lv.font_montserrat_24, 0)
    label.center()


signal.signal(signal.SIGINT, stop)
signal.signal(signal.SIGTERM, stop)
tty, old_kb_mode = console_off()

try:
    lv.init()
    disp, buf, fb = open_framebuffer()
    lv.group_create().set_default()

    scr = lv.screen_active()

    clock_label = lv.label(scr)
    clock_label.set_style_text_font(lv.font_montserrat_40, 0)
    clock_label.align(lv.ALIGN.CENTER, 0, -80)

    info_label = lv.label(scr)
    info_label.set_style_text_font(lv.font_montserrat_24, 0)
    info_label.set_text("Button pressed 0 times")
    info_label.align(lv.ALIGN.CENTER, 0, 0)

    # Invisible container that lays the two buttons out in a row
    row = lv.obj(scr)
    row.remove_style_all()
    row.set_size(lv.SIZE_CONTENT, lv.SIZE_CONTENT)
    row.set_flex_flow(lv.FLEX_FLOW.ROW)
    row.set_style_pad_column(40, 0)
    row.set_style_pad_all(12, 0)   # room for the focus outline, drawn outside the buttons
    row.align(lv.ALIGN.BOTTOM_MID, 0, -40)
    add_button(row, "Press me", on_press)
    add_button(row, "Quit", lambda e: stop())

    update_clock()
    lv.timer_create(update_clock, 1000, None)

    inputs = Input(disp.get_horizontal_resolution(), disp.get_vertical_resolution())

    last = time.monotonic_ns() // 1_000_000
    while running:
        now = time.monotonic_ns() // 1_000_000
        lv.tick_inc(now - last)   # LVGL keeps time only from what it is told
        last = now
        inputs.poll()
        ms = lv.timer_handler()   # time until LVGL next needs to run
        time.sleep(min(ms, 20) / 1000)
finally:
    console_on(tty, old_kb_mode)
```

Differences from the C version:

- The binding has no 48-pixel font, so the clock uses the 40-pixel one.
- LVGL draws into a buffer in memory, and each flush copies the rows that changed
  to `/dev/fb0`. QEMU's framebuffer stores pixels as BGR, so the copy also swaps
  red and blue. LVGL's C driver does the same.
- LVGL gets its time from `lv.tick_inc()` in the main loop.
- Input devices are looked for every 2 seconds, so a mouse plugged in later works.

## Run

```sh
~/lvpy/bin/python main.py
```

- Click the buttons with the mouse, or use the keyboard: Tab moves between buttons,
  Enter presses the focused one, Esc quits.
- In QEMU the mouse is `-device usb-tablet`, which `run.sh` adds: the pointer
  follows your real mouse in the QEMU window.
- While the demo runs, the text console on the screen is paused: it draws nothing
  and ignores the keyboard. It comes back when the demo exits, including on Ctrl-C.
  Run the demo over SSH or the serial console, so you can still stop it if needed.
- If the demo is killed with `kill -9` or crashes, the console stays paused, with a
  frozen picture and a dead keyboard. Start the demo again and quit it normally
  to bring the console back.

## Keeping it

In diskless mode the home directory is in RAM and is lost on reboot. The binding is
one file, so keep it and the program on the SD card, and keep Python installed
(`setup.sh` set up a package cache on the SD card):

```sh
mount -o remount,rw /media/mmcblk1p1
mkdir -p /media/mmcblk1p1/lvgl-py
cp ~/lvpy/lib/python3*/site-packages/lvgl.*.so main.py /media/mmcblk1p1/lvgl-py/
mount -o remount,ro /media/mmcblk1p1
apk del python3-dev build-base linux-headers
lbu commit -d
```

After a reboot, run it with the system Python:

```sh
PYTHONPATH=/media/mmcblk1p1/lvgl-py python3 /media/mmcblk1p1/lvgl-py/main.py
```
