/*
 * lefthand-mouse-pointer — give one mouse a pointer of its own.
 *
 * GNOME has one pointer for all mice, but it shows a separate pointer for every
 * drawing-tablet pen. So this program takes over one mouse (EVIOCGRAB) and passes
 * its movements, buttons and wheel on as a virtual pen (uinput).
 *
 * It runs as the desktop user, never as root. 'lefthand-mouse pointer run' starts
 * it with the user's mouse settings and prepares GNOME's two pen settings.
 *
 * With --gnome it also
 *   - waits until GNOME knows the pen, and starts on the top bar of the main screen;
 *   - asks the GNOME extension to scroll and click in apps that ignore pens;
 *   - gives the mouse back while another login session is on screen.
 * Without --gnome it only translates events, which is what tests/pointer.py uses. Do not
 * run it that way while GNOME is on screen, see wait_until_gnome_knows_pen().
 */

#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <libinput.h>
#include <linux/input.h>
#include <linux/uinput.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/signalfd.h>
#include <systemd/sd-bus.h>
#include <systemd/sd-daemon.h>
#include <systemd/sd-login.h>
#include <time.h>
#include <unistd.h>

/* Fallback only; the Makefile passes -DLHM_VERSION from the VERSION file.
 * 'make check-version' keeps this literal in sync. */
#ifndef LHM_VERSION
#define LHM_VERSION "0.2.0"
#endif

/* Exit codes, shared with the lefthand-mouse script. */
enum { E_OK = 0, E_FAIL = 1, E_USAGE = 2, E_ACCESS = 5, E_DESKTOP = 8, E_UNCONFIRMED = 9, E_BUSY = 10 };

/* The ids are ours: "LH". GNOME stores the pen's settings under VENDOR:PEN_PRODUCT,
 * and libinput looks up TOOL in the file that the script writes for libwacom. */
#define VENDOR 0x4c48
#define PEN_PRODUCT 0x0002
#define ALIVE_PRODUCT 0x0003
#define TOOL 0x4c4802

/* libinput turns a relative pen movement into pixels with a fixed factor. At 945
 * units per mm that factor is almost exactly 100 units per pixel. libinput refuses
 * axes that span more than INT32_MAX / 2. */
#define UNITS_PER_MM 945
#define UNITS_PER_PX (UNITS_PER_MM / (96 / 25.4 * 2.5))
#define AXIS_LIMIT 500000000

/* GNOME hides the main arrow 0.3 s after the last event of any mouse while a pen
 * is moving. ALIVE_EVERY keeps a margin below that; see keep_main_arrow(). */
#define ALIVE_EVERY_US 240000
#define ALIVE_APART_US 120000

#define GNOME_WAIT_US (10 * 1000000)
#define CALL_TIMEOUT_US 500000

#define EXT_NAME "lefthand_mouse.SecondPointer"                    /* bus name and interface */
#define EXT_PATH "/lefthand_mouse/SecondPointer"

enum button { LEFT, RIGHT, MIDDLE, N_BUTTONS };
static const uint32_t MOUSE_BUTTON[N_BUTTONS] = { BTN_LEFT, BTN_RIGHT, BTN_MIDDLE };
static const uint16_t PEN_BUTTON[N_BUTTONS] = { BTN_TOUCH, BTN_STYLUS, BTN_STYLUS2 };
static const uint32_t SHELL_BUTTON[N_BUTTONS] = { 1, 3, 2 };        /* GNOME counts left, middle, right */

struct screens { int32_t x, y; uint64_t fingerprint; };            /* main screen + "is the layout the same?" */

static struct {
    const char *mouse;
    double speed;
    bool gnome, natural_scroll, left_handed, middle_emulation;
    enum libinput_config_accel_profile profile;                     /* ..._NONE = libinput's default */
    int confirm_s;
} opt;

static struct {
    int signals;                                                    /* signalfd for SIGTERM/SIGINT/SIGHUP */
    int pen, alive;                                                 /* uinput devices, -1 = none */
    char pen_node[64];
    double x, y;                                                    /* pen position in units */
    int64_t last_alive, last_move;
    int alive_sign;
    int wheel;                                                      /* part of a wheel step, in 1/120 */
    int nudge;                                                      /* see pen_wheel() */
    bool borrowed[N_BUTTONS];                                       /* this press was handed to the extension */
    int grab_error;
    sd_bus *bus;                                                    /* the session's bus: GNOME */
    sd_bus *system;                                                 /* the system bus: logind */
    bool layout_changed;
    bool on_screen;                                                 /* our login session is the one on screen */
    bool switched;                                                  /* that changed, see wait_for_screen() */
} st = { .signals = -1, .pen = -1, .alive = -1, .alive_sign = 1, .nudge = 1 };

