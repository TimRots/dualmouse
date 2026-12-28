#!/usr/bin/env python3
"""
Test of the second pointer in a running GNOME session. Run it with every new GNOME
version, before that version goes into extension/metadata.json.

It opens one large window per app. A fake mouse with its own pointer scrolls,
clicks and drags there, and the window reports what arrives. Another fake mouse takes
one step with the main pointer before and after, so the window also reports whether the
main pointer came back to its place. Then the wheel turns once more, with the main
pointer outside the window.

Put the main pointer on the main screen and leave the mice alone for about three minutes.
Needs what tests/pointer.py needs, plus the installed extension ('sudo make install',
then log out and in once). Apps that are not installed are skipped.

Usage: python3 tests/pointer-gnome.py [APP...]
Apps:  gtk kitty chromium firefox qt, and kitty-x11 chromium-x11 qt-x11
"""
import http.server
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "..", "dualmouse")
BUTTONS = ("left", "middle", "right")
# Known limits under X11: Qt can miss a wheel step on a busy computer. kitty ignores the first step after a
# pointer has come in, so the wheel works there only while the main pointer is in the same window.
ENOUGH_STEPS = {"qt-x11": 18}
NOT_FROM_OUTSIDE = ("kitty-x11",)

# ---- the windows: each one writes a JSON line per event into a log file --------------


def logger(path):
    out = open(path, "a", buffering=1)
    return lambda **event: out.write(json.dumps(event) + "\n")


def terminal_window(log):
    """Runs inside kitty, which reports the mouse in pixels."""
    import tty
    tty.setraw(0)
    os.write(1, b"\x1b[?25l\x1b[?1003h\x1b[?1006h\x1b[?1016h")
    data = b""
    while True:
        data += os.read(0, 4096)
        *reports, data = re.split(rb"(?<=[Mm])", data)
        for report in reports:
            code, x, y = (int(n) for n in re.findall(rb"-?\d+", report))
            if code & 64:
                log(t="wheel", y=1 if code & 1 else -1)
            else:
                kind = "move" if code & 32 else "down" if report.endswith(b"M") else "up"
                log(t=kind, b=code & 3, x=x, y=y, pen=False)


def gtk_window(log):
    import gi
    gi.require_version("Gtk", "4.0")
    from gi.repository import Gdk, Gtk
    kinds = {Gdk.EventType.BUTTON_PRESS: "down", Gdk.EventType.BUTTON_RELEASE: "up", Gdk.EventType.MOTION_NOTIFY: "move"}

    def seen(controller, _event):
        event = controller.get_current_event()
        kind = event.get_event_type()
        if kind == Gdk.EventType.SCROLL:
            log(t="wheel", y=event.get_deltas()[1] or {"up": -1, "down": 1}.get(event.get_direction().value_nick, 0))
        elif kind in kinds:
            _ok, x, y = event.get_position()
            log(t=kinds[kind], b=event.get_button() - 1 if kinds[kind] != "move" else None, x=x, y=y, pen=event.get_device_tool() is not None)
        return False

    def activate(app):
        window = Gtk.ApplicationWindow(application=app, title="second pointer test")
        controller = Gtk.EventControllerLegacy()
        controller.connect("event", seen)
        window.add_controller(controller)
        window.maximize()
        window.present()

    app = Gtk.Application(application_id="lefthand_mouse.test")
    app.connect("activate", activate)
    app.run([])


def qt_window(log):
    from PyQt6.QtWidgets import QApplication, QWidget
    kinds = dict(MouseButtonPress="down", MouseButtonDblClick="down", MouseButtonRelease="up", MouseMove="move",
                 TabletPress="down", TabletRelease="up", TabletMove="move")

    class Window(QWidget):
        def event(self, e):
            name = e.type().name
            if name == "Wheel":
                log(t="wheel", y=-e.angleDelta().y())
            elif name in kinds:
                button = dict(LeftButton=0, MiddleButton=1, RightButton=2).get(e.button().name)
                log(t=kinds[name], b=button, x=e.position().x(), y=e.position().y(), pen=name.startswith("Tablet"))
                e.accept()
                return True
            return super().event(e)

    app = QApplication(sys.argv[:1])
    window = Window()
    window.setMouseTracking(True)
    window.showMaximized()
    app.exec()


PAGE = """<!doctype html><meta charset="utf-8"><title>second pointer test</title>
<body style="margin:0;height:100vh;background:#777"><script>
let i = 0;
const log = event => navigator.sendBeacon('/', JSON.stringify({i: i++, ...event}));
addEventListener('wheel', e => { log({t: 'wheel', y: e.deltaY}); e.preventDefault(); }, {passive: false});
for (const t of ['down', 'up', 'move'])
    addEventListener('pointer' + t, e => log({t, b: e.button, x: e.clientX, y: e.clientY, pen: e.pointerType === 'pen'}));
for (const t of ['contextmenu', 'mousedown', 'auxclick'])
    addEventListener(t, e => e.preventDefault());
</script></body>"""


