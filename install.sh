#!/usr/bin/env bash
# Build as the desktop user. Only copying files and reloading system units need root.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
PREFIX="${PREFIX:-/usr/local}"
admin=()
if (( EUID != 0 )); then admin=(sudo); fi

missing=()
for tool in "${CC:-cc}" make pkg-config systemctl udevadm gsettings systemd-escape; do
    command -v "$tool" >/dev/null || missing+=("$tool")
done
if (( ${#missing[@]} )); then
    echo "Missing commands: ${missing[*]}. See docs/setup.md." >&2
    exit 1
fi
if ! make -s check-deps; then
    if command -v dnf >/dev/null; then
        echo "Install the development files with: sudo dnf install libinput-devel systemd-devel" >&2
    elif command -v apt-get >/dev/null; then
        echo "Install the development files with: sudo apt install libinput-dev libsystemd-dev" >&2
    else
        echo "See docs/setup.md for build dependencies." >&2
    fi
    exit 1
fi

make
if command -v pandoc >/dev/null; then make man; fi
"${admin[@]}" make install PREFIX="$PREFIX"
"${admin[@]}" systemctl daemon-reload
echo "Installed dualmouse in $PREFIX/bin."

if (( EUID == 0 )); then
    echo "Run dualmouse doctor and dualmouse enable from your desktop session without sudo."
else
    systemctl --user daemon-reload || echo "Could not reload the user service. Log out and back in."
    if "$PREFIX/bin/dualmouse" doctor; then
        echo "Run dualmouse enable and click your second mouse."
    else
        echo "Check docs/setup.md, then run dualmouse doctor again before dualmouse enable."
    fi
fi
