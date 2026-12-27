// Second pointer: the GNOME part of lefthand-mouse.
//
// The second pointer is a virtual pen. Many apps ignore the wheel of a pen, and kitty ignores pens altogether.
// For those apps the main pointer does the work: it goes to the second pointer, turns the wheel or clicks there,
// and goes back at once.
//
// lefthand-mouse-pointer asks for this over the session bus. "false" means: not done, use the pen itself.
import Clutter from 'gi://Clutter';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Meta from 'gi://Meta';

import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';

const NAME = 'lefthand_mouse.SecondPointer';
const PATH = '/lefthand_mouse/SecondPointer';
const IFACE = `<node><interface name="${NAME}">
  <method name="Scroll">
    <arg name="pen" type="s" direction="in"/><arg name="steps" type="i" direction="in"/><arg name="done" type="b" direction="out"/>
  </method>
  <method name="Press">
    <arg name="pen" type="s" direction="in"/><arg name="button" type="u" direction="in"/><arg name="done" type="b" direction="out"/>
  </method>
  <method name="Release">
    <arg name="pen" type="s" direction="in"/><arg name="button" type="u" direction="in"/><arg name="done" type="b" direction="out"/>
  </method>
</interface></node>`;

const PEN_VENDOR = 0x4c48;              // only pens of lefthand-mouse, never a real one
const BUTTONS = Clutter.ModifierType.BUTTON1_MASK | Clutter.ModifierType.BUTTON2_MASK | Clutter.ModifierType.BUTTON3_MASK;

// Who turns the wheel: the pen, or the main pointer. That one comes back at once (QUICK) or after STAY_MS (STAY),
// or it first waits for NOTICE_MS before it turns the wheel (LATE).
const Wheel = {PEN: 0, QUICK: 1, STAY: 2, LATE: 3};
const STAY_MS = 5;                      // Qt and the X server drop a wheel step when the pointer leaves within about 3 ms
const NOTICE_MS = 20;                   // X11 programs read the wheel anew when the pointer comes in, and miss a step before that
const ROUND_MS = 125;                   // LATE: one visit in this time at most, else nearly all clicks of the main mouse land there
const FOLLOW_MS = 8;                    // how often a drag follows the pen
const DRAG_PX = 4;                      // a press that moves further than this is a drag
const REDRAW_MS = 60;                   // see _comeBack()
const NEAR_PX = 100;                    // the main mouse moves less than this during a jump; also longer than GNOME's barriers
const MOVING_US = 300;                  // a jump that takes longer: assume that the main mouse moves, too
const GIVE_UP_US = 50000;               // give up waiting for a jump ...
const REST_US = 1000000;                // ... and leave the main pointer alone for this time
const DOUBT_US = 500000;                // see _penAt()

export default class SecondPointerExtension extends Extension {
    enable() {
        const seat = global.stage.context.get_backend().get_default_seat();
        this._mouse = seat.create_virtual_device(Clutter.InputDeviceType.POINTER_DEVICE);
        this._away = [0, 0];            // how far the main pointer is from its own place
        this._jump = null;              // our last jump, while it can still be under way: {from, to, start}
        this._restUntil = 0;
        this._ownWheel = null;          // the pen's last wheel step of its own: {node, pen, main, until}
        this._press = null;             // the press that the main pointer does for the pen
        this._lateSteps = 0;            // LATE: wheel steps for this visit or the next one
        this._timers = {};              // name -> id
        this._apps = new Map();         // process id -> {wheel, press}

        // A connection of its own. A sandboxed app that may show a tray icon can reach everything on GNOME Shell's main one.
        const flags = Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION;
        this._bus = Gio.DBusConnection.new_for_address_sync(Gio.dbus_address_get_for_bus_sync(Gio.BusType.SESSION, null), flags, null, null);
        this._object = Gio.DBusExportedObject.wrapJSObject(IFACE, this);
        this._object.export(this._bus, PATH);
        this._name = Gio.bus_own_name_on_connection(this._bus, NAME, Gio.BusNameOwnerFlags.NONE, null, null);
    }

    disable() {
        Gio.bus_unown_name(this._name);
        this._object.unexport();
        this._bus.close(null, null);
        this._endPress();
        this._comeBack();
        Object.keys(this._timers).forEach(name => this._stop(name));
        // No run_dispose() for the mouse: GNOME's input thread can still be busy with its last moves, and would crash.
        this._bus = this._object = this._mouse = this._apps = null;
    }

    // ---- calls from lefthand-mouse-pointer ----