def serve_page(log_file):
    """Gives PAGE to the browsers and writes what it reports into the log. Returns the address."""
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            self.wfile.write(PAGE.encode())

        def do_POST(self):
            event = self.rfile.read(int(self.headers["Content-Length"]))
            with open(log_file, "ab") as out:
                out.write(event + b"\n")
            self.send_response(204)
            self.end_headers()

        def log_message(self, *_args):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return "http://127.0.0.1:%d/" % server.server_port


def app_command(app, log, url, profile):
    """(command, extra environment) that opens the test window of an app, or the reason why not."""
    name, _, x11 = app.partition("-")
    me = [sys.executable, os.path.abspath(__file__), "--window"]
    if name == "gtk":
        return [*me, "gtk", log], {}
    if name == "qt":
        if subprocess.run([sys.executable, "-c", "import PyQt6.QtWidgets"], stderr=subprocess.DEVNULL).returncode:
            return "python3-pyqt6 is not installed", {}
        return [*me, "qt", log], {"QT_QPA_PLATFORM": "xcb" if x11 else "wayland"}
    program = next(filter(shutil.which, dict(chromium=("chromium-browser", "chromium", "google-chrome")).get(name, (name,))), None)
    if not program:
        return name + " is not installed", {}
    if name == "kitty":
        return [program, "--config", "NONE", "--start-as", "maximized", "-o", "confirm_os_window_close=0", "-o", "update_check_interval=0",
                "-o", "linux_display_server=" + (x11 or "wayland"), *me, "terminal", log], {}
    os.makedirs(profile)
    if name == "chromium":
        return [program, "--user-data-dir=" + profile, "--ozone-platform=" + (x11 or "wayland"), "--no-first-run", "--no-default-browser-check",
                "--password-store=basic", "--start-maximized", "--app=" + url], {}
    with open(os.path.join(profile, "user.js"), "w") as prefs:
        for pref in ("browser.aboutwelcome.enabled", "browser.shell.checkDefaultBrowser", "datareporting.policy.dataSubmissionEnabled"):
            prefs.write('user_pref("%s", false);\n' % pref)
        prefs.write('user_pref("termsofuse.bypassNotification", true);\n')
    with open(os.path.join(profile, "xulstore.json"), "w") as sizes:
        json.dump({"chrome://browser/content/browser.xhtml": {"main-window": {"sizemode": "maximized"}}}, sizes)
    return [program, "--no-remote", "--profile", profile, url], {}

# ---- the hands --------------------------------------------------------------------------


class Mouse:
    def __init__(self, name):
        from evdev import UInput, ecodes
        self.e = ecodes
        self.dev = UInput({ecodes.EV_KEY: [ecodes.BTN_LEFT, ecodes.BTN_RIGHT, ecodes.BTN_MIDDLE],
                           ecodes.EV_REL: [ecodes.REL_X, ecodes.REL_Y, ecodes.REL_WHEEL]}, name=name, vendor=0x1234, product=0x5678)
        self.node = self.dev.device.path

    def move(self, dx, dy=0, steps=1):
        for _ in range(steps):
            self.dev.write(self.e.EV_REL, self.e.REL_X, dx)
            self.dev.write(self.e.EV_REL, self.e.REL_Y, dy)
            self.dev.syn()
            time.sleep(0.008)

    def button(self, b, down):
        self.dev.write(self.e.EV_KEY, (self.e.BTN_LEFT, self.e.BTN_MIDDLE, self.e.BTN_RIGHT)[b], down)
        self.dev.syn()
        time.sleep(0.03)

    def wheel_down(self, steps):
        for _ in range(steps):
            self.dev.write(self.e.EV_REL, self.e.REL_WHEEL, -1)
            self.dev.syn()
            time.sleep(0.03)


class Log:
    """What the open window has reported since the last look."""

    def __init__(self, path):
        open(path, "w").close()
        self.file = open(path)

    def new(self, wait=0.4):
        time.sleep(wait)
        events = [json.loads(line) for line in self.file.read().splitlines()]
        return sorted(events, key=lambda event: event.get("i", 0))      # a browser's reports can overtake each other


def main_place(main, log):
    """Where the main pointer is in the open window: one step forth and one back, then ask."""
    log.new(0)
    main.move(1)
    time.sleep(0.15)
    main.move(-1)
    places = [(event["x"], event["y"]) for event in log.new() if event["t"] == "move" and not event["pen"]]
    return places[-1] if places else None


def push_main(main, log, dy, inside):
    """Moves the main pointer up or down until it is inside or outside the open window."""
    for _ in range(8):
        if bool(main_place(main, log)) == inside:
            return
        main.move(0, dy, steps=10)