/* ---- small helpers ------------------------------------------------------ */

static int64_t now_us(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000000 + t.tv_nsec / 1000;
}

/* One line for the log, and the same line for 'systemctl status' / 'lefthand-mouse status'. */
static void status(const char *text) {
    fprintf(stderr, "%s\n", text);
    sd_notifyf(0, "STATUS=%s", text);
}

/* Reads what logind has announced; on_session_change() takes note of it. */
static void look_for_switch(void) {
    int r = 0;
    while (st.system && (r = sd_bus_process(st.system, NULL)) > 0) {}
    if (r >= 0) return;
    st.system = sd_bus_unref(st.system);
    st.on_screen = true;                                            /* unknown counts as yes */
}

/* Sleeps, but not through a stop signal or a change of the session on screen. Returns true
 * when one of them came. The stop signal is never read: every later call returns at once. */
static bool interrupted(int ms) {
    int64_t end = now_us() + ms * (int64_t)1000;
    for (int64_t left = end - now_us();; left = end - now_us()) {
        struct pollfd p[] = { { .fd = st.signals, .events = POLLIN },
                              { .fd = st.system ? sd_bus_get_fd(st.system) : -1, .events = POLLIN } };
        poll(p, 2, left > 0 ? (int)((left + 999) / 1000) : 0);
        if (p[1].revents) look_for_switch();
        if (p[0].revents || st.switched) return true;
        if (left <= 0) return false;
    }
}

/* ---- virtual devices ----------------------------------------------------- */

struct axis { uint16_t code; int32_t min, max, resolution; };

/* All lists end with -1 (codes) or resolution -1 (axes). Returns the uinput fd. */
static int create_device(const char *name, uint16_t product, const int *keys, const int *rels, const struct axis *axes) {
    int fd = open("/dev/uinput", O_WRONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return -1;
    struct uinput_setup us = { .id = { .bustype = BUS_VIRTUAL, .vendor = VENDOR, .product = product, .version = 1 } };
    snprintf(us.name, sizeof us.name, "%s", name);

    bool ok = ioctl(fd, UI_SET_EVBIT, EV_KEY) == 0 && ioctl(fd, UI_SET_EVBIT, EV_REL) == 0 &&
              (!axes || ioctl(fd, UI_SET_EVBIT, EV_ABS) == 0);
    for (; ok && *keys >= 0; keys++) ok = ioctl(fd, UI_SET_KEYBIT, *keys) == 0;
    for (; ok && *rels >= 0; rels++) ok = ioctl(fd, UI_SET_RELBIT, *rels) == 0;
    for (; ok && axes && axes->resolution >= 0; axes++) {
        struct uinput_abs_setup a = { .code = axes->code,
            .absinfo = { .minimum = axes->min, .maximum = axes->max, .resolution = axes->resolution } };
        ok = ioctl(fd, UI_ABS_SETUP, &a) == 0 && ioctl(fd, UI_SET_PROPBIT, INPUT_PROP_POINTER) == 0;
    }
    if (ok && ioctl(fd, UI_DEV_SETUP, &us) == 0 && ioctl(fd, UI_DEV_CREATE) == 0) return fd;
    int e = errno;
    close(fd);
    errno = e;
    return -1;
}

/* The /dev/input/event* name of a device made by create_device(). */
static bool device_node(int fd, char *node, size_t size) {
    char sysname[32] = "", dir[96];
    if (ioctl(fd, UI_GET_SYSNAME(sizeof sysname), sysname) < 0) return false;
    snprintf(dir, sizeof dir, "/sys/devices/virtual/input/%s", sysname);
    DIR *d = opendir(dir);
    if (!d) return false;
    bool found = false;
    for (struct dirent *e; !found && (e = readdir(d));)
        if (!strncmp(e->d_name, "event", 5))
            found = snprintf(node, size, "/dev/input/%s", e->d_name) < (int)size;
    closedir(d);
    return found;
}

struct ev { uint16_t type, code; int32_t value; };

/* Writes one frame: the events plus SYN_REPORT. when_us = 0 lets the kernel stamp it. */
static void emit(int fd, int64_t when_us, const struct ev *ev, int n) {
    if (fd == st.pen && st.switched) return;                        /* see wait_for_screen() */
    struct input_event out[8] = {0};
    for (int i = 0; i <= n; i++) {
        out[i].input_event_sec = when_us / 1000000;
        out[i].input_event_usec = when_us % 1000000;
        if (i < n) { out[i].type = ev[i].type; out[i].code = ev[i].code; out[i].value = ev[i].value; }
    }
    size_t size = (n + 1) * sizeof out[0];
    if (write(fd, out, size) != (ssize_t)size) fprintf(stderr, "uinput write: %s\n", strerror(errno));
}
#define EMIT(fd, when, ...) do { \
        const struct ev frame[] = { __VA_ARGS__ }; \
        emit(fd, when, frame, sizeof frame / sizeof frame[0]); \
    } while (0)