    Scroll(node, steps) {
        const pen = this._penAt(node);
        if (!pen || !steps)
            return false;
        if (this._press?.down && this._press.node === node) {   // the main pointer is there already
            this._turnWheel(steps);
            return true;
        }
        const window = windowAt(pen), {wheel} = this._app(window);
        if (wheel === Wheel.LATE && this._timers.round) {
            this._lateSteps += steps;
            return true;
        }
        if (wheel === Wheel.PEN || !this._mainIsFree(window) || !this._goTo(pen)) {
            this._jumpIsDone();
            this._ownWheel = {node, pen, main: mainPlace(), until: GLib.get_monotonic_time() + DOUBT_US};
            return false;
        }
        if (wheel === Wheel.LATE) {
            this._lateSteps = steps;
            this._start('stay', NOTICE_MS, () => {
                this._turnWheel(this._lateSteps);
                this._lateSteps = 0;
                this._comeBackSoon();
            });
            this._start('round', ROUND_MS, () => {
                this._stop('round');
                this.Scroll(node, this._lateSteps);
            });
            return true;
        }
        this._turnWheel(steps);
        if (wheel === Wheel.STAY)
            this._comeBackSoon();
        else
            this._comeBack();
        return true;
    }

    // A press is not passed on yet: a short one becomes a click at Release, a moving one becomes a drag.
    Press(node, button) {
        const pen = this._penAt(node);
        if (!pen || this._press || ![1, 2, 3].includes(button) || !this._app(windowAt(pen)).press || !this._mainIsFree())
            return false;
        if (this._timers.stay)
            this._comeBack();
        this._press = {node, button, from: pen, at: null, down: false};
        this._start('follow', FOLLOW_MS, () => this._follow());
        return true;
    }

    Release(node, button) {
        if (this._press?.node !== node || this._press.button !== button)
            return false;
        this._follow();                 // the last few pixels
        if (this._press && !this._press.down)
            this._pressDown();
        this._endPress();
        return true;
    }

    // ---- the pen, and the app under it ----

    // Position of the second pointer that belongs to this device node; undefined when it is gone.
    _penAt(node) {
        let pen;
        global.stage.foreach_sprite((_stage, sprite) => {
            const device = sprite.sprite_device;
            if (device?.get_device_node() === node && device.get_vendor_id() === PEN_VENDOR)
                pen = sprite.get_coords();
            return !pen;
        });
        // GNOME reports the wheel of a pen at the place of the main pointer. Until the pen's next event it seems to be there.
        const own = this._ownWheel;
        if (pen && own?.node === node && GLib.get_monotonic_time() < own.until &&
            distance([pen.x, pen.y], own.main) < distance(mainPlace(), own.main) + 2)
            return own.pen;
        return pen;
    }

    _app(window) {
        const x11 = window?.get_client_type() === Meta.WindowClientType.X11;
        if (!window || !x11 && window.get_gtk_application_id())     // GNOME's own menus and top bar know pens, too
            return {wheel: Wheel.PEN};
        const pid = window.get_pid();
        if (!this._apps.has(pid))
            this._apps.set(pid, lookAtProcess(pid));
        const app = this._apps.get(pid);
        return x11 ? {wheel: app.x11Wheel} : app;                   // under X11 all programs take the clicks of a pen
    }

    // ---- the main pointer ----

    // Not while it drags something or a menu is open: then it belongs to the main mouse. The exception is
    // the open list or menu of an app with the pen on it.
    _mainIsFree(window = null) {
        const busy = global.stage.get_grab_actor() && window?.get_window_type() !== Meta.WindowType.DROPDOWN_MENU;
        return !busy && !mainHoldsButton();
    }

    // Whole pixels, rounded down: rounding up at the edge of a screen would cost a part of the way back.
    _goTo({x, y}) {
        if (GLib.get_monotonic_time() < this._restUntil || !this._jumpIsDone())
            return false;
        const from = mainPlace(), to = [Math.floor(x), Math.floor(y)], way = findWay(from, to);
        if (!way)
            return false;
        this._go(way, from, to);
        if (this._waitForJump(here => distance(here, to) < NEAR_PX))
            return true;

        this._jump = null;
        this._restUntil = GLib.get_monotonic_time() + REST_US;
        const here = mainPlace();
        if (distance(here, from) < NEAR_PX) {   // far too late, or a game holds the pointer: take it back without looking
            way.reverse().reduce((place, [dx, dy]) => this._move(-dx, -dy, place), to);
        } else {                                // something was in the way
            this._away = [this._away[0] + here[0] - to[0], this._away[1] + here[1] - to[1]];
            this._comeBack();
        }
        return false;
    }

    // Not while the main mouse holds a button. Its click has landed here, and moving on would drag something away.
    _comeBackSoon() {
        this._start('stay', STAY_MS, () => {
            if (!mainHoldsButton())
                this._comeBack();
        });
    }