def test_window(app, main, second, log):
    """Returns a list of what went wrong."""
    end, before = time.monotonic() + 20, None
    while not before:
        if time.monotonic() > end:
            return ["no window under the main pointer; is that pointer on the main screen?"]
        before = main_place(main, log)
    time.sleep(1.5)                             # until the window has its full size
    wrong, before = [], main_place(main, log)
    second.move(1, steps=5)
    second.move(-1, steps=5)

    def turned():
        return sum(event["y"] for event in log.new() if event["t"] == "wheel")

    def check_wheel(where):
        second.wheel_down(20)
        steps = turned() / step if step else 0
        if not ENOUGH_STEPS.get(app, 20) <= round(steps, 2) <= 20:
            wrong.append("wheel, main pointer %s the window: %g of 20 steps" % (where, steps))

    # How far is one step? The first one after opening can get lost in an X11 app.
    log.new(0)
    second.wheel_down(1)
    step = turned()
    if not step:
        second.wheel_down(1)
        step = turned()
    check_wheel("in")

    for b, name in enumerate(BUTTONS):          # right after the wheel: a click must not scroll
        for _ in range(5):
            second.button(b, 1)
            second.button(b, 0)
        events = [event["t"] for event in log.new() if event["t"] != "move" and event.get("b", b) == b]
        if events != ["down", "up"] * 5:
            wrong.append("%s button: %s instead of 5 clicks" % (name, " ".join(events) or "nothing"))

    second.button(0, 1)
    second.move(4, steps=50)
    second.button(0, 0)
    ends = [event for event in log.new() if event["t"] in ("down", "up")]
    length = ends[1]["x"] - ends[0]["x"] if [event["t"] for event in ends] == ["down", "up"] else 0
    if not 150 < length < 450:                  # 200 px, but some apps count the pixels of a scaled screen
        wrong.append("drag: %g px instead of 200" % length)
    second.move(-4, steps=50)                   # the next app gets the same place

    after = main_place(main, log)
    if not after or math.dist(before, after) > 0.6:
        wrong.append("the main pointer went from %s to %s" % (before, after))

    if app not in NOT_FROM_OUTSIDE:
        push_main(main, log, -40, inside=False)
        check_wheel("outside")
        if main_place(main, log):
            wrong.append("the main pointer did not go back outside the window")
        push_main(main, log, 40, inside=True)
    return wrong


def script(code):
    """Runs one of the shell functions of the dualmouse script."""
    return subprocess.run(["bash", "-c", 'source "$1"; set +e; ' + code, "test", SCRIPT], stdout=subprocess.PIPE, text=True).stdout.strip()


def run(apps):
    script('switch_extension enable; gsettings set "$POINTER_PEN" mapping relative; write_stylus')
    time.sleep(0.5)
    problem = script("extension_problem")
    if problem:
        sys.exit("FAIL " + problem)
    main, second = Mouse("dualmouse-test main mouse"), Mouse("dualmouse-test second mouse")
    time.sleep(1)
    program = subprocess.Popen([script("pointer_program"), "--gnome", "--accel", "flat", second.node], stderr=subprocess.PIPE, text=True)
    failed = 0
    try:
        if "ON" not in (line.strip() for line in iter(program.stderr.readline, "") if line.strip() == "ON" or program.poll() is not None):
            sys.exit("FAIL the second pointer did not start")
        for app in apps:
            with tempfile.TemporaryDirectory(prefix="dualmouse-test-", ignore_cleanup_errors=True) as tmp:
                path = os.path.join(tmp, "events")
                log = Log(path)
                command, env = app_command(app, path, serve_page(path), os.path.join(tmp, "profile"))
                if isinstance(command, str):
                    print("skip %-13s %s" % (app, command))
                    continue
                window = subprocess.Popen(command, env={**os.environ, **env}, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
                try:
                    wrong = test_window(app, main, second, log)
                finally:
                    os.killpg(window.pid, 15)
                    window.wait(timeout=10)
                failed += bool(wrong)
                print("%s %-13s %s" % ("FAIL" if wrong else "ok  ", app, "; ".join(wrong) or
                                       "wheel, 15 clicks, a drag; the main pointer is at its place"), flush=True)
    finally:
        program.terminate()
        program.wait(timeout=5)
        main.dev.close()
        second.dev.close()
        script("pointer_cleanup")               # does nothing while a second pointer is set up
    print("RESULT:", "%d failed" % failed if failed else "PASS")
    return 1 if failed else 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["--window"]:
        dict(terminal=terminal_window, gtk=gtk_window, qt=qt_window)[sys.argv[2]](logger(sys.argv[3]))
    else:
        sys.exit(run(sys.argv[1:] or ["gtk", "kitty", "chromium", "firefox", "qt", "kitty-x11", "chromium-x11", "qt-x11"]))
