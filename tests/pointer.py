#!/usr/bin/env python3
"""
Test of lefthand-mouse-pointer without a desktop: a fake mouse goes in, the events of
the virtual pen come out. Needs python3-evdev, a running udev, and read and write
access to /dev/uinput and /dev/input (root, or the 'input' group).

Do not run it on a computer with GNOME on screen, not even in a container there: the
virtual devices are visible to GNOME, and GNOME 51 can crash on pens that come and go
this quickly. The test refuses when it sees GNOME. On other desktops nothing moves or
clicks, because it takes the devices for itself (EVIOCGRAB) as soon as they exist.

Usage: HELPER=./lefthand-mouse-pointer python3 tests/pointer.py
What GNOME does with the pen is tested by tests/pointer-gnome.py.
"""
import errno
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time

from evdev import InputDevice, UInput, ecodes as e, list_devices

HELPER = os.environ.get("HELPER", "lefthand-mouse-pointer")
MOUSE = "lhm-test-mouse"
PEN = "Lefthand pointer (%s)" % MOUSE
ALIVE = "Lefthand pointer (keeps the main arrow)"
UNITS_PER_PX = 945 / (96 / 25.4 * 2.5)
HARMLESS = e.BTN_TASK               # a button that desktops ignore

fails = 0


def check(name, ok, info: object = ""):
    global fails
    fails += not ok
    print("%s %s%s" % ("ok  " if ok else "FAIL", name, "" if ok else "   " + str(info)))


def wait_for(what, limit=5.0):
    end = time.monotonic() + limit
    while time.monotonic() < end:
        found = what()
        if found:
            return found
        time.sleep(0.01)
    return None


def exists(name):
    """The device with this name, or None."""
    for path in list_devices():
        try:
            dev = InputDevice(path)
        except OSError:
            continue
        if dev.name == name:
            return dev
        dev.close()
    return None


def take(name):
    """Waits for a virtual device and keeps its events away from everybody else."""
    dev = wait_for(lambda: exists(name))
    if not dev:
        sys.exit("FAIL %s did not appear" % name)
    dev.grab()
    return dev


def is_free(node):
    """True when nobody has taken over this mouse."""
    dev = InputDevice(node)
    try:
        dev.grab()
        dev.ungrab()
        return True
    except OSError as err:
        if err.errno != errno.EBUSY:
            raise
        return False
    finally:
        dev.close()


class Pointer:
    """The program under test, with the two virtual devices it makes."""

    def __init__(self, mouse, *args, **env):
        self.mouse = mouse
        self.proc = subprocess.Popen([HELPER, "--accel", "flat", *args, mouse.device.path], stderr=subprocess.DEVNULL, env={**os.environ, **env})
        self.pen, self.alive = take(PEN), take(ALIVE)

    def next_devices(self):
        """Takes the next pen and tiny mouse, after the program has made new ones."""
        def gone(dev):
            try:
                self.read(dev)
                return False
            except OSError:
                return True
        ended = all(wait_for(lambda: gone(dev), 2) for dev in (self.pen, self.alive))
        self.pen.close(), self.alive.close()
        self.pen, self.alive = take(PEN), take(ALIVE)
        return ended

    def taken(self, limit=5.0):
        taken = wait_for(lambda: not is_free(self.mouse.device.path), limit)
        time.sleep(0.1)
        self.read(self.pen), self.read(self.alive)              # forget the start
        return bool(taken)

    @staticmethod
    def read(dev):
        events = []
        while True:                 # one read() gives 64 events at most
            try:
                events += [ev for ev in dev.read() if ev.type != e.EV_SYN]
            except BlockingIOError:
                return events

    def send(self, *events, pause=0.03):
        """events: (type, code, value), one frame each. Returns what the pen sent."""
        for ev in events:
            self.mouse.write(*ev)
            self.mouse.syn()
            time.sleep(0.004)
        time.sleep(pause)
        return [(ev.type, ev.code, ev.value) for ev in self.read(self.pen)]

    def position(self):
        return self.pen.absinfo(e.ABS_X).value, self.pen.absinfo(e.ABS_Y).value

    def end(self, sig=signal.SIGTERM):
        if self.proc.poll() is None:
            self.proc.send_signal(sig)
        self.pen.close()
        self.alive.close()
        return self.proc.wait(timeout=5)


