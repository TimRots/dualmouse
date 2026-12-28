#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
PREFIX="${PREFIX:-/usr/local}"
cli="$PREFIX/bin/dualmouse"
admin=()
if (( EUID != 0 )); then
    admin=(sudo)
    "$cli" disable --all
elif [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]]; then
    sudo -u "$SUDO_USER" XDG_RUNTIME_DIR="/run/user/$SUDO_UID" "$cli" disable --all
fi
if [[ -f /etc/udev/rules.d/71-lefthand-mouse.rules ]]; then
    "${admin[@]}" "$cli" swap disable --all
fi
"${admin[@]}" make uninstall PREFIX="$PREFIX"
"${admin[@]}" systemctl daemon-reload
if (( EUID != 0 )); then systemctl --user daemon-reload; fi
echo "Removed dualmouse."