static void destroy_devices(void) {
    int *fds[] = { &st.pen, &st.alive };
    for (int i = 0; i < 2; i++) {
        if (*fds[i] < 0) continue;
        ioctl(*fds[i], UI_DEV_DESTROY);
        close(*fds[i]);
        *fds[i] = -1;
    }
}

static bool create_devices(const char *mouse_name) {
    static const int pen_keys[] = { BTN_TOOL_PEN, BTN_TOUCH, BTN_STYLUS, BTN_STYLUS2, -1 };
    static const int pen_rels[] = { REL_WHEEL, -1 };
    static const struct axis pen_axes[] = {
        { ABS_X, -AXIS_LIMIT, AXIS_LIMIT, UNITS_PER_MM }, { ABS_Y, -AXIS_LIMIT, AXIS_LIMIT, UNITS_PER_MM },
        /* Without a tilt libinput takes the pen for a resting hand and mutes a touchscreen near it. */
        { ABS_TILT_X, -64, 63, 57 }, { ABS_TILT_Y, -64, 63, 57 },
        { ABS_MISC, 0, 0xffffff, 0 }, { 0, 0, 0, -1 } };
    static const int alive_keys[] = { BTN_LEFT, BTN_RIGHT, BTN_MIDDLE, -1 };
    static const int alive_rels[] = { REL_X, REL_Y, -1 };
    char name[UINPUT_MAX_NAME_SIZE];

    /* Names start with "Lefthand ", so that 'lefthand-mouse list' does not offer them. */
    snprintf(name, sizeof name, "Lefthand pointer (%.55s)", mouse_name);
    st.pen = create_device(name, PEN_PRODUCT, pen_keys, pen_rels, pen_axes);
    if (st.pen >= 0) st.alive = create_device("Lefthand pointer (keeps the main arrow)", ALIVE_PRODUCT, alive_keys, alive_rels, NULL);
    if (st.pen < 0 || st.alive < 0 || !device_node(st.pen, st.pen_node, sizeof st.pen_node)) {
        int e = errno;
        fprintf(stderr, "cannot create a virtual device through /dev/uinput: %s\n", strerror(e));
        destroy_devices();
        errno = e;                                                  /* the caller picks the exit code by it */
        return false;
    }
    st.x = st.y = 0;
    st.wheel = 0;
    memset(st.borrowed, 0, sizeof st.borrowed);
    return true;
}

/* ---- the pen ------------------------------------------------------------- */

/* Call before every pen event. A tiny mouse of our own takes one step forth and one
 * back, so that GNOME does not hide the main arrow. The two steps are stamped 120 ms
 * apart: then libinput gives both the same acceleration and the arrow does not drift. */
static void keep_main_arrow(void) {
    int64_t now = now_us();
    if (now - st.last_alive < ALIVE_EVERY_US) return;
    st.last_alive = now;
    st.alive_sign = -st.alive_sign;
    EMIT(st.alive, now - ALIVE_APART_US, { EV_REL, REL_X, st.alive_sign });
    EMIT(st.alive, now, { EV_REL, REL_X, -st.alive_sign });
}

static void pen_enter(void) {
    EMIT(st.pen, 0, { EV_KEY, BTN_TOOL_PEN, 1 }, { EV_ABS, ABS_X, (int32_t)lround(st.x) }, { EV_ABS, ABS_Y, (int32_t)lround(st.y) },
         { EV_ABS, ABS_TILT_X, 10 }, { EV_ABS, ABS_TILT_Y, 10 }, { EV_ABS, ABS_MISC, TOOL });
}

static void pen_leave(void) {
    EMIT(st.pen, 0, { EV_KEY, BTN_TOOL_PEN, 0 });
    EMIT(st.pen, 0, { EV_ABS, ABS_MISC, 0 });       /* so that the next enter sends the tool number again */
}

/* GNOME uses only the differences, so pushing against a screen edge makes the numbers
 * grow. Start again from 0 long before the end of the axis: at rest when possible,
 * because over some apps (kitty) the arrow is gone until it reaches another window. */
static void keep_in_range(int64_t now) {
    double far = fmax(fabs(st.x), fabs(st.y));
    if (far < (now - st.last_move > 5 * 1000000 ? AXIS_LIMIT * 0.5 : AXIS_LIMIT * 0.95)) return;
    pen_leave();
    st.x = st.y = 0;
    pen_enter();
}