def press(code):
    return (e.EV_KEY, code, 1), (e.EV_KEY, code, 0)


def test_events(mouse):
    p = Pointer(mouse)
    try:
        check("takes over the mouse", p.taken())
        info = p.pen.absinfo(e.ABS_X)
        check("pen: axis and wheel as GNOME needs them",
              (info.resolution, info.min, info.max) == (945, -500000000, 500000000) and e.REL_WHEEL in p.pen.capabilities()[e.EV_REL], info)

        x, y = p.position()
        p.send(*[(e.EV_REL, code, value) for _ in range(50) for code, value in ((e.REL_X, 4), (e.REL_Y, -2))])
        dx, dy = (a - b for a, b in zip(p.position(), (x, y)))
        check("200 px right, 100 px up", abs(dx - 200 * UNITS_PER_PX) <= 1 and abs(dy + 100 * UNITS_PER_PX) <= 1, (dx, dy))

        for name, button, pen in (("left", e.BTN_LEFT, e.BTN_TOUCH), ("right", e.BTN_RIGHT, e.BTN_STYLUS), ("middle", e.BTN_MIDDLE, e.BTN_STYLUS2)):
            got = p.send(*press(button))
            check("%s button" % name, got == [*press(pen)], got)
        got = p.send(*press(e.BTN_SIDE))
        check("side button does nothing", not got, got)
        x, y = p.position()
        got = p.send((e.EV_REL, e.REL_WHEEL, -1), (e.EV_REL, e.REL_WHEEL, 1), (e.EV_REL, e.REL_WHEEL, -2))
        steps = [value for kind, _code, value in got if kind == e.EV_REL]
        check("wheel: down, up, two down", steps == [-1, 1, -1, -1], got)
        # Without a movement after it, libinput repeats the last wheel step with every button event.
        check("wheel: a tiny movement after each step", [kind for kind, _code, _value in got] == [e.EV_REL, e.EV_ABS] * 2 + [e.EV_REL, e.EV_REL, e.EV_ABS] and
              max(abs(a - b) for a, b in zip(p.position(), (x, y))) <= 1, got)

        # The tiny mouse: one step forth and one back, 120 ms apart, not more often than every 240 ms.
        p.read(p.alive)
        for _ in range(100):
            p.send((e.EV_REL, e.REL_X, 1), pause=0.006)
        steps = p.read(p.alive)
        pairs = list(zip(steps[::2], steps[1::2]))
        gaps = [b.timestamp() - a.timestamp() for a, b in pairs]
        every = [b[0].timestamp() - a[0].timestamp() for a, b in zip(pairs, pairs[1:])]
        check("main arrow is kept: %d pairs of steps" % len(pairs),
              len(pairs) >= 3 and all(a.value == -b.value and abs(a.value) == 1 for a, b in pairs) and
              all(abs(g - 0.12) < 0.001 for g in gaps) and all(v >= 0.239 for v in every), (gaps, every))
    finally:
        code = p.end()
    check("stops cleanly, the mouse is free", code == 0 and is_free(mouse.device.path), code)
    check("the pen is gone", wait_for(lambda: not exists(PEN), 2))


def test_left_handed(mouse):
    p = Pointer(mouse, "--left-handed")
    try:
        p.taken()
        got = p.send(*press(e.BTN_LEFT))
        check("--left-handed: left button is right", got == [*press(e.BTN_STYLUS)], got)
    finally:
        p.end()


def test_held_button(mouse):
    mouse.write(e.EV_KEY, HARMLESS, 1)
    mouse.syn()
    p = Pointer(mouse)
    try:
        time.sleep(0.5)
        check("button held: the mouse is not taken", is_free(mouse.device.path))
        mouse.write(e.EV_KEY, HARMLESS, 0)
        mouse.syn()
        check("button released: now it is", p.taken())
    finally:
        p.end()


def test_kill(mouse):
    p = Pointer(mouse)
    p.taken()
    p.end(signal.SIGKILL)
    check("after kill -9 the mouse is free", is_free(mouse.device.path))
    check("after kill -9 the pen is gone", wait_for(lambda: not exists(PEN), 2))


