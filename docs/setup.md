# Setting up dualmouse

Use a GNOME session on Wayland with systemd. The second pointer needs a
mouse with a stable device link under `/dev/input/by-id` or `/dev/input/by-path`.

## Build dependencies

Install a C compiler, Make, pkg-config and development files for libinput
1.19 or later and libsystemd 246 or later. Pandoc builds the optional man page.

| Distribution | Command |
| --- | --- |
| Fedora | `sudo dnf install gcc make pkgconf-pkg-config libinput-devel systemd-devel` |
| Debian or Ubuntu | `sudo apt install build-essential pkg-config libinput-dev libsystemd-dev` |
| Arch | `sudo pacman -S --needed base-devel libinput systemd` |

Run `./install.sh` from the checkout as your desktop user. It asks for sudo
to install the files and reload system services. It leaves device permissions
unchanged.

## Device access

Run `dualmouse doctor` from a terminal in your desktop session. If
`/dev/uinput` is missing, load the module with `sudo modprobe uinput`.

`dualmouse list` shows the mice your user can read. Compare it with
`sudo dualmouse list` to identify a missing mouse by name and USB port.

For a temporary test, replace `eventN` with that mouse's event node. Grant
access only to your own account on a trusted machine. Write access to
`/dev/uinput` lets programs running as your user generate input events.

```sh
sudo setfacl -m "u:$USER:rw" /dev/input/eventN
sudo setfacl -m "u:$USER:rw" /dev/uinput
dualmouse doctor
dualmouse enable
```

These permissions expire when the device nodes are recreated. For a permanent
setup, ask your system administrator to grant access to the selected mouse and
`/dev/uinput` through your distribution's device policy.

## Using two windows

The included GNOME Shell extension targets GNOME 51. After the first
`dualmouse enable`, log out and back in to load it. It adds wheel support in
kitty, Chromium and Qt apps, plus clicking and text selection in kitty.

Most apps share a single pointer within a window. Only one pointer at a time
can move windows, use menus or drag and drop. While the second mouse scrolls
in a Qt app, that app can receive clicks from the main mouse.

## Identical mice

Keep a mouse without a serial number in the same USB port. If you move it,
run `dualmouse doctor` for the commands to change ports. You can also use
`dualmouse disable` and then `dualmouse enable` to choose again.

## Upgrading from lefthand-mouse

The systemd units, extension ID and udev rules keep their original names.
Existing services and settings carry over when you install from source into
the same prefix. Replace `lefthand-mouse pointer enable` with `dualmouse enable`.
For the old button commands, see [button swapping](swap.md).

## Removing a source installation

Run `./uninstall.sh` from the checkout in your desktop session. It turns off
your second pointers and removes system-wide button swaps and installed files.
On a shared computer, have other users run `dualmouse disable --all` first.