static void pen_move(double dx, double dy) {
    int64_t now = now_us();
    keep_main_arrow();
    keep_in_range(now);
    st.last_move = now;
    st.x += dx * UNITS_PER_PX;
    st.y += dy * UNITS_PER_PX;
    EMIT(st.pen, 0, { EV_ABS, ABS_X, (int32_t)lround(st.x) }, { EV_ABS, ABS_Y, (int32_t)lround(st.y) });
}

/* One frame per step, because GNOME counts frames. Then a move of 1/100 pixel: libinput
 * repeats the last step with every button event until the pen moves, so without it a
 * click would scroll, too. */
static void pen_wheel(int up) {
    for (int i = abs(up); i > 0; i--) EMIT(st.pen, 0, { EV_REL, REL_WHEEL, up > 0 ? 1 : -1 });
    st.x += st.nudge;
    st.nudge = -st.nudge;
    EMIT(st.pen, 0, { EV_ABS, ABS_X, (int32_t)lround(st.x) });
}

/* ---- GNOME --------------------------------------------------------------- */

/* Calls the extension. Returns 1 = done, 0 = not done (no extension, or it says no),
 * -1 = no answer in time: GNOME is busy and will still do it later. */
static int ask_extension(const char *method, char type, int32_t value) {
    if (!st.bus) return 0;
    sd_bus_message *call = NULL, *reply = NULL;
    sd_bus_error error = SD_BUS_ERROR_NULL;
    int done = 0;
    int r = sd_bus_message_new_method_call(st.bus, &call, EXT_NAME, EXT_PATH, EXT_NAME, method);
    if (r >= 0) r = sd_bus_message_append(call, "s", st.pen_node);
    if (r >= 0) r = sd_bus_message_append_basic(call, type, &value);
    if (r >= 0) r = sd_bus_call(st.bus, call, CALL_TIMEOUT_US, &error, &reply);
    look_for_switch();                                              /* that may have taken a while */
    if (r >= 0) r = sd_bus_message_read(reply, "b", &done);
    if (r == -ETIMEDOUT || sd_bus_error_has_names(&error, SD_BUS_ERROR_NO_REPLY, SD_BUS_ERROR_TIMEOUT)) done = -1;
    else if (r < 0) done = 0;
    sd_bus_error_free(&error);
    sd_bus_message_unref(call);
    sd_bus_message_unref(reply);
    return done;
}

/* Position of the main screen, and a number that changes with the screen layout. */
static bool read_screens(struct screens *s) {
    sd_bus_message *m = NULL;
    *s = (struct screens){ .fingerprint = 1469598103934665603u };
    int r = sd_bus_call_method(st.bus, "org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig",
                               "org.gnome.Mutter.DisplayConfig", "GetCurrentState", NULL, &m, "");
    if (r >= 0) r = sd_bus_message_skip(m, "ua((ssss)a(siiddada{sv})a{sv})");
    if (r >= 0) r = sd_bus_message_enter_container(m, 'a', "(iiduba(ssss)a{sv})");
    while (r >= 0 && (r = sd_bus_message_enter_container(m, 'r', "iiduba(ssss)a{sv}")) > 0) {
        struct { int32_t x, y; double scale; uint32_t transform; int primary; } l = {0};
        r = sd_bus_message_read(m, "iidub", &l.x, &l.y, &l.scale, &l.transform, &l.primary);
        if (r >= 0) r = sd_bus_message_skip(m, "a(ssss)a{sv}");
        if (r >= 0) r = sd_bus_message_exit_container(m);
        if (l.primary) { s->x = l.x; s->y = l.y; }
        for (size_t i = 0; i < sizeof l; i++) s->fingerprint = (s->fingerprint ^ ((unsigned char *)&l)[i]) * 1099511628211u;
    }
    sd_bus_message_unref(m);
    return r >= 0;
}

static int on_monitors_changed(sd_bus_message *m, void *data, sd_bus_error *error) {
    (void)m; (void)data; (void)error;
    st.layout_changed = true;
    return 0;
}

/* The pen must not do anything before GNOME knows it. GNOME applies the setting "relative"
 * in the step in which it learns the pen: a movement sent earlier would count as an
 * absolute position. And GNOME 51 crashes when a pen comes near before that step and
 * goes away after it.
 *
 * GNOME can only be asked about a device number. Our last pen often had the same one, and
 * a busy GNOME may not have noticed yet that it is gone. So GNOME has to say "unknown"
 * first. If it never does, it was just quick: 25 answers later it is up to date for sure. */
