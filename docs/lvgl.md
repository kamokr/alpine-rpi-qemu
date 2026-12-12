# LVGL on the framebuffer

[LVGL](https://lvgl.io) is a small C GUI library. It draws straight to `/dev/fb0` and
reads the mouse, touchscreen and keyboard from `/dev/input` (evdev), with no X11,
Wayland or GPU needed. That makes it much lighter than Qt, and it works on QEMU's
emulated Pi 4, which has only a plain framebuffer.

This example matches the one in [qt5.md](qt5.md): a clock, a counter button and a
Quit button. It uses LVGL 9.6.0. [lvgl-python.md](lvgl-python.md) has the same
example in Python.

## Build

On the guest (or a real Pi):

```sh
apk add build-base git linux-headers
mkdir ~/lvgl-demo && cd ~/lvgl-demo
git clone --depth 1 --branch v9.6.0 https://github.com/lvgl/lvgl.git
```

Make `lv_conf.h` from LVGL's template. This turns on the framebuffer and evdev
drivers and two larger fonts, makes LVGL use the C library's `malloc` (its own
default pool is only 64 KB, too small for a framebuffer's drawing buffer), and turns
on warning and error messages:

```sh
sed -e 's|^#if 0 /\* Set this to "1" to enable content \*/|#if 1|' \
    -e 's|^#define LV_USE_STDLIB_MALLOC .*|#define LV_USE_STDLIB_MALLOC LV_STDLIB_CLIB|' \
    -e 's|^#define LV_USE_LOG 0|#define LV_USE_LOG 1|' \
    -e 's|^#define LV_LOG_PRINTF 0|#define LV_LOG_PRINTF 1|' \
    -e 's|^#define LV_USE_LINUX_FBDEV 0|#define LV_USE_LINUX_FBDEV 1|' \
    -e 's|^#define LV_USE_EVDEV 0|#define LV_USE_EVDEV 1|' \
    -e 's|^#define LV_FONT_MONTSERRAT_24 0|#define LV_FONT_MONTSERRAT_24 1|' \
    -e 's|^#define LV_FONT_MONTSERRAT_48 0|#define LV_FONT_MONTSERRAT_48 1|' \
    lvgl/lv_conf_template.h > lv_conf.h
```

Save the program as `main.c`:

```c
#include <fcntl.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>
#include <linux/kd.h>
#include "lvgl/lvgl.h"

static volatile sig_atomic_t running = true;   /* also cleared by Ctrl-C */
static int tty_fd = -1;
static int old_kb_mode;
static lv_obj_t *clock_label;
static lv_obj_t *info_label;
static int count;

/* The text console on the screen shares the framebuffer: it would draw its cursor,
 * kernel messages and typed keys over the app. Switch it to graphics mode (it stops
 * drawing) and turn off its keyboard (LVGL still reads keys from /dev/input). */
static void console_off(void)
{
    tty_fd = open("/dev/tty0", O_RDWR);   /* the console currently on screen */
    if (tty_fd < 0) {
        perror("open /dev/tty0");
        return;
    }
    ioctl(tty_fd, KDGKBMODE, &old_kb_mode);
    ioctl(tty_fd, KDSKBMODE, K_OFF);
    ioctl(tty_fd, KDSETMODE, KD_GRAPHICS);
}

static void console_on(void)
{
    if (tty_fd < 0)
        return;
    ioctl(tty_fd, KDSETMODE, KD_TEXT);     /* the console redraws its text */
    ioctl(tty_fd, KDSKBMODE, old_kb_mode);
    close(tty_fd);
}

static void on_signal(int sig)
{
    (void)sig;
    running = false;   /* leave the main loop, so console_on() still runs */
}

static void clock_cb(lv_timer_t *t)
{
    (void)t;
    char buf[16];
    time_t now = time(NULL);
    strftime(buf, sizeof buf, "%H:%M:%S", localtime(&now));
    lv_label_set_text(clock_label, buf);
}

static void press_cb(lv_event_t *e)
{
    (void)e;
    lv_label_set_text_fmt(info_label, "Button pressed %d times", ++count);
}

static void quit_cb(lv_event_t *e)
{
    (void)e;
    running = false;
}

static void key_cb(lv_event_t *e)
{
    if (lv_event_get_key(e) == LV_KEY_ESC)
        running = false;
}

/* Called for each input device in /dev/input, including ones plugged in later */
static void discovery_cb(lv_indev_t *indev, lv_evdev_type_t type, void *user_data)
{
    (void)user_data;
    if (type == LV_EVDEV_TYPE_KEY) {
        /* Keys go to the focused button: Tab moves focus, Enter presses */
        lv_indev_set_group(indev, lv_group_get_default());
    } else {
        /* Mouse or touchscreen. LVGL draws no pointer itself: use a small red dot */
        lv_obj_t *cursor = lv_obj_create(lv_layer_sys());
        lv_obj_remove_flag(cursor, LV_OBJ_FLAG_CLICKABLE);
        lv_obj_set_size(cursor, 12, 12);
        lv_obj_set_style_radius(cursor, LV_RADIUS_CIRCLE, 0);
        lv_obj_set_style_bg_color(cursor, lv_palette_main(LV_PALETTE_RED), 0);
        lv_obj_set_style_border_width(cursor, 0, 0);
        lv_indev_set_cursor(indev, cursor);
    }
}

static void add_button(lv_obj_t *parent, const char *text, lv_event_cb_t cb)
{
    lv_obj_t *btn = lv_button_create(parent);   /* also joins the default group */
    lv_obj_set_size(btn, 220, 70);
    lv_obj_add_event_cb(btn, cb, LV_EVENT_CLICKED, NULL);
    lv_obj_add_event_cb(btn, key_cb, LV_EVENT_KEY, NULL);

    lv_obj_t *label = lv_label_create(btn);
    lv_label_set_text(label, text);
    lv_obj_set_style_text_font(label, &lv_font_montserrat_24, 0);
    lv_obj_center(label);
}

int main(void)
{
    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);
    console_off();

    lv_init();

    /* Resolution and pixel format are read from the framebuffer */
    lv_display_t *disp = lv_linux_fbdev_create();
    if (lv_linux_fbdev_set_file(disp, "/dev/fb0") != LV_RESULT_OK) {
        fprintf(stderr, "Cannot use /dev/fb0 (see the messages above)\n");
        console_on();
        return 1;
    }

    lv_group_set_default(lv_group_create());

    lv_obj_t *scr = lv_screen_active();

    clock_label = lv_label_create(scr);
    lv_obj_set_style_text_font(clock_label, &lv_font_montserrat_48, 0);
    lv_obj_align(clock_label, LV_ALIGN_CENTER, 0, -80);

    info_label = lv_label_create(scr);
    lv_obj_set_style_text_font(info_label, &lv_font_montserrat_24, 0);
    lv_label_set_text(info_label, "Button pressed 0 times");
    lv_obj_align(info_label, LV_ALIGN_CENTER, 0, 0);

    /* Invisible container that lays the two buttons out in a row */
    lv_obj_t *row = lv_obj_create(scr);
    lv_obj_remove_style_all(row);
    lv_obj_set_size(row, LV_SIZE_CONTENT, LV_SIZE_CONTENT);
    lv_obj_set_flex_flow(row, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(row, 40, 0);
    lv_obj_set_style_pad_all(row, 12, 0);    /* room for the focus outline, drawn outside the buttons */
    lv_obj_align(row, LV_ALIGN_BOTTOM_MID, 0, -40);
    add_button(row, "Press me", press_cb);
    add_button(row, "Quit", quit_cb);

    clock_cb(NULL);
    lv_timer_create(clock_cb, 1000, NULL);

    lv_evdev_discovery_start(discovery_cb, NULL);

    while (running) {
        uint32_t ms = lv_timer_handler();   /* time until LVGL next needs to run */
        if (ms > 50)
            ms = 50;
        usleep(ms * 1000);
    }

    console_on();
    return 0;
}
```

Save this as `Makefile` (the command lines must start with a tab):

```make
CFLAGS := -O2 -I. -DLV_CONF_INCLUDE_SIMPLE
SRCS   := main.c $(shell find lvgl/src -name '*.c')
OBJS   := $(SRCS:%.c=build/%.o)

demo: $(OBJS)
	$(CC) -o $@ $^ -lm

build/%.o: %.c lv_conf.h
	@mkdir -p $(dir $@)
	$(CC) $(CFLAGS) -c $< -o $@
```

Then build:

```sh
make -j4
```

Under QEMU this is slow, because the whole of LVGL is compiled on an emulated CPU.
It only has to happen once: later edits to `main.c` rebuild just that file. Changing
`lv_conf.h` rebuilds everything.

## Run

```sh
./demo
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

In diskless mode the home directory is in RAM and is lost on reboot. To keep only
the finished program, copy it to the SD card:

```sh
mount -o remount,rw /media/mmcblk0p1
cp demo /media/mmcblk0p1/
mount -o remount,ro /media/mmcblk0p1
```

The program needs nothing but the C library at run time, so `build-base` and the
LVGL sources can go once it is built.
