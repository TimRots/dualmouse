% DUALMOUSE(1) dualmouse 0.2.0 | User Commands

# NAME

dualmouse - give a second mouse its own pointer on GNOME on Wayland

# SYNOPSIS

**dualmouse enable** [*SELECTOR*]

**dualmouse disable** [*SELECTOR* | **--all**]

**dualmouse** **status** | **doctor** | **list** | **--version**

**dualmouse swap** *COMMAND* [*OPTIONS*]

# DESCRIPTION

Use two mice in separate windows. Run pointer commands in your desktop
session without sudo. Your user needs access to the selected mouse and
write access to */dev/uinput*. The systemd user service remembers the
mouse by serial number or USB port and starts at login.

# COMMANDS

**enable** [*SELECTOR*]
: Click the mouse that should get its own pointer. Click again with the
  same mouse within 20 seconds of seeing the pointer to keep it. If the
  trial expires, the mouse returns to the main pointer.

**disable** [*SELECTOR* | **--all**]
: Return the mouse to the main pointer. If several mice have their own
  pointers, select one by name, ID, serial or port, or use **--all**.

**status**
: Show the state of each configured pointer.

**doctor**
: Check the session, installation, device access and active pointers.

**list**
: List readable mice and their selectors.

# SELECTORS

**--click**
: Choose by clicking a button (default for **enable**).

**--vidpid** *VVVV:PPPP*
: Select by USB vendor and product ID.

**--serial** *S*
: Select by serial number.

**--path** *IDPATH*
: Select by udev ID_PATH to tell identical mice apart.

**--name** *NAME*
: Select a mouse by its full name.

# LIMITATIONS

Most applications share a pointer within one window. The GNOME 51 extension
adds scrolling in kitty, Chromium and Qt applications after logging out and
back in once. While the second mouse scrolls in a Qt application, a click
from the main mouse can land in that application.

# BUTTON SWAPPING

**dualmouse swap** changes the buttons on a single mouse on X11 or Wayland.
Run **dualmouse swap --help** for the options. Changes require root.

    sudo dualmouse swap enable --click
    dualmouse swap status
    dualmouse swap doctor
    sudo dualmouse swap disable --all

# EXIT STATUS

0 success, 1 failed check, 2 usage error, 3 no matching device, 4 ambiguous
selector, 5 insufficient permissions, 6 swap verification failed, 7 invalid
device, 8 incompatible desktop, 9 no confirmation, 10 device busy.

# SEE ALSO

**udev**(7), **systemd.device**(5), **libinput**(1)

# AUTHORS

Tim Rots <tim.rots@protonmail.ch>.