static int wait_until_gnome_knows_pen(void) {
    int64_t end = now_us() + GNOME_WAIT_US;
    bool was_unknown = false, late = false;
    for (int known = 0;;) {
        sd_bus_error error = SD_BUS_ERROR_NULL;
        int r = sd_bus_call_method(st.bus, "org.gnome.Mutter.InputMapping", "/org/gnome/Mutter/InputMapping",
                                   "org.gnome.Mutter.InputMapping", "GetDeviceMapping", &error, NULL, "o", st.pen_node);
        bool gnome = r >= 0 || !sd_bus_error_has_names(&error, SD_BUS_ERROR_SERVICE_UNKNOWN, SD_BUS_ERROR_NAME_HAS_NO_OWNER);
        const char *answer = error.message ? error.message : "";
        known = r >= 0 || strstr(answer, "Device is not mapped") ? known + 1 : 0;
        if (strstr(answer, "Device does not exist")) was_unknown = true;
        sd_bus_error_free(&error);
        if (known > (was_unknown ? 0 : 25)) return E_OK;
        if (now_us() > end && !gnome) {
            fprintf(stderr, "this session does not run GNOME\n");
            return E_DESKTOP;
        }
        if (now_us() > end && !late) {                              /* e.g. a remote login: GNOME runs without any devices */
            status("STARTING (GNOME does not show the pen yet)");
            late = true;
        }
        if (interrupted(late ? 1000 : 20)) return E_FAIL;
    }
}

/* The top bar gives the pen its arrow (an app like kitty never does), and the glide
 * down catches the eye. Returns false when the program has to stop. */
static bool appear(const struct screens *s) {
    keep_main_arrow();
    pen_move(s->x + 480, s->y + 12);
    for (int i = 0; i < 3; i++) {
        if (interrupted(20)) return false;
        pen_move(1, 0);
    }
    for (int i = 0; i < 60; i++) {
        if (interrupted(8)) return false;
        pen_move(0, 5);
    }
    return true;
}

/* ---- the session on screen ------------------------------------------------ */

static int on_session_change(sd_bus_message *m, void *data, sd_bus_error *error) {
    (void)data; (void)error;
    const char *name;
    int r = sd_bus_message_skip(m, "s");
    if (r >= 0) r = sd_bus_message_enter_container(m, 'a', "{sv}");
    while (r >= 0 && (r = sd_bus_message_enter_container(m, 'e', "sv")) > 0) {
        r = sd_bus_message_read(m, "s", &name);
        if (r >= 0 && !strcmp(name, "Active")) {
            int active = true;
            r = sd_bus_message_read(m, "v", "b", &active);
            st.on_screen = active;
            st.switched = true;
        } else if (r >= 0) {
            r = sd_bus_message_skip(m, "v");
        }
        if (r >= 0) r = sd_bus_message_exit_container(m);
    }
    return 0;
}

/* Asks logind to tell when our session leaves the screen or comes back: the signal that
 * GNOME acts on, too. Without logind there is only one session. */
static void watch_session(void) {
    char *session = NULL, *path = NULL;
    st.on_screen = true;
    if (sd_uid_get_display(getuid(), &session) < 0) return;
    if (sd_bus_open_system(&st.system) < 0 || sd_bus_path_encode("/org/freedesktop/login1/session", session, &path) < 0 ||
        sd_bus_match_signal(st.system, NULL, "org.freedesktop.login1", path, "org.freedesktop.DBus.Properties",
                            "PropertiesChanged", on_session_change, NULL) < 0)
        fprintf(stderr, "cannot see when another session comes on screen\n");
    else st.on_screen = sd_session_is_active(session) != 0;
    free(path);
    free(session);
}

/* Waits until our session is on screen. While it is not, GNOME lets go of all input devices,
 * and later it adds them again. A pen that is in use at that moment can crash it, see
 * wait_until_gnome_knows_pen(). So after a switch the old pen keeps quiet and goes away, and
 * the new one waits until no other switch came for 0.3 s. Returns false on a stop signal. */
static bool wait_for_screen(void) {
    bool said = false;
    while (st.switched || !st.on_screen) {
        if (!st.on_screen && !said) status("PAUSED (another session is on screen)");
        said |= !st.on_screen;
        st.switched = false;
        if (interrupted(st.on_screen ? 300 : 60000) && !st.switched) return false;
    }
    return true;
}

/* ---- the mouse ------------------------------------------------------------ */

