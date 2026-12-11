The lightest option is to skip X11 and Wayland entirely and have Qt draw straight to the framebuffer with its `linuxfb` backend. QEMU's `raspi4b` doesn't emulate the Pi's GPU, so a plain framebuffer (`/dev/fb0`) is all the guest has anyway.

**Install** (diskless mode keeps installed packages in RAM, so Qt5 is the smaller choice):
```sh
apk add python3 py3-qt5 font-dejavu
```
Qt6 also works: `py3-pyqt6`, or `py3-pyside6`. It's noticeably bigger.

**Run:**
```sh
export QT_QPA_PLATFORM=linuxfb:fb=/dev/fb0
export QT_QPA_GENERIC_PLUGINS=evdevkeyboard,evdevmouse
python3 app.py
```
- Start the app full-screen with `window.showFullScreen()`.
- Check that `/dev/fb0` exists first. It should, because you already see the console on HDMI.

**Input:** `run.sh` only adds a keyboard. For a mouse, add one more line to the QEMU command:
```
-device usb-tablet \
```
`usb-tablet` makes the pointer follow your real mouse in the QEMU window, which works better than `usb-mouse`. Qt reads it through `evdevmouse`, or through `evdevtouch` if the pointer doesn't move.

**Text console showing through:** `tty1` stays active underneath, so a blinking cursor and kernel messages can appear on top of the app. You can either:
- Run `echo 0 > /sys/class/graphics/fbcon/cursor_blink` and `setterm -cursor off > /dev/tty1` before starting the app.
- Or start the app on another virtual console with `openvt -s -- python3 app.py`.

**On a real Pi 4**, use `QT_QPA_PLATFORM=eglfs` instead. That uses the GPU (needs `dtoverlay=vc4-kms-v3d` and Mesa) and runs much faster. Under QEMU it doesn't work, because there's no GPU to drive.
## Example app

Save as `app.py`. It sets the framebuffer variables itself, so `python3 app.py` is enough. It shows a clock, a counter button and a Quit button; Esc also quits (there is no window manager to close it).

```python
#!/usr/bin/env python3
import os
import sys

# Draw straight to the framebuffer, read keyboard/mouse via evdev (no X11/Wayland).
# setdefault: values exported in the shell still win.
os.environ.setdefault("QT_QPA_PLATFORM", "linuxfb:fb=/dev/fb0")
os.environ.setdefault("QT_QPA_GENERIC_PLUGINS", "evdevkeyboard,evdevmouse")

from PyQt5.QtCore import Qt, QTimer, QDateTime
from PyQt5.QtGui import QFont
from PyQt5.QtWidgets import QApplication, QWidget, QLabel, QPushButton, QVBoxLayout, QHBoxLayout


class Main(QWidget):
    def __init__(self):
        super().__init__()
        self.count = 0

        self.clock = QLabel(alignment=Qt.AlignCenter)
        self.clock.setFont(QFont("DejaVu Sans", 48, QFont.Bold))

        self.info = QLabel("Button pressed 0 times", alignment=Qt.AlignCenter)
        self.info.setFont(QFont("DejaVu Sans", 20))

        press = QPushButton("Press me")
        press.clicked.connect(self.on_press)
        quit_btn = QPushButton("Quit")
        quit_btn.clicked.connect(QApplication.quit)
        for b in (press, quit_btn):
            b.setFont(QFont("DejaVu Sans", 18))
            b.setMinimumHeight(60)

        buttons = QHBoxLayout()
        buttons.addWidget(press)
        buttons.addWidget(quit_btn)

        layout = QVBoxLayout(self)
        layout.addStretch()
        layout.addWidget(self.clock)
        layout.addWidget(self.info)
        layout.addStretch()
        layout.addLayout(buttons)

        timer = QTimer(self)
        timer.timeout.connect(self.tick)
        timer.start(1000)
        self.tick()

    def tick(self):
        self.clock.setText(QDateTime.currentDateTime().toString("HH:mm:ss"))

    def on_press(self):
        self.count += 1
        self.info.setText(f"Button pressed {self.count} times")

    def keyPressEvent(self, event):
        if event.key() in (Qt.Key_Escape, Qt.Key_Q):
            QApplication.quit()


if __name__ == "__main__":
    app = QApplication(sys.argv)
    w = Main()
    w.showFullScreen()   # fill the whole framebuffer
    sys.exit(app.exec_())
```

Run it on the guest (as root, which has access to `/dev/fb0` and `/dev/input/*`):
```sh
python3 app.py
```