def test_confirm(mouse):
    p = Pointer(mouse, "--confirm", "1")
    code = p.proc.wait(timeout=5)
    p.end()
    check("--confirm without a click: exit 9, the mouse is free", code == 9 and is_free(mouse.device.path), code)

    p = Pointer(mouse, "--confirm", "1")
    try:
        p.taken()
        got = p.send(*press(e.BTN_LEFT))
        check("--confirm: the confirming click does nothing", not got, got)
        got = p.send(*press(e.BTN_LEFT))
        check("--confirm: the next click counts", got == [*press(e.BTN_TOUCH)], got)
        time.sleep(1.2)
        check("--confirm: it stays", p.proc.poll() is None)
    finally:
        p.end()


class FakeGnome:
    """Stands in for the message bus, for GNOME and for an extension that never answers."""
    XML = """<node>
      <interface name="org.freedesktop.DBus">
        <method name="Hello"><arg type="s" direction="out"/></method>
        <method name="AddMatch"><arg type="s" direction="in"/></method>
      </interface>
      <interface name="org.gnome.Mutter.InputMapping">
        <method name="GetDeviceMapping"><arg type="o" direction="in"/><arg type="(iiii)" direction="out"/></method>
      </interface>
      <interface name="org.gnome.Mutter.DisplayConfig">
        <method name="GetCurrentState">
          <arg type="u" direction="out"/><arg type="a((ssss)a(siiddada{sv})a{sv})" direction="out"/>
          <arg type="a(iiduba(ssss)a{sv})" direction="out"/><arg type="a{sv}" direction="out"/>
        </method>
        <signal name="MonitorsChanged"/>
      </interface>
      <interface name="lefthand_mouse.SecondPointer">
        <method name="Scroll"><arg type="s" direction="in"/><arg type="i" direction="in"/><arg type="b" direction="out"/></method>
      </interface></node>"""

    def __init__(self, answers):
        """answers: "known" or "unknown", the last one is repeated."""
        from gi.repository import Gio, GLib
        self.answers, self.times, self.connections, self.unanswered, self.screen_x = answers, [], [], [], 0
        self.folder = tempfile.TemporaryDirectory()
        self.address = "unix:path=%s/bus" % self.folder.name
        bus, mapping, screens, extension = Gio.DBusNodeInfo.new_for_xml(self.XML).interfaces

        def on_call(_connection, _sender, _path, _interface, method, _parameters, call):
            if method == "Hello":
                call.return_value(GLib.Variant("(s)", (":1.1",)))
            elif method == "GetDeviceMapping":
                known = self.answers[min(len(self.times), len(self.answers) - 1)] == "known"
                self.times.append(time.time())
                call.return_dbus_error("test.Error", "Device is not mapped to any output" if known else "Device does not exist")
            elif method == "GetCurrentState":
                call.return_value(GLib.Variant("(ua((ssss)a(siiddada{sv})a{sv})a(iiduba(ssss)a{sv})a{sv})",
                                               (1, [], [(self.screen_x, 0, 1.0, 0, True, [], {})], {})))
            elif method == "Scroll":
                self.unanswered.append(call)
            else:
                call.return_value(None)

        def on_connection(_server, connection):
            self.connections.append(connection)
            connection.register_object("/org/freedesktop/DBus", bus, on_call, None, None)
            connection.register_object("/org/gnome/Mutter/InputMapping", mapping, on_call, None, None)
            connection.register_object("/org/gnome/Mutter/DisplayConfig", screens, on_call, None, None)
            connection.register_object("/lefthand_mouse/SecondPointer", extension, on_call, None, None)
            return True

        self.server = Gio.DBusServer.new_sync(self.address, Gio.DBusServerFlags.NONE, Gio.dbus_generate_guid(), None, None)
        self.server.connect("new-connection", on_connection)
        self.server.start()
        self.loop = GLib.MainLoop()
        threading.Thread(target=self.loop.run, daemon=True).start()

    def move_screen(self):
        from gi.repository import Gio
        self.screen_x += 100
        for connection in self.connections:
            signal_ = Gio.DBusMessage.new_signal("/org/gnome/Mutter/DisplayConfig", "org.gnome.Mutter.DisplayConfig", "MonitorsChanged")
            signal_.set_sender(":1.2")          # as on a real bus; without a sender it is ignored
            connection.send_message(signal_, Gio.DBusSendMessageFlags.NONE)

    def close(self):
        self.server.stop()
        self.loop.quit()
        self.folder.cleanup()