/* 1 = a button of this mouse is held, 0 = none, -1 = error. */
static int button_held(int fd) {
    unsigned char keys[KEY_MAX / 8 + 1] = {0};
    if (ioctl(fd, EVIOCGKEY(sizeof keys), keys) < 0) return -1;
    for (size_t i = 0; i < sizeof keys; i++)
        if (keys[i]) return 1;
    return 0;
}

/* libinput opens the mouse through this. Takes it over at a moment when no button is
 * held: otherwise GNOME would see a press and never the release. It looks before and after,
 * because a button can go down or up at that very moment. */
static int open_mouse(const char *path, int flags, void *data) {
    (void)data;
    int fd = open(path, flags | O_CLOEXEC);
    if (fd < 0) { st.grab_error = errno; return -errno; }
    for (;;) {
        int busy = button_held(fd);
        if (!busy && !(busy = ioctl(fd, EVIOCGRAB, 1)) && !(busy = button_held(fd))) return fd;
        if (busy < 0) { st.grab_error = errno; break; }
        ioctl(fd, EVIOCGRAB, 0);
        if (interrupted(20)) { st.grab_error = EINTR; break; }
    }
    close(fd);
    return -st.grab_error;
}

static void close_mouse(int fd, void *data) {
    (void)data;
    close(fd);                                                      /* also ends the grab */
}

static void log_libinput(struct libinput *li, enum libinput_log_priority priority, const char *format, va_list args) {
    (void)li;
    if (priority >= LIBINPUT_LOG_PRIORITY_ERROR) vfprintf(stderr, format, args);
}

static struct libinput *take_mouse(void) {
    static const struct libinput_interface files = { .open_restricted = open_mouse, .close_restricted = close_mouse };
    struct libinput *li = libinput_path_create_context(&files, NULL);
    if (!li) return NULL;
    libinput_log_set_handler(li, log_libinput);
    st.grab_error = 0;
    struct libinput_device *mouse = libinput_path_add_device(li, opt.mouse);
    if (!mouse || !libinput_device_has_capability(mouse, LIBINPUT_DEVICE_CAP_POINTER)) {
        if (!st.grab_error) st.grab_error = ENODEV;
        libinput_unref(li);
        return NULL;
    }
    /* The same settings that GNOME gives to a mouse, so that both pointers feel the same. */
    if (opt.profile != LIBINPUT_CONFIG_ACCEL_PROFILE_NONE) libinput_device_config_accel_set_profile(mouse, opt.profile);
    libinput_device_config_accel_set_speed(mouse, opt.speed);
    libinput_device_config_scroll_set_natural_scroll_enabled(mouse, opt.natural_scroll);
    libinput_device_config_left_handed_set(mouse, opt.left_handed);
    libinput_device_config_middle_emulation_set_enabled(mouse, opt.middle_emulation
        ? LIBINPUT_CONFIG_MIDDLE_EMULATION_ENABLED : LIBINPUT_CONFIG_MIDDLE_EMULATION_DISABLED);
    return li;
}

/* ---- events --------------------------------------------------------------- */

static void on_button(enum button b, bool down) {
    keep_main_arrow();
    if (down) {
        /* No answer in time: the extension will still press, so it must also get the release. */
        st.borrowed[b] = ask_extension("Press", 'u', SHELL_BUTTON[b]) != 0;
        if (st.borrowed[b]) return;
    } else if (st.borrowed[b]) {
        st.borrowed[b] = false;
        ask_extension("Release", 'u', SHELL_BUTTON[b]);
        return;
    }
    EMIT(st.pen, 0, { EV_KEY, PEN_BUTTON[b], down });
}

/* v120: a full wheel step is 120, down is positive. The pen only knows full steps, up is positive. */
static void on_wheel(double v120) {
    if ((v120 > 0) != (st.wheel > 0)) st.wheel = 0;
    st.wheel += (int)v120;
    int up = -(st.wheel / 120);
    if (!up) return;
    st.wheel %= 120;
    keep_main_arrow();
    if (ask_extension("Scroll", 'i', up) == 0) pen_wheel(up);
}

enum outcome { STOP, MOUSE_GONE, OFF_SCREEN, NEW_LAYOUT, UNCONFIRMED };

/* Passes events on until something ends it. */
static enum outcome follow_mouse(struct libinput *li, const struct screens *screens) {
    int64_t confirm_until = opt.confirm_s ? now_us() + opt.confirm_s * (int64_t)1000000 : 0;
    int swallow = -1;                                               /* button of the confirming click */
    status(confirm_until ? "TRIAL (click once to keep it)" : "ON");

