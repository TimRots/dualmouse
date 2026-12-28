#!/usr/bin/env bash
# Verify a packaged installation without touching the host's devices or services.
set -euo pipefail
cd "$(dirname "$0")/.."
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

make -s man
make -s install DESTDIR="$stage" PREFIX=/usr
version=$(cat VERSION)
bin="$stage/usr/bin"
for program in dualmouse dualmouse-evdev dualmouse-pointer; do
    [[ $("$bin/$program" --version) == "$program $version" ]]
done
"$bin/dualmouse" --help | grep -q 'dualmouse enable'
"$bin/dualmouse" swap --help | grep -q 'dualmouse swap enable'
test -f "$stage/usr/share/man/man1/dualmouse.1"
test -f "$stage/usr/share/doc/dualmouse/docs/swap.md"
cmp docs/dualmouse.gif "$stage/usr/share/doc/dualmouse/docs/dualmouse.gif"

# The old names are part of saved udev rules and desktop settings.
units="$stage/usr/lib/systemd"
grep -Fxq 'ExecStart=/usr/bin/dualmouse pointer run %I' "$units/user/lefthand-mouse-pointer@.service"
grep -Fxq 'ExecStart=/usr/bin/dualmouse-evdev swap /dev/input/%i' "$units/system/lefthand-mouse-oneshot@.service"
grep -Fxq 'ExecStart=/usr/bin/dualmouse-evdev daemon /dev/input/%i' "$units/system/lefthand-mouse@.service"
ext="$stage/usr/share/gnome-shell/extensions/second-pointer@lefthand-mouse"
test -f "$ext/extension.js"
grep -Fq '"uuid": "second-pointer@lefthand-mouse"' "$ext/metadata.json"

make -s uninstall DESTDIR="$stage" PREFIX=/usr
[[ -z $(find "$stage" -type f -print -quit) ]]
if PKG_CONFIG_LIBDIR="$stage" PKG_CONFIG_PATH='' make -s install DESTDIR="$stage" PREFIX=/usr 2>/dev/null; then
    echo "Installation succeeded without the second pointer dependencies" >&2
    exit 1
fi
[[ -z $(find "$stage" -type f -print -quit) ]]
echo "Staged installation, removal and dependency checks passed."