    _comeBack() {
        this._stop('stay');
        if (this._away.some(d => d)) {
            const sure = this._jumpIsDone(), from = mainPlace();
            let to = [from[0] - this._away[0], from[1] - this._away[1]];
            if (sure)                   // when the main mouse has pushed on in the meantime, this can be off the screen
                to = toScreen(to);
            this._go(findWay(from, to) ?? [[to[0] - from[0], to[1] - from[1]]], from, to);
            this._away = [0, 0];
        }

        // The main arrow can keep the picture of the other app (such as a text beam) until its next move.
        this._start('redraw', REDRAW_MS, () => {
            this._stop('redraw');
            this._jump = null;
            const place = mainPlace(), step = isOnScreen([place[0] + 1, place[1]]) ? 1 : -1;
            this._move(-step, 0, this._move(step, 0, place));
        });
    }

    _go(way, from, to) {
        way.reduce((place, [dx, dy]) => this._move(dx, dy, place), from);
        this._jump = {from, to, start: GLib.get_monotonic_time()};
    }

    // GNOME's input thread does a jump a moment after we ask for it, normally 0.01 to 0.1 ms. What we ask for next comes
    // after it in any case. We look only to be sure that nothing stopped it, and to know the main pointer's own place.
    _waitForJump(isClose) {
        while (this._jump) {
            const here = mainPlace(), waited = GLib.get_monotonic_time() - this._jump.start;
            if (distance(here, this._jump.to) < 2 || waited > MOVING_US && isClose(here, this._jump))
                this._jump = null;
            else if (waited > GIVE_UP_US)
                return false;
            else if (waited > MOVING_US)
                GLib.usleep(100);
        }
        return true;
    }

    // From here on mainPlace() can be trusted. More than half the way is enough, because the main mouse can move, too.
    // After a short jump that says nothing, so there the time has to do.
    _jumpIsDone() {
        return this._waitForJump((here, {from, to}) => distance(from, to) < 2 * NEAR_PX || distance(here, from) > distance(from, to) / 2);
    }

    // Relative and in whole pixels, so that nothing gets lost when the main mouse moves at the same time. But in the layout
    // mode "physical" GNOME multiplies such moves by the scale of the screen, so there the pointer goes by its place.
    _move(dx, dy, [x, y]) {
        const now = GLib.get_monotonic_time(), physical = isPhysicalLayout();
        if (physical)
            this._mouse.notify_absolute_motion(now, x + dx, y + dy);
        // In that mode a move by nothing: without one after the move to a place, Qt programs under X11 miss the wheel.
        this._mouse.notify_relative_motion(now, physical ? 0 : dx, physical ? 0 : dy);
        this._away[0] += dx;
        this._away[1] += dy;
        return [x + dx, y + dy];
    }

    _turnWheel(steps) {
        const direction = steps > 0 ? Clutter.ScrollDirection.UP : Clutter.ScrollDirection.DOWN;
        for (let i = Math.min(Math.abs(steps), 20); i > 0; i--)
            this._mouse.notify_discrete_scroll(GLib.get_monotonic_time(), direction, Clutter.ScrollSource.WHEEL);
    }

    _button(state) {
        this._press.down = state === Clutter.ButtonState.PRESSED;
        this._mouse.notify_button(GLib.get_monotonic_time(), this._press.button, state);
    }

    // Now the main pointer really presses, at the place where the press began.
    _pressDown() {
        const press = this._press;
        if (this._mainIsFree() && this._goTo(press.from)) {
            press.at = press.from;
            this._button(Clutter.ButtonState.PRESSED);
        } else {
            this._endPress();
        }
    }

    // Starts the drag when the pen has moved far enough, then follows it.
    _follow() {
        const press = this._press, pen = this._penAt(press.node);
        if (!pen) {                     // unplugged or stopped in the middle of a press
            this._endPress();
            return;
        }
        if (!press.down && Math.hypot(pen.x - press.from.x, pen.y - press.from.y) >= DRAG_PX)
            this._pressDown();
        if (!press.down)
            return;
        const dx = Math.floor(pen.x) - Math.floor(press.at.x), dy = Math.floor(pen.y) - Math.floor(press.at.y);
        if (dx || dy) {
            this._jumpIsDone();
            const [x, y] = mainPlace();
            this._go([[dx, dy]], [x, y], [x + dx, y + dy]);
        }
        press.at = pen;
    }

    _endPress() {
        if (!this._press)
            return;
        this._stop('follow');
        if (this._press.down) {
            this._button(Clutter.ButtonState.RELEASED);
            this._comeBack();
        }
        this._press = null;
    }

    // ---- timers ----

    _start(name, ms, work) {
        this._stop(name);
        this._timers[name] = GLib.timeout_add(GLib.PRIORITY_HIGH, ms, () => {
            work();
            return GLib.SOURCE_CONTINUE;    // work() stops its own timer
        });
    }