def test_with_gnome(mouse):
    try:
        import gi  # noqa: F401  # pyright: ignore[reportMissingImports,reportUnusedImport]
    except ImportError:
        print("skip all that needs a fake GNOME: python3-gi is not installed")
        return
    for test in (waits_for_gnome, asks_for_one_click_only, stops_while_gnome_hangs):
        test(mouse)


def asks_for_one_click_only(mouse):
    """The program starts a new round when the screens change. That must not ask for the confirming click again."""
    gnome = FakeGnome(["known"])
    p = Pointer(mouse, "--gnome", "--confirm", "2", DBUS_SESSION_BUS_ADDRESS=gnome.address)
    try:
        p.taken()
        p.send(*press(e.BTN_LEFT))
        gnome.move_screen()
        check("screens changed: makes a new pen and takes the mouse again", p.next_devices() and p.taken())
        got = p.send(*press(e.BTN_LEFT))
        check("screens changed: the first click counts", got == [*press(e.BTN_TOUCH)], got)
    finally:
        p.end()
        gnome.close()


def stops_while_gnome_hangs(mouse):
    gnome = FakeGnome(["known"])
    p = Pointer(mouse, "--gnome", DBUS_SESSION_BUS_ADDRESS=gnome.address)
    try:
        p.taken()
        p.send(*[(e.EV_REL, e.REL_WHEEL, value) for value in (1, -1) * 4])
        # From the second call on, the program has a queue of events to get through.
        check("GNOME hangs: asked for the wheel", wait_for(lambda: len(gnome.unanswered) > 1))
    finally:
        start = time.monotonic()
        p.end()
        took = time.monotonic() - start
        gnome.close()
    check("GNOME hangs: the program stops within a second", took < 1, "%.1f s" % took)
    check("GNOME hangs: the mouse is free", is_free(mouse.device.path))


def waits_for_gnome(mouse):
    """No event before GNOME knows the pen: GNOME 51 can crash on that and take the session with it."""
    for what, answers, first in (
            ("GNOME learns the pen", ["unknown"] * 5 + ["known"], 5),
            ("GNOME still lists the last pen under this number", ["known"] * 10 + ["unknown"] * 3 + ["known"], 13),
            ("GNOME was quick", ["known"], 25)):
        gnome = FakeGnome(answers)
        p = Pointer(mouse, "--gnome", DBUS_SESSION_BUS_ADDRESS=gnome.address)
        try:
            wait_for(lambda: not is_free(mouse.device.path))
            events, asked = p.read(p.pen), gnome.times
            check("%s: no event before answer %d" % (what, first + 1),
                  events and len(asked) == first + 1 and events[0].timestamp() >= asked[first],
                  "%d answers, first event %.0f ms after the last one" % (len(asked), (events[0].timestamp() - asked[-1]) * 1000) if events and asked else "no events")
        finally:
            p.end()
            gnome.close()


def test_refusals(mouse):
    def run(*args):
        return subprocess.run([HELPER, *args], stderr=subprocess.DEVNULL, timeout=10).returncode
    check("no mouse named: exit 2", run() == 2)
    check("bad speed: exit 2", run("--speed", "2", mouse.device.path) == 2)
    holder = InputDevice(mouse.device.path)
    holder.grab()
    check("mouse in use: exit 10", run(mouse.device.path) == 10)
    holder.close()


def main():
    if subprocess.run(["pgrep", "-x", "gnome-shell"], stdout=subprocess.DEVNULL).returncode == 0:
        sys.exit("Not run: GNOME is running on this computer, and this test could crash it. Use a machine without a desktop.")
    mouse = UInput({e.EV_KEY: [e.BTN_LEFT, e.BTN_RIGHT, e.BTN_MIDDLE, e.BTN_SIDE, HARMLESS], e.EV_REL: [e.REL_X, e.REL_Y, e.REL_WHEEL]},
                   name=MOUSE, vendor=0x1234, product=0x5678)
    time.sleep(0.6)                 # let udev finish
    try:
        for test in (test_events, test_left_handed, test_held_button, test_kill, test_confirm, test_with_gnome, test_refusals):
            test(mouse)
    finally:
        mouse.close()
    print("RESULT:", "%d failed" % fails if fails else "PASS")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
