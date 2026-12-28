# dualmouse

Give each mouse its own pointer on **GNOME on Wayland**.

![Animation of two pointers working in separate windows](docs/dualmouse.gif)

*Illustration of one mouse scrolling a guide while the other selects text.*

## Get started

```sh
git clone https://github.com/TimRots/lefthand-mouse dualmouse
cd dualmouse
./install.sh
dualmouse enable
```

Click your second mouse. When its pointer appears near the top left of the
screen, click that mouse again within 20 seconds to confirm. The pointer
starts automatically at login.

Run `dualmouse` without `sudo`. The installer checks dependencies and device
access. See [setup](docs/setup.md) if a check fails.

| Command | What it does |
| --- | --- |
| `dualmouse status` | Shows which mouse has its own pointer |
| `dualmouse doctor` | Checks your session and permissions |
| `dualmouse disable` | Returns both mice to one pointer |

Most apps treat both pointers as one inside a single window.
On GNOME 51, log out and back in once to enable scrolling in kitty, Chromium
and Qt apps. While scrolling in a Qt app, a click from the other mouse can
land in that app.

[Button swapping](docs/swap.md) · [MIT license](LICENSE)