    _stop(name) {
        if (this._timers[name])
            GLib.source_remove(this._timers[name]);
        delete this._timers[name];
    }
}

function windowAt({x, y}) {
    let actor = global.stage.get_actor_at_pos(Clutter.PickMode.REACTIVE, x, y);
    while (actor && !(actor instanceof Meta.WindowActor))
        actor = actor.get_parent();
    return actor?.get_meta_window();
}

// How a program takes the wheel, judged by the libraries it has loaded. Under X11 most programs know the wheel of a pen,
// because the X server turns it into the old kind of wheel events. The others only listen to the newer kind.
function lookAtProcess(pid) {
    const read = file => {
        try {
            return new TextDecoder().decode(GLib.file_get_contents(`/proc/${pid}/${file}`)[1]);
        } catch {
            return '';                  // the process has just ended, or is not ours
        }
    };
    if (read('comm').trim() === 'kitty')                            // the only one that also needs help with clicks
        return {wheel: Wheel.QUICK, x11Wheel: Wheel.LATE, press: true};
    const maps = read('maps');
    if (/libQt\dGui/.test(maps))        // before GTK: Qt loads GTK for its file dialogs
        return {wheel: Wheel.STAY, x11Wheel: Wheel.LATE};
    if (maps.includes('.pak'))          // Chromium, Electron
        return {wheel: Wheel.QUICK, x11Wheel: Wheel.PEN};
    if (/libgtk-\d/.test(maps))         // Firefox
        return {wheel: Wheel.PEN, x11Wheel: Wheel.PEN};
    return {wheel: Wheel.STAY, x11Wheel: Wheel.PEN};
}

function mainPlace() {
    return global.get_pointer().slice(0, 2);
}

function mainHoldsButton() {
    return Boolean(global.get_pointer()[2] & BUTTONS);
}

function isPhysicalLayout() {
    return Main.layoutManager.monitors.some(m => m.geometry_scale !== 1) && global.stage.peek_stage_views().every(view => view.get_scale() === 1);
}

function distance([ax, ay], [bx, by]) {
    return Math.hypot(ax - bx, ay - by);
}

// The nearest place on a screen, at least margin pixels away from the edges of that screen.
function toScreen(place, margin = 0) {
    const on = (m, gap) => [Math.clamp(place[0], m.x + gap, m.x + m.width - 1 - gap), Math.clamp(place[1], m.y + gap, m.y + m.height - 1 - gap)];
    const [nearest] = [...Main.layoutManager.monitors].sort((a, b) => distance(on(a, 0), place) - distance(on(b, 0), place));
    return nearest ? on(nearest, margin) : place;
}

function isOnScreen(place) {
    return distance(place, toScreen(place)) === 0;
}

// The legs of a jump, or null when there is no way.
// The last leg starts well inside the screen of the target. When the main mouse pushes on during the jump, GNOME then
// stops the pointer at the edge of that screen, and not at the edge of the screen where it comes from.
// No leg may touch one of GNOME's own pointer barriers: a jump into the hot corner would open the overview.
function findWay(from, to) {
    const {hotCorners, _rightPanelBarrier} = Main.layoutManager;
    const barriers = [_rightPanelBarrier, ...hotCorners.flatMap(c => [c?._horizontalBarrier, c?._verticalBarrier])].filter(b => b);
    const inside = toScreen(to, NEAR_PX), last = distance(inside, to) ? [inside, to] : [to];
    const detours = [from, to].flatMap(([x, y]) => [[x + NEAR_PX, y], [x - NEAR_PX, y], [x, y + NEAR_PX], [x, y - NEAR_PX]]).filter(isOnScreen);
    for (const stops of [last, ...detours.map(place => [place, ...last]), ...detours.map(place => [place, to])]) {
        const legs = stops.map((stop, i) => [i ? stops[i - 1] : from, stop]);
        if (!legs.some(([a, b]) => barriers.some(barrier => crosses(...a, ...b, barrier))))
            return legs.map(([a, b]) => [b[0] - a[0], b[1] - a[1]]);
    }
    return null;
}

// Does the line from a to b touch this barrier (a horizontal or vertical line)? A little wider than it is, to be safe.
function crosses(ax, ay, bx, by, {x1, y1, x2, y2}) {
    const [a, b, at, from, to, aside, bside] = x1 === x2 ? [ax, bx, x1, y1, y2, ay, by] : [ay, by, y1, x1, x2, ax, bx];
    if (Math.min(a, b) > at || Math.max(a, b) < at)
        return false;
    const side = a === b ? aside : aside + (bside - aside) * (at - a) / (b - a);
    return side >= from - 2 && side <= to + 2;
}