    while (!st.switched) {
        struct pollfd p[] = {
            { .fd = st.signals, .events = POLLIN },
            { .fd = libinput_get_fd(li), .events = POLLIN },
            { .fd = st.system ? sd_bus_get_fd(st.system) : -1, .events = POLLIN },
            { .fd = st.bus ? sd_bus_get_fd(st.bus) : -1, .events = POLLIN },
        };
        int wait = -1;
        if (confirm_until) {
            int64_t left = confirm_until - now_us();
            if (left <= 0) return UNCONFIRMED;
            wait = (int)(left / 1000) + 1;
        }
        if (poll(p, sizeof p / sizeof p[0], wait) < 0 && errno != EINTR) return STOP;
        if (p[0].revents) return STOP;

        if (p[2].revents) look_for_switch();
        if (st.bus) {
            int r;
            while ((r = sd_bus_process(st.bus, NULL)) > 0) {}
            if (r < 0) return STOP;                                 /* the session bus is gone: the session ends */
            if (st.layout_changed) {
                struct screens now;
                st.layout_changed = false;
                if (read_screens(&now) && now.fingerprint != screens->fingerprint) return NEW_LAYOUT;
            }
        }

        libinput_dispatch(li);
        for (struct libinput_event *e; !interrupted(0) && (e = libinput_get_event(li)); libinput_event_destroy(e)) {
            struct libinput_event_pointer *pe;
            switch (libinput_event_get_type(e)) {
            case LIBINPUT_EVENT_POINTER_MOTION:
                pe = libinput_event_get_pointer_event(e);
                pen_move(libinput_event_pointer_get_dx(pe), libinput_event_pointer_get_dy(pe));
                break;
            case LIBINPUT_EVENT_POINTER_BUTTON: {
                pe = libinput_event_get_pointer_event(e);
                bool down = libinput_event_pointer_get_button_state(pe) == LIBINPUT_BUTTON_STATE_PRESSED;
                int b = 0;
                while (b < N_BUTTONS && libinput_event_pointer_get_button(pe) != MOUSE_BUTTON[b]) b++;
                if (b == N_BUTTONS) break;                          /* side buttons: a pen has none */
                if (confirm_until && down) {
                    confirm_until = 0;
                    opt.confirm_s = 0;                              /* for later rounds, too */
                    swallow = b;
                    status("ON");
                } else if (b == swallow && !down) {
                    swallow = -1;
                } else if (!confirm_until) {
                    on_button(b, down);
                }
                break;
            }
            case LIBINPUT_EVENT_POINTER_SCROLL_WHEEL:
                pe = libinput_event_get_pointer_event(e);
                if (libinput_event_pointer_has_axis(pe, LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL))
                    on_wheel(libinput_event_pointer_get_scroll_value_v120(pe, LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL));
                break;
            case LIBINPUT_EVENT_DEVICE_REMOVED:
                libinput_event_destroy(e);
                return MOUSE_GONE;
            default:
                break;
            }
        }
    }
    return OFF_SCREEN;
}

/* ---- main ------------------------------------------------------------------ */

/* One round: make the pen, let it appear, take the mouse, pass events on, give everything back. */
static int run_once(const char *mouse_name, enum outcome *outcome) {
    struct screens screens = {0};
    *outcome = STOP;
    /* GNOME answers this after it has handled all that came before, like a switch of sessions. */
    bool layout_known = opt.gnome && read_screens(&screens);
    if (!create_devices(mouse_name)) return errno == EACCES || errno == EPERM ? E_ACCESS : E_FAIL;
    if (opt.gnome) {
        int r = wait_until_gnome_knows_pen();
        if (interrupted(0)) return E_OK;
        if (r != E_OK) return r;
        if (!layout_known) fprintf(stderr, "cannot read the screen layout; the pointer starts at the top left\n");
    }
    /* libinput removes a pen that does not move after 50 ms, until it has seen it leave once. */
    pen_enter();
    if (interrupted(20)) return E_OK;
    pen_leave();
    if (interrupted(20)) return E_OK;
    pen_enter();
    if (opt.gnome && !appear(&screens)) return E_OK;

    struct libinput *li = take_mouse();
    if (!li) {
        int e = st.grab_error;
        if (e == EINTR) return E_OK;
        fprintf(stderr, "cannot take over %s: %s\n", opt.mouse, strerror(e));
        return e == EBUSY ? E_BUSY : e == EACCES || e == EPERM ? E_ACCESS : E_FAIL;
    }
    fprintf(stderr, "\"%s\" (%s) has its own pointer, pen %s\n", mouse_name, opt.mouse, st.pen_node);
    *outcome = follow_mouse(li, &screens);
    libinput_unref(li);                                             /* closes the mouse: back to normal */
    return *outcome == UNCONFIRMED ? E_UNCONFIRMED : E_OK;
}

