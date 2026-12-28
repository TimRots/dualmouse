# Swap buttons on one mouse

`dualmouse swap` exchanges the left and right buttons on one mouse on X11
or Wayland. It works independently of the second pointer. Leave GNOME's
global left-handed setting off to avoid swapping the buttons twice.

```sh
dualmouse list
sudo dualmouse swap enable --click
dualmouse swap status
sudo dualmouse swap disable --click
```

Click the mouse when prompted. Changes apply immediately and persist across
reboots. If the second pointer already has control of the mouse, use a
selector from `dualmouse list` instead of clicking.

## Choose a mouse

| Selector | When to use it |
| --- | --- |
| `--click` | Choose by clicking a button (default) |
| `--serial S` | Follow one mouse across USB ports |
| `--path IDPATH` | Choose a USB port for identical mice |
| `--vidpid 046d:c077` | Choose the only connected mouse of that model |
| `--name "Device name"` | Choose a device with a unique name |

A mouse without a serial number can match every mouse of its model.
Use `--pin-port` to keep the swap on one port and `--label left-desk`
to make the device easy to recognize in `dualmouse swap status`.

## Check or repair a swap

```sh
dualmouse swap enable --click --dry-run
dualmouse swap doctor
sudo dualmouse swap doctor --fix
sudo dualmouse swap reapply
sudo dualmouse swap disable --all
```

The dry run prints the udev rule without saving it. If you move a mouse
to a new port, `doctor --fix` updates its rule. Add `--click` to pick between
identical mice. Add `--upgrade` only if you want to allow a model-wide rule.
Use `reapply` after reconnecting a device to its original port. The last
command removes every configured swap.

## How it works

The rules live in `/etc/udev/rules.d/71-lefthand-mouse.rules`. Dualmouse
verifies the result and tries the next method if needed. You can set the
starting method with `--tier T1`, `--tier T2` or `--tier T3`.

- T1 uses the udev keyboard builtin to remap the button scancodes.
- T2 runs a systemd one-shot service to apply the keymap.
- T3 grabs the device and sends swapped events through a virtual mouse.
  A mouse using T3 cannot have its own pointer.
