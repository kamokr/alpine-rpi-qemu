# Avalonia (C#) on the framebuffer

[Avalonia](https://avaloniaui.net) is a .NET UI library. Its `Avalonia.LinuxFramebuffer`
backend draws straight to `/dev/fb0`, with no X11, Wayland or GPU needed, so it works
on QEMU's emulated Pi 4. Drawing is done by Skia, text by HarfBuzz.

This example matches the one in [qt5.md](qt5.md) and [lvgl.md](lvgl.md): a clock, a
counter button and a Quit button. It uses Avalonia 12.2.1 and .NET 10.

Avalonia's own input backend for the framebuffer is not enough here: it reads no
keyboard, no ordinary (relative) mouse, and needs udev, which Alpine does not run
by default. So the program brings its own, in plain C#: it reads `/dev/input`
directly, as the Python version of the LVGL example ([lvgl-python.md](lvgl-python.md))
does.

## Build

Compiling .NET under QEMU would be slow, so build on the host (Linux, Windows or
macOS) with the [.NET 10 SDK](https://dotnet.microsoft.com/download). The result runs
on Alpine on a Pi 4 (`linux-musl-arm64`) and carries its own .NET runtime, so the
guest needs no .NET installed.

Make a folder for the project, for example `~/fbdemo`, and save this as
`FbDemo.csproj`:

```xml
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net10.0</TargetFramework>
    <Nullable>enable</Nullable>
    <AllowUnsafeBlocks>true</AllowUnsafeBlocks>
    <!-- Alpine on the Pi: the program brings its own .NET runtime -->
    <RuntimeIdentifier>linux-musl-arm64</RuntimeIdentifier>
    <SelfContained>true</SelfContained>
    <!-- Drop unused code (half the size) and precompile (starts twice as fast) -->
    <PublishTrimmed>true</PublishTrimmed>
    <PublishReadyToRun>true</PublishReadyToRun>
    <!-- No ICU library needed on the guest -->
    <InvariantGlobalization>true</InvariantGlobalization>
    <!-- The input backend uses Avalonia's internal raw input API: keep the exact version -->
    <AvaloniaAccessUnstablePrivateApis>true</AvaloniaAccessUnstablePrivateApis>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="Avalonia" Version="12.2.1" />
    <PackageReference Include="Avalonia.Fonts.Inter" Version="12.2.1" />
    <PackageReference Include="Avalonia.HarfBuzz" Version="12.2.1" />
    <PackageReference Include="Avalonia.LinuxFramebuffer" Version="12.2.1" />
    <PackageReference Include="Avalonia.Skia" Version="12.2.1" />
    <PackageReference Include="Avalonia.Themes.Fluent" Version="12.2.1" />
  </ItemGroup>
</Project>
```

The input backend creates Avalonia's raw input events, which are internal API:
`AvaloniaAccessUnstablePrivateApis` allows that, with a build warning (AVA3001).
These APIs can change in any Avalonia release, so keep the exact version numbers.

Save the program as `Program.cs`:

```csharp
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.ApplicationLifetimes;
using Avalonia.Controls.Shapes;
using Avalonia.Input;
using Avalonia.Input.Raw;
using Avalonia.Interactivity;
using Avalonia.Layout;
using Avalonia.LinuxFramebuffer.Input;
using Avalonia.Media;
using Avalonia.Platform;
using Avalonia.Themes.Fluent;
using Avalonia.Threading;

static class Program
{
    static int Main(string[] args)
    {
        // Ctrl-C and kill: quit normally, so the console is switched back on
        using var sigint = PosixSignalRegistration.Create(PosixSignal.SIGINT, OnSignal);
        using var sigterm = PosixSignalRegistration.Create(PosixSignal.SIGTERM, OnSignal);

        TextConsole.Off();
        try
        {
            return AppBuilder.Configure<App>()
                .UseSkia()
                .UseHarfBuzz()
                // No fonts are installed on the guest: use Inter, built into the program
                .WithInterFont()
                .With(new FontManagerOptions { DefaultFamilyName = "fonts:Inter#Inter" })
                .StartLinuxFbDev(args, "/dev/fb0", scaling: 1.0, inputBackend: new EvdevInput());
        }
        finally
        {
            TextConsole.On();
        }
    }

    static void OnSignal(PosixSignalContext ctx)
    {
        ctx.Cancel = true;
        Dispatcher.UIThread.Post(App.Quit);
    }
}

class App : Application
{
    public override void Initialize() => Styles.Add(new FluentTheme());

    public override void OnFrameworkInitializationCompleted()
    {
        if (ApplicationLifetime is ISingleViewApplicationLifetime lifetime)
            lifetime.MainView = new MainView();
        base.OnFrameworkInitializationCompleted();
    }

    public static void Quit()
    {
        if (Current?.ApplicationLifetime is IControlledApplicationLifetime lifetime)
            lifetime.Shutdown();
    }
}

class MainView : UserControl
{
    int count;

    public MainView()
    {
        var clock = new TextBlock { FontSize = 48, FontWeight = FontWeight.Bold, HorizontalAlignment = HorizontalAlignment.Center };
        var info = new TextBlock { FontSize = 24, Text = "Button pressed 0 times", HorizontalAlignment = HorizontalAlignment.Center };

        var press = new Button { Content = "Press me" };
        press.Click += (_, _) => info.Text = $"Button pressed {++count} times";
        var quit = new Button { Content = "Quit" };
        quit.Click += (_, _) => App.Quit();

        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 40, HorizontalAlignment = HorizontalAlignment.Center };
        foreach (var b in new[] { press, quit })
        {
            b.Width = 220;
            b.Height = 70;
            b.FontSize = 24;
            b.HorizontalContentAlignment = HorizontalAlignment.Center;
            b.VerticalContentAlignment = VerticalAlignment.Center;
            buttons.Children.Add(b);
        }

        // Rows: space, clock, counter, space, buttons
        var grid = new Grid { RowDefinitions = new RowDefinitions("*,Auto,Auto,*,Auto"), Margin = new Thickness(40) };
        Grid.SetRow(clock, 1);
        Grid.SetRow(info, 2);
        Grid.SetRow(buttons, 4);
        grid.Children.Add(clock);
        grid.Children.Add(info);
        grid.Children.Add(buttons);

        // Avalonia draws no mouse pointer on the framebuffer: use a small red dot,
        // shown once the mouse moves
        var cursor = new Ellipse { Width = 12, Height = 12, Fill = Brushes.Red, IsVisible = false };
        var overlay = new Canvas { IsHitTestVisible = false };
        overlay.Children.Add(cursor);
        Content = new Panel { Children = { grid, overlay } };

        void Tick() => clock.Text = DateTime.Now.ToString("HH:mm:ss");
        Tick();
        DispatcherTimer.Run(() => { Tick(); return true; }, TimeSpan.FromSeconds(1));

        AttachedToVisualTree += (_, _) =>
        {
            var top = TopLevel.GetTopLevel(this)!;
            // Esc quits, wherever the focus is
            top.KeyDown += (_, e) => { if (e.Key == Key.Escape) App.Quit(); };
            // The dot follows the pointer. Handled on the window, which gets every move:
            // empty parts of this view have no background, so moves there miss it.
            top.AddHandler(PointerMovedEvent, (_, e) =>
            {
                var p = e.GetPosition(this);
                Canvas.SetLeft(cursor, p.X - 6);
                Canvas.SetTop(cursor, p.Y - 6);
                cursor.IsVisible = true;
            }, RoutingStrategies.Tunnel, handledEventsToo: true);
        };
        // Start with "Press me" focused, with its focus outline: Tab moves, Enter presses
        Loaded += (_, _) => press.Focus(NavigationMethod.Tab);
    }
}

// The text console on the screen shares the framebuffer: it would draw its cursor,
// kernel messages and typed keys over the app. Switch it to graphics mode (it stops
// drawing) and turn off its keyboard (the app still reads keys from /dev/input).
static class TextConsole
{
    const ulong KDSETMODE = 0x4B3A, KDGKBMODE = 0x4B44, KDSKBMODE = 0x4B45;
    const int KD_TEXT = 0, KD_GRAPHICS = 1, K_OFF = 4;
    static int tty = -1, oldKbMode;

    public static unsafe void Off()
    {
        tty = Libc.open("/dev/tty0", Libc.O_RDWR);   // the console currently on screen
        if (tty < 0)
            return;
        int mode;
        Libc.ioctl(tty, KDGKBMODE, &mode);
        oldKbMode = mode;
        Libc.ioctl(tty, KDSKBMODE, (void*)K_OFF);
        Libc.ioctl(tty, KDSETMODE, (void*)KD_GRAPHICS);
    }

    public static unsafe void On()
    {
        if (tty < 0)
            return;
        Libc.ioctl(tty, KDSETMODE, (void*)KD_TEXT);   // the console redraws its text
        Libc.ioctl(tty, KDSKBMODE, (void*)oldKbMode);
        Libc.close(tty);
        tty = -1;
    }
}

// Avalonia's own input backend (libinput) needs udev, and handles only absolute
// pointers and touchscreens: no keyboard, and no ordinary (relative) mouse. This one
// reads every device in /dev/input directly: mouse, QEMU's usb-tablet, single-touch
// screen and keyboard. New devices are picked up every 2 seconds.
class EvdevInput : IInputBackend
{
    // From <linux/input-event-codes.h>
    const ushort EV_SYN = 0, EV_KEY = 1, EV_REL = 2, EV_ABS = 3;
    const ushort REL_X = 0, REL_Y = 1, REL_WHEEL = 8, ABS_X = 0, ABS_Y = 1;
    const ushort BTN_LEFT = 0x110, BTN_RIGHT = 0x111, BTN_TOUCH = 0x14A;
    const ushort KEY_LEFTCTRL = 29, KEY_LEFTSHIFT = 42, KEY_RIGHTSHIFT = 54, KEY_LEFTALT = 56,
                 KEY_RIGHTCTRL = 97, KEY_RIGHTALT = 100;

    // Linux key code -> Avalonia key. Only the keys the demo needs: add more as required.
    static readonly Dictionary<ushort, (Key, PhysicalKey)> Keys = new()
    {
        [1] = (Key.Escape, PhysicalKey.Escape),
        [14] = (Key.Back, PhysicalKey.Backspace),
        [15] = (Key.Tab, PhysicalKey.Tab),
        [28] = (Key.Enter, PhysicalKey.Enter),
        [57] = (Key.Space, PhysicalKey.Space),
        [96] = (Key.Enter, PhysicalKey.NumPadEnter),
        [102] = (Key.Home, PhysicalKey.Home),
        [103] = (Key.Up, PhysicalKey.ArrowUp),
        [105] = (Key.Left, PhysicalKey.ArrowLeft),
        [106] = (Key.Right, PhysicalKey.ArrowRight),
        [107] = (Key.End, PhysicalKey.End),
        [108] = (Key.Down, PhysicalKey.ArrowDown),
        [111] = (Key.Delete, PhysicalKey.Delete),
        [KEY_LEFTSHIFT] = (Key.LeftShift, PhysicalKey.ShiftLeft),
        [KEY_RIGHTSHIFT] = (Key.RightShift, PhysicalKey.ShiftRight),
        [KEY_LEFTCTRL] = (Key.LeftCtrl, PhysicalKey.ControlLeft),
        [KEY_RIGHTCTRL] = (Key.RightCtrl, PhysicalKey.ControlRight),
        [KEY_LEFTALT] = (Key.LeftAlt, PhysicalKey.AltLeft),
        [KEY_RIGHTALT] = (Key.RightAlt, PhysicalKey.AltRight),
    };

    record Device(string Path, int Fd, (int Min, int Max)? AbsX, (int Min, int Max)? AbsY);

    readonly MouseDevice mouse = new(new Pointer(Pointer.GetNextFreeId(), PointerType.Mouse, true));
    readonly List<Device> devices = new();
    IScreenInfoProvider screen = null!;
    Action<RawInputEventArgs> onInput = null!;   // queues the event for Avalonia's UI thread
    IInputRoot? root;
    Point pos;
    bool moved;   // pointer moved since the last report
    RawInputModifiers modifiers;   // Shift, Ctrl, Alt and mouse buttons held down

    public void Initialize(IScreenInfoProvider screen, Action<RawInputEventArgs> onInput)
    {
        this.screen = screen;
        this.onInput = onInput;
        new Thread(Run) { IsBackground = true, Name = "evdev" }.Start();
    }

    public void SetInputRoot(IInputRoot root) => this.root = root;

    unsafe void Run()
    {
        var ev = stackalloc InputEvent[64];
        var fds = Array.Empty<Libc.PollFd>();
        long nextScan = 0;
        while (true)
        {
            if (Environment.TickCount64 >= nextScan)
            {
                Scan();
                nextScan = Environment.TickCount64 + 2000;
                fds = new Libc.PollFd[devices.Count];
            }
            // Wait until a device has events, or for the next scan
            for (int i = 0; i < devices.Count; i++)
                fds[i] = new Libc.PollFd { Fd = devices[i].Fd, Events = Libc.POLLIN };
            fixed (Libc.PollFd* p = fds)
                Libc.poll(p, (nuint)devices.Count, 500);

            for (int i = devices.Count - 1; i >= 0; i--)
            {
                if (fds[i].Revents == 0)
                    continue;
                var dev = devices[i];
                nint n = Libc.read(dev.Fd, ev, sizeof(InputEvent) * 64);
                if (n < 0 && Marshal.GetLastPInvokeError() == Libc.EAGAIN)
                    continue;
                if (n <= 0)   // unplugged
                {
                    Libc.close(dev.Fd);
                    devices.RemoveAt(i);
                    continue;
                }
                for (int j = 0; j < n / sizeof(InputEvent); j++)
                    Handle(ev[j], dev);
            }
        }
    }

    void Scan()
    {
        foreach (var path in Directory.GetFiles("/dev/input", "event*"))
        {
            if (devices.Exists(d => d.Path == path))
                continue;
            int fd = Libc.open(path, Libc.O_RDONLY | Libc.O_NONBLOCK);
            if (fd >= 0)
                devices.Add(new Device(path, fd, AbsRange(fd, ABS_X), AbsRange(fd, ABS_Y)));
        }
    }

    // The range an absolute axis reports, from struct input_absinfo
    static unsafe (int Min, int Max)? AbsRange(int fd, ushort axis)
    {
        var info = stackalloc int[6];   // value, minimum, maximum, fuzz, flat, resolution
        if (Libc.ioctl(fd, 0x80184540UL + axis, info) < 0 || info[2] <= info[1])   // EVIOCGABS(axis)
            return null;
        return (info[1], info[2]);
    }

    void Handle(InputEvent e, Device dev)
    {
        if (root is not { } r)
            return;
        var size = screen.ScaledSize;
        ulong ts = (ulong)Environment.TickCount64;

        if (e.Type == EV_REL && e.Code is REL_X or REL_Y)
        {
            pos = e.Code == REL_X
                ? pos.WithX(Math.Clamp(pos.X + e.Value, 0, size.Width - 1))
                : pos.WithY(Math.Clamp(pos.Y + e.Value, 0, size.Height - 1));
            moved = true;
        }
        else if (e.Type == EV_ABS && e.Code is ABS_X or ABS_Y && (e.Code == ABS_X ? dev.AbsX : dev.AbsY) is { } range)
        {
            double extent = e.Code == ABS_X ? size.Width : size.Height;
            double v = (double)(e.Value - range.Min) * (extent - 1) / (range.Max - range.Min);
            pos = e.Code == ABS_X ? pos.WithX(v) : pos.WithY(v);
            moved = true;
        }
        else if (e.Type == EV_SYN)
        {
            // A device sends X and Y, then a report: move once, to the new point
            ReportMove(r, ts);
        }
        else if (e.Type == EV_REL && e.Code == REL_WHEEL)
        {
            onInput(new RawMouseWheelEventArgs(mouse, ts, r, pos, new Vector(0, e.Value), modifiers));
        }
        else if (e.Type == EV_KEY && e.Code is BTN_LEFT or BTN_TOUCH or BTN_RIGHT && e.Value is 0 or 1)
        {
            ReportMove(r, ts);   // a click goes where the pointer is now
            bool left = e.Code != BTN_RIGHT, down = e.Value == 1;
            var flag = left ? RawInputModifiers.LeftMouseButton : RawInputModifiers.RightMouseButton;
            modifiers = down ? modifiers | flag : modifiers & ~flag;
            var type = (left, down) switch
            {
                (true, true) => RawPointerEventType.LeftButtonDown,
                (true, false) => RawPointerEventType.LeftButtonUp,
                (false, true) => RawPointerEventType.RightButtonDown,
                _ => RawPointerEventType.RightButtonUp,
            };
            onInput(new RawPointerEventArgs(mouse, ts, r, type, pos, modifiers));
        }
        else if (e.Type == EV_KEY && Keys.TryGetValue(e.Code, out var key))
        {
            // value: 1 pressed, 0 released, 2 held down (auto-repeat)
            var flag = e.Code switch
            {
                KEY_LEFTSHIFT or KEY_RIGHTSHIFT => RawInputModifiers.Shift,
                KEY_LEFTCTRL or KEY_RIGHTCTRL => RawInputModifiers.Control,
                KEY_LEFTALT or KEY_RIGHTALT => RawInputModifiers.Alt,
                _ => RawInputModifiers.None,
            };
            modifiers = e.Value != 0 ? modifiers | flag : modifiers & ~flag;
            var type = e.Value != 0 ? RawKeyEventType.KeyDown : RawKeyEventType.KeyUp;
            var keyboard = AvaloniaLocator.Current.GetRequiredService<IKeyboardDevice>();
            onInput(new RawKeyEventArgs(keyboard, ts, r, type, key.Item1, modifiers, key.Item2, null, KeyDeviceType.Keyboard));
        }
    }

    void ReportMove(IInputRoot r, ulong ts)
    {
        if (!moved)
            return;
        moved = false;
        onInput(new RawPointerEventArgs(mouse, ts, r, RawPointerEventType.Move, pos, modifiers));
    }

    // struct input_event on 64-bit Linux: a timeval, then type, code and value
    [StructLayout(LayoutKind.Sequential)]
    struct InputEvent
    {
        public long Sec, Usec;
        public ushort Type, Code;
        public int Value;
    }
}

static unsafe class Libc
{
    public const int O_RDONLY = 0, O_RDWR = 2, O_NONBLOCK = 0x800;
    public const short POLLIN = 1;
    public const int EAGAIN = 11;

    [StructLayout(LayoutKind.Sequential)]
    public struct PollFd
    {
        public int Fd;
        public short Events, Revents;
    }

    [DllImport("libc")] public static extern int poll(PollFd* fds, nuint nfds, int timeout);
    [DllImport("libc", SetLastError = true)] public static extern int open(string path, int flags);
    [DllImport("libc")] public static extern int close(int fd);
    [DllImport("libc", SetLastError = true)] public static extern nint read(int fd, void* buf, nint count);
    [DllImport("libc", SetLastError = true)] public static extern int ioctl(int fd, ulong request, void* arg);
}
```

Then build:

```sh
dotnet publish -c Release -o out
```

The first build downloads the packages. The program and everything it needs end up
in `out/`, about 60 MB.

Copy it to the guest's `~/fbdemo` (from this repository's folder, with the guest
running):

```sh
tar -C ~/fbdemo/out -czf - . |
    ssh -i config/id_ed25519 -p 2221 root@localhost 'mkdir -p fbdemo && tar -C fbdemo -xzf -'
```

Under QEMU this takes about a minute and a half, less than half as long as
`scp -r`, because the files are sent compressed.

## Run

On the guest, install the two libraries the program needs: the C++ runtime (for
.NET) and fontconfig (for Skia). No fonts are needed: the program brings its own.

```sh
apk add libstdc++ fontconfig
./fbdemo/FbDemo
```

- The window appears after about 6 seconds under QEMU.
- Click the buttons with the mouse, or use the keyboard: Tab moves between buttons,
  Enter presses the focused one, Esc quits.
- In QEMU the mouse is `-device usb-tablet`, which `run.sh` adds: the pointer
  follows your real mouse in the QEMU window. Avalonia draws no pointer on the
  framebuffer, so the program shows a red dot.
- While the demo runs, the text console on the screen is paused: it draws nothing
  and ignores the keyboard. It comes back when the demo exits, including on Ctrl-C.
  Run the demo over SSH or the serial console, so you can still stop it if needed.
- If the demo is killed with `kill -9` or crashes, the console stays paused, with a
  frozen picture and a dead keyboard. Start the demo again and quit it normally
  to bring the console back.

Differences from the C version:

- The buttons and text use Avalonia's Fluent theme and the Inter font, built into
  the program.
- QEMU's framebuffer stores pixels as BGR. Avalonia reads the pixel layout from
  `/dev/fb0` and handles this itself.
- The input backend knows only the keys the demo uses (Tab, Enter, Esc, arrows and
  a few more). Add others to the `Keys` table in `EvdevInput`. Typing text into a
  `TextBox` would also need key-to-character translation, which it does not do.

## Keeping it

In diskless mode the home directory is in RAM and is lost on reboot. Keep the
program on the SD card, and keep the two libraries installed (`setup.sh` set up a
package cache on the SD card):

```sh
mount -o remount,rw /media/mmcblk0p1
cp -r ~/fbdemo /media/mmcblk0p1/
mount -o remount,ro /media/mmcblk0p1
lbu commit -d
```

After a reboot, run it from there:

```sh
/media/mmcblk0p1/fbdemo/FbDemo
```