static int run(void) {
    char mouse_name[128] = "mouse";
    int fd = open(opt.mouse, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "cannot open %s: %s\n", opt.mouse, strerror(errno));
        return errno == EACCES ? E_ACCESS : E_FAIL;
    }
    ioctl(fd, EVIOCGNAME(sizeof mouse_name - 1), mouse_name);
    close(fd);

    if (opt.gnome) {
        if (sd_bus_open_user(&st.bus) < 0) {
            fprintf(stderr, "no session bus: start this inside the desktop session\n");
            return E_DESKTOP;
        }
        sd_bus_match_signal(st.bus, NULL, "org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig",
                            "org.gnome.Mutter.DisplayConfig", "MonitorsChanged", on_monitors_changed, NULL);
        watch_session();
    }

    int code = E_OK;
    enum outcome outcome;
    do {
        if (opt.gnome && !wait_for_screen()) break;
        code = run_once(mouse_name, &outcome);
        destroy_devices();
        if (outcome == STOP && st.switched) outcome = OFF_SCREEN;
        if (outcome == NEW_LAYOUT || outcome == OFF_SCREEN) fprintf(stderr, "starting again: the screens or the session changed\n");
    } while (outcome == NEW_LAYOUT || outcome == OFF_SCREEN);

    fprintf(stderr, "stopped; the mouse works as before\n");
    sd_bus_flush_close_unref(st.system);
    sd_bus_flush_close_unref(st.bus);
    return code;
}

static int usage(const char *self) {
    fprintf(stderr,
        "lefthand-mouse-pointer %s\n"
        "usage: %s [options] /dev/input/eventN\n"
        "  --gnome                 work inside a GNOME session on Wayland\n"
        "  --confirm SECONDS       stop with exit code 9 unless the mouse is clicked in time\n"
        "  --speed -1..1           pointer speed\n"
        "  --accel default|flat|adaptive\n"
        "  --natural-scroll   --left-handed   --middle-emulation\n"
        "'lefthand-mouse pointer enable' does all of this for you.\n", LHM_VERSION, self);
    return E_USAGE;
}

int main(int argc, char **argv) {
    enum { GNOME = 1, CONFIRM, SPEED, ACCEL, NATURAL, LEFTY, MIDDLE_EMU, SHOW_VERSION };
    static const struct option options[] = {
        { "gnome", no_argument, NULL, GNOME },             { "confirm", required_argument, NULL, CONFIRM },
        { "speed", required_argument, NULL, SPEED },       { "accel", required_argument, NULL, ACCEL },
        { "natural-scroll", no_argument, NULL, NATURAL },  { "left-handed", no_argument, NULL, LEFTY },
        { "middle-emulation", no_argument, NULL, MIDDLE_EMU }, { "version", no_argument, NULL, SHOW_VERSION },
        { 0, 0, 0, 0 } };
    for (int c; (c = getopt_long(argc, argv, "V", options, NULL)) != -1;) {
        char *end = "";
        switch (c) {
        case GNOME:      opt.gnome = true; break;
        case CONFIRM:    opt.confirm_s = (int)strtol(optarg, &end, 10); if (opt.confirm_s < 1 || opt.confirm_s > 600) end = "x"; break;
        case SPEED:      opt.speed = strtod(optarg, &end); if (!(fabs(opt.speed) <= 1)) end = "x"; break;
        case ACCEL:
            if (!strcmp(optarg, "flat")) opt.profile = LIBINPUT_CONFIG_ACCEL_PROFILE_FLAT;
            else if (!strcmp(optarg, "adaptive")) opt.profile = LIBINPUT_CONFIG_ACCEL_PROFILE_ADAPTIVE;
            else if (strcmp(optarg, "default")) end = "x";
            break;
        case NATURAL:    opt.natural_scroll = true; break;
        case LEFTY:      opt.left_handed = true; break;
        case MIDDLE_EMU: opt.middle_emulation = true; break;
        case SHOW_VERSION: case 'V': printf("lefthand-mouse-pointer %s\n", LHM_VERSION); return E_OK;
        default:         return usage(argv[0]);
        }
        if (*end) return usage(argv[0]);
    }
    if (optind != argc - 1) return usage(argv[0]);
    opt.mouse = argv[optind];

    sigset_t set;
    sigemptyset(&set);
    sigaddset(&set, SIGTERM);
    sigaddset(&set, SIGINT);
    sigaddset(&set, SIGHUP);
    sigprocmask(SIG_BLOCK, &set, NULL);
    st.signals = signalfd(-1, &set, SFD_CLOEXEC | SFD_NONBLOCK);
    if (st.signals < 0) { perror("signalfd"); return E_FAIL; }
    return run();
}
