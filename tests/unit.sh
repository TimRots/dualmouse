#!/usr/bin/env bash
# shellcheck disable=SC2034  # injected facts are consumed by the sourced dualmouse functions
# Offline unit tests for matcher selection + rule generation.
# No hardware, no root, no udev — pure logic. Run: bash tests/unit.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
source "$HERE/../dualmouse"        # sourcing does not run main (guarded)
set +e   # the sourced CLI turns on errexit; the driver handles expected failures itself

fails=0
check() { # desc  expected  actual
    if [[ "$2" == "$3" ]]; then printf 'ok   %s\n' "$1"
    else printf 'FAIL %s\n       expected: %s\n       actual:   %s\n' "$1" "$2" "$3"; fails=$((fails+1)); fi
}

# Default commands must never change button mappings, even under sudo.
route() {
    ( pointer_enable() { echo "pointer enable $*"; }
      pointer_disable() { echo "pointer disable $*"; }
      pointer_status() { echo "pointer status"; }
      pointer_doctor() { echo "pointer doctor"; }
      swap_enable() { echo "swap enable $*"; }
      swap_disable() { echo "swap disable $*"; }
      swap_status() { echo "swap status"; }
      swap_doctor() { echo "swap doctor $*"; }
      swap_reapply() { echo "swap reapply"; }
      main "$@" )
}
check "enable selects a pointer" "pointer enable --serial S" "$(route enable --serial S)"
check "disable restores pointers" "pointer disable --all" "$(route disable --all)"
check "status reports pointers" "pointer status" "$(route status)"
check "doctor checks pointers" "pointer doctor" "$(route doctor)"
check "swap enable" "swap enable --click" "$(route swap enable --click)"
check "swap disable" "swap disable --all" "$(route swap disable --all)"
check "swap status" "swap status" "$(route swap status)"
check "swap doctor" "swap doctor --fix" "$(route swap doctor --fix)"
check "swap reapply" "swap reapply" "$(route swap reapply)"
route doctor --fix >/dev/null 2>&1; rc=$?
check "reject swap options outside swap" 2 "$rc"
check "status before first setup" "No second pointer configured. Run: dualmouse enable" \
    "$(pointer_units() { :; }; main status)"

# Doctor should work before installation, without input access or a rules file.
diagnose() {
    ( is_root() { false; }
      XDG_CURRENT_DESKTOP=KDE XDG_SESSION_TYPE=x11
      systemctl() { return 1; }
      pointer_program() { return 1; }
      resolve_helper() { die 2 "missing"; }
      pointer_units() { :; }
      main doctor )
}
report=$(diagnose); rc=$?
check "doctor signals a failed check" 1 "$rc"
check "doctor reports all failures at once" 4 "$(grep -Ec 'broken: .*(GNOME|user service|dualmouse-pointer|dualmouse-evdev)' <<<"$report")"

# Run pick_matcher with injected facts (vidpid_count stubbed) -> "DEVID|MATCH",
# or the exit code if it dies.
run_pm() { # UVENDOR UMODEL SERIAL IDPATH VENDOR PRODUCT VPCOUNT [PIN_PATH]
    ( set -e
      UVENDOR=$1 UMODEL=$2 SERIAL=$3 IDPATH=$4 VENDOR=$5 PRODUCT=$6 VPCOUNT=$7 NAME="Test Mouse"
      PIN_PATH=${8:-0}
      vidpid_count() { echo "$VPCOUNT"; }
      pick_matcher
      printf '%s|%s' "$DEVID" "$MATCH" )
}
run_bb() { # tier  (with a fixed USB matcher + scancodes)
    ( set -e
      DEVID="046d:c077" MATCH='ENV{ID_VENDOR_ID}=="046d", ENV{ID_MODEL_ID}=="c077"'
      LEFT_SC=0x90001 RIGHT_SC=0x90002
      build_block "$1" )
}

VP='ENV{ID_VENDOR_ID}=="046d", ENV{ID_MODEL_ID}=="c077"'
HEAD='ACTION=="add|change", SUBSYSTEM=="input", KERNEL=="event*", ENV{ID_INPUT_MOUSE}=="1"'

# --- matcher selection -------------------------------------------------------
check "unique USB model -> VID:PID matcher" \
    "046d:c077|$VP" \
    "$(run_pm 046d c077 '' pci-x 046d c077 1)"

check "identical twins -> VID:PID + ID_PATH" \
    "046d:c077@pci-5.2|$VP, ENV{ID_PATH}==\"pci-5.2\"" \
    "$(run_pm 046d c077 '' pci-5.2 046d c077 2)"

check "real serial wins" \
    'serial:DEAD42|ENV{ID_SERIAL_SHORT}=="DEAD42"' \
    "$(run_pm 046d c077 DEAD42 pci-x 046d c077 1)"

check "non-USB (no udev model id) -> ID_PATH only" \
    'path:platform-i8042-serio-2|ENV{ID_PATH}=="platform-i8042-serio-2"' \
    "$(run_pm '' '' '' platform-i8042-serio-2 0002 000a 1)"

# PIN_PATH keeps a serial-less device bound to its USB port even when it is
# currently the only one of its model. Without it, a bare VID:MODEL rule would
# also claim an identical twin plugged in later (both mice would go left-handed).
check "pin keeps a lone twin port-bound" \
    "046d:c077@pci-5.1|$VP, ENV{ID_PATH}==\"pci-5.1\"" \
    "$(run_pm 046d c077 '' pci-5.1 046d c077 1 1)"

check "pin does not override a real serial" \
    'serial:DEAD42|ENV{ID_SERIAL_SHORT}=="DEAD42"' \
    "$(run_pm 046d c077 DEAD42 pci-5.1 046d c077 1 1)"

# device with neither model id nor ID_PATH must be refused (exit 7 = E_BADDEV)
run_pm '' '' '' '' 0002 000a 1 >/dev/null 2>&1; rc=$?
check "no stable identity -> rejected (exit 7)" "7" "$rc"

# injection guard: a bogus vendor must be refused, not embedded
run_pm 'ab"cd' c077 '' pci-x 046d c077 1 >/dev/null 2>&1; rc=$?
check "unsafe vendor -> rejected (exit 7)" "7" "$rc"

# --- rule generation ---------------------------------------------------------
check "T1 block uses RUN{builtin} + swapped KEYBOARD_KEY" \
    "# >>> lefthand-mouse 046d:c077 tier=T1 >>>
$HEAD, $VP, ENV{KEYBOARD_KEY_90001}=\"btn_right\", ENV{KEYBOARD_KEY_90002}=\"btn_left\", RUN{builtin}=\"keyboard\"
# <<< lefthand-mouse 046d:c077 <<<" \
    "$(run_bb T1)"

check "T3 block uses SYSTEMD_WANTS daemon" \
    "# >>> lefthand-mouse 046d:c077 tier=T3 >>>
$HEAD, $VP, TAG+=\"systemd\", ENV{SYSTEMD_WANTS}+=\"lefthand-mouse@\$kernel.service\"
# <<< lefthand-mouse 046d:c077 <<<" \
    "$(run_bb T3)"

# --- devid <-> live device matching (drives status / stale-rule pruning) -----
# devid_matches_facts id serial uvendor umodel idpath  -> exit 0 on match
m() { devid_matches_facts "$@" && echo yes || echo no; }

check "serial devid matches same serial"        yes "$(m serial:DEAD42 DEAD42 046d c077 pci-x)"
check "serial devid rejects different serial"   no  "$(m serial:DEAD42 BEEF99 046d c077 pci-x)"
check "unique VID:MODEL matches by model id"    yes "$(m 046d:c077 '' 046d c077 pci-x)"
check "unique VID:MODEL rejects other model"    no  "$(m 046d:c077 '' 046d c52b pci-x)"
check "twin VID:MODEL@path matches same port"   yes "$(m 046d:c077@pci-2.2 '' 046d c077 pci-2.2)"
check "twin VID:MODEL@path rejects moved port"  no  "$(m 046d:c077@pci-5.2 '' 046d c077 pci-2.2)"
check "path-only devid matches same path"       yes "$(m path:platform-i8042 '' '' '' platform-i8042)"
check "path-only devid rejects other path"      no  "$(m path:platform-i8042 '' '' '' platform-other)"

# --- doctor: is this live device a moved twin of a port-bound rule? ----------
# same_family_moved id uvendor umodel idpath  -> exit 0 when it is the same model
# at a *different* port (the only case doctor can repair).
f() { same_family_moved "$@" && echo yes || echo no; }

check "moved twin: same model, new port"        yes "$(f 046d:c077@pci-5.2 046d c077 pci-5.1)"
check "moved twin: same model, same port"       no  "$(f 046d:c077@pci-5.2 046d c077 pci-5.2)"
check "moved twin: different model"             no  "$(f 046d:c077@pci-5.2 046d c52b pci-5.1)"
check "moved twin: no udev model id"            no  "$(f 046d:c077@pci-5.2 '' '' pci-5.1)"
check "moved twin: rule not port-bound"         no  "$(f 046d:c077 046d c077 pci-5.1)"
check "moved twin: serial rule never migrates"  no  "$(f serial:DEAD42 046d c077 pci-5.1)"

# --- the family-matcher footgun must be announced ----------------------------
# A serial-less device matched by bare VID:MODEL also claims an identical twin
# plugged in later. warn_family_serialless fires only in exactly that case.
w() { ( SERIAL=$1 DEVID=$2 NAME="Test Mouse"; warn_family_serialless 2>&1 ) | head -1; }

check "warn: serial-less + family matcher"  "note: 'Test Mouse' reports no serial, so this rule matches ANY 046d:c077 device." \
                                            "$(w '' 046d:c077)"
check "no warn: device has a serial"        ""  "$(w DEAD42 046d:c077)"
check "no warn: rule is port-bound"         ""  "$(w '' '046d:c077@pci-5.1')"
check "no warn: rule is path-only"          ""  "$(w '' 'path:platform-i8042')"

# --- labels + block bookkeeping ---------------------------------------------
TMPRULES=$(mktemp); trap 'rm -f "$TMPRULES"' EXIT
RULES_FILE="$TMPRULES"
cat > "$TMPRULES" <<'EOF'
# Managed by lefthand-mouse — do not edit by hand. schema=1
# >>> lefthand-mouse 046d:c077@pci-5.2 tier=T1 label=desk-mouse >>>
RULE_ONE
# <<< lefthand-mouse 046d:c077@pci-5.2 <<<
# >>> lefthand-mouse serial:DEAD42 tier=T3 >>>
RULE_TWO
# <<< lefthand-mouse serial:DEAD42 <<<
EOF

check "block_tier reads tier past a label"  "T1"          "$(block_tier '046d:c077@pci-5.2')"
check "block_label reads the label"         "desk-mouse"  "$(block_label '046d:c077@pci-5.2')"
check "block_label empty when absent"       ""            "$(block_label 'serial:DEAD42')"
check "configured_ids lists both blocks"    "046d:c077@pci-5.2
serial:DEAD42"                                            "$(configured_ids)"
check "devid_display uses the label"        "desk-mouse (046d:c077@pci-5.2)" \
                                                          "$(devid_display '046d:c077@pci-5.2')"
check "devid_display falls back to devid"   "serial:DEAD42" "$(devid_display 'serial:DEAD42')"

check "strip_blocks removes several blocks" \
    "# Managed by lefthand-mouse — do not edit by hand. schema=1" \
    "$(strip_blocks '046d:c077@pci-5.2' 'serial:DEAD42' < "$TMPRULES")"

# a labelled block round-trips through build_block
check "build_block emits the label" \
    '# >>> lefthand-mouse 046d:c077 tier=T1 label=desk-mouse >>>' \
    "$( ( set -e
          DEVID="046d:c077" MATCH='X' LEFT_SC=0x90001 RIGHT_SC=0x90002 LABEL=desk-mouse
          build_block T1 | head -1 ) )"

# an unsafe label must be refused, not embedded (exit 7 = E_BADDEV)
( set -e
  DEVID="046d:c077" MATCH='X' LEFT_SC=0x90001 RIGHT_SC=0x90002 LABEL='bad"label'
  build_block T1 ) >/dev/null 2>&1; rc=$?
check "unsafe label -> rejected (exit 7)" "7" "$rc"

# --- escalation must reset the device before EVERY attempt -------------------
# Regression: a tier that half-applied (keymap swapped, verification missed the
# window) used to stack with the next tier — T2's keymap swap plus T3's daemon
# swap cancel out while T3 still verifies "active". teardown_dev must therefore
# run at the top of each iteration, not once before the loop.
esc_log=$( ( set -e
    RULES_FILE="$TMPRULES"
    DEVID="046d:c077" MATCH='X' LEFT_SC=0x90001 RIGHT_SC=0x90002 LABEL="" REMAPPABLE=yes
    teardown_dev() { echo "reset"; }
    build_block()  { echo "build $1"; }
    write_rules()  { cat >/dev/null; }
    trigger_dev()  { :; }
    read_rules()   { :; }
    strip_blocks() { cat >/dev/null; }
    verify_tier()  { [[ "$1" == T3 ]]; }        # T1 and T2 fail, T3 succeeds
    note()         { :; }
    apply_tiers T1 /dev/input/event9
    echo "applied=$APPLIED_TIER" ) 2>/dev/null )

check "escalation resets before each tier" \
    "reset
reset
reset
applied=T3" \
    "$esc_log"

# --- a failed enable must restore the previous rules file byte-for-byte -------
# Uses the real read_rules/strip_blocks/build_block; only the udev-touching parts
# (write_rules, trigger, verify, teardown) are stubbed.
ROLLBACK=$(mktemp); trap 'rm -f "$TMPRULES" "$ROLLBACK"' EXIT
ORIGINAL='# Managed by lefthand-mouse — do not edit by hand. schema=1
# >>> lefthand-mouse serial:PRIOR1 tier=T1 >>>
PRE-EXISTING RULE
# <<< lefthand-mouse serial:PRIOR1 <<<'
printf '%s\n' "$ORIGINAL" > "$ROLLBACK"

rb_rc=$( ( set -e
    RULES_FILE="$ROLLBACK"
    DEVID="046d:c077" MATCH='X' LEFT_SC=0x90001 RIGHT_SC=0x90002 LABEL="" REMAPPABLE=yes
    teardown_dev()  { :; }
    write_rules()   { cat > "$RULES_FILE"; }      # real file I/O, no udev
    trigger_dev()   { :; }
    verify_tier()   { false; }                    # every tier fails
    note()          { :; }
    udevadm()       { :; }
    apply_tiers T1 /dev/input/event9 ) >/dev/null 2>&1; echo $? )

check "failed enable exits E_VERIFY (6)"        "6"          "$rb_rc"
check "failed enable restores the rules file"   "$ORIGINAL"  "$(cat "$ROLLBACK")"

# --- generated rules must be valid udev syntax -------------------------------
# 'udevadm verify' parses a rules file the way udevd does, so this catches
# malformed output from build_block without any hardware, device or root. It is
# the only part of the rule pipeline that CAN be checked synthetically: a uinput
# device carries no ID_PATH/ID_VENDOR_ID/ID_SERIAL_SHORT at all (it lives under
# /devices/virtual), so pick_matcher rightly refuses it and no synthetic device
# can ever be the target of a generated rule.
if udevadm verify --help >/dev/null 2>&1; then
    SYNTAX=$(mktemp); trap 'rm -f "$TMPRULES" "$ROLLBACK" "$SYNTAX"' EXIT
    for tier in T1 T2 T3; do
        for matcher in 'ENV{ID_SERIAL_SHORT}=="DEAD42"' \
                       'ENV{ID_VENDOR_ID}=="046d", ENV{ID_MODEL_ID}=="c077"' \
                       'ENV{ID_VENDOR_ID}=="046d", ENV{ID_MODEL_ID}=="c077", ENV{ID_PATH}=="pci-0000:00:14.0-usb-0:5.2:1.0"' \
                       'ENV{ID_PATH}=="platform-i8042-serio-1"'; do
            ( set -e
              DEVID="t" MATCH="$matcher" LEFT_SC=0x90001 RIGHT_SC=0x90002 LABEL=desk-mouse
              build_block "$tier" )
        done
    done > "$SYNTAX"
    udevadm verify "$SYNTAX" >/dev/null 2>&1; rc=$?
    check "generated rules pass 'udevadm verify'" "0" "$rc"
else
    printf 'skip udevadm verify (systemd < 254)\n'
fi

# --- second pointer: which link names the mouse --------------------------------
# With a serial number the link follows the mouse; without one it names the USB port,
# because identical twins share one by-id link.
TWIN_LINKS="input/by-id/usb-Test_Mouse-event-mouse input/by-path/pci-0000:00:14.0-usb-0:5.1:1.0-event-mouse input/by-path/pci-0000:00:14.0-usbv2-0:5.1:1.0-event-mouse"
SERIAL_LINKS="input/by-path/pci-x-usb-0:3:1.0-event-mouse input/by-id/usb-Test_Mouse_DEAD42-event-mouse"
PORT_51=pci-0000:00:14.0-usb-0:5.1:1.0

check "link: no serial -> USB port"            "by-path/$PORT_51-event-mouse"           "$(pick_link "$TWIN_LINKS" '' "$PORT_51")"
check "link: serial -> follows the mouse"      "by-id/usb-Test_Mouse_DEAD42-event-mouse" "$(pick_link "$SERIAL_LINKS" DEAD42 pci-x-usb-0:3:1.0)"
check "link: serial without by-id -> USB port" "by-path/$PORT_51-event-mouse"           "$(pick_link "$TWIN_LINKS" DEAD42 "$PORT_51")"
pick_link "input/by-id/usb-Test_Mouse-event-mouse" '' "$PORT_51" >/dev/null; rc=$?
check "link: a shared by-id link is refused"   "1" "$rc"

v() { valid_link "$1" && echo yes || echo no; }
check "valid link: USB port"                   yes "$(v "by-path/$PORT_51-event-mouse")"
check "valid link: serial"                     yes "$(v by-id/usb-Test_Mouse_DEAD42-event-mouse)"
check "valid link: no way out of /dev/input"   no  "$(v by-id/../../../etc/passwd)"
check "valid link: no spaces"                  no  "$(v 'by-id/a b')"
check "valid link: not a bare node"            no  "$(v event5)"

if command -v systemd-escape >/dev/null; then
    link="by-path/$PORT_51-event-mouse"; unit=$(link_to_unit "$link")
    check "unit name of a link"                 'lefthand-mouse-pointer@by\x2dpath-pci\x2d0000:00:14.0\x2dusb\x2d0:5.1:1.0\x2devent\x2dmouse.service' "$unit"
    check "unit name gives the link back"       "$link" "$(unit_to_link "$unit")"
fi

check "USB port from a path"                   "5.1" "$(usb_port "$PORT_51")"
check "USB port from a usbv2 link"             "5.1" "$(usb_port by-path/pci-0000:00:14.0-usbv2-0:5.1:1.0-event-mouse)"
check "no USB port for other buses"            ""    "$(usb_port platform-i8042-serio-1)"

# --- second pointer: which mice have one ----------------------------------------
# systemd puts quotes and double backslashes into the Wants list, but not into list-units.
units_from() { # wants  list-units -> what pointer_units makes of it
    ( is_root() { false; }
      systemctl() { case "$*" in *Wants*) printf '%s\n' "$WANTS";; *) printf '%s\n' "$LOADED";; esac; }
      WANTS=$1 LOADED=$2; pointer_units )
}
UNIT_A='lefthand-mouse-pointer@by\x2did-a.service' UNIT_B='lefthand-mouse-pointer@by\x2dpath-b.service' UNIT_C='lefthand-mouse-pointer@by\x2dpath-c.service'
quoted() { printf '"%s"' "${1//\\/\\\\}"; }
check "units: enabled or running, each once"   "$(printf '%s\n' "$UNIT_A" "$UNIT_B" "$UNIT_C")" \
    "$(units_from "other.service $(quoted "$UNIT_A") $(quoted "$UNIT_B")" \
        "$(printf '%s loaded active running Text\n%s loaded active running Text' "$UNIT_B" "$UNIT_C")")"
check "units: none"                            "" "$(units_from 'other.service' '')"
check "units: root has none"                   "" "$(is_root() { true; }; systemctl() { echo "$UNIT_A"; }; pointer_units)"

state_of() { # ActiveState StatusText ExecMainStatus
    ( unit_prop() { case $2 in ActiveState) echo "$A";; StatusText) echo "$T";; ExecMainStatus) echo "$C";; esac; }
      A=$1 T=$2 C=$3; pointer_state any )
}
check "state: what the program says"           "PAUSED (another session is on screen)" "$(state_of active 'PAUSED (another session is on screen)' 0)"
check "state: silent start"                    "STARTING" "$(state_of active '' 0)"
check "state: failure names the next step"     "FAILED (no access to the mouse or to /dev/uinput; run: dualmouse doctor)" "$(state_of failed '' 5)"
check "state: stopped"                         "OFF (run: dualmouse enable)" "$(state_of inactive '' 0)"

# --- second pointer: GNOME's list of extensions -----------------------------------
X="'second-pointer@lefthand-mouse'"
check "list: add to an empty list"             "[$X]"                 "$(edit_list add "$X" '@as []')"
check "list: add keeps the others"             "['a@b', 'c@d', $X]"   "$(edit_list add "$X" "['a@b', 'c@d']")"
check "list: add once"                         "['a@b', $X]"          "$(edit_list add "$X" "['a@b', $X]")"
check "list: remove keeps the others"          "['a@b', 'c@d']"       "$(edit_list remove "$X" "['a@b', $X, 'c@d']")"
check "list: remove the last one"              "@as []"               "$(edit_list remove "$X" "[$X]")"
check "list: remove what is not there"         "['a@b']"              "$(edit_list remove "$X" "['a@b']")"

# --- second pointer: refusals come before any change --------------------------------
# Every command that changes something fails the test when it is reached.
refuse() { # root(true|false)  desktop  session type  program present(true|false)
    ( set -e
      is_root() { "$ROOT"; }
      pointer_program() { "$PROGRAM"; }
      systemctl() { echo "CHANGED: systemctl $*"; }
      gsettings() { echo "CHANGED: gsettings $*"; }
      ROOT=$1 XDG_CURRENT_DESKTOP=$2 XDG_SESSION_TYPE=$3 PROGRAM=$4
      main enable --path "$PORT_51" 2>&1 ); echo "exit $?"
}
check "refuse: with sudo"        "dualmouse: Run this without sudo. The second pointer belongs to your own session.
exit 2"                                                                "$(refuse true GNOME wayland true)"
check "refuse: other desktop"    "dualmouse: A second pointer needs GNOME on Wayland. This session is KDE on wayland. Nothing was changed.
exit 8"                                                                "$(refuse false KDE wayland true)"
check "refuse: GNOME on X11"     "exit 8"                              "$(refuse false ubuntu:GNOME x11 true | tail -1)"
check "refuse: not installed"    "exit 2"                              "$(refuse false ubuntu:GNOME wayland false | tail -1)"

refuse_t3() {
    ( set -e
      need_pointer_session() { :; }; resolve_helper() { :; }; need_input_access() { :; }; pointer_units() { :; }
      resolve_node() { echo /dev/input/event9; }
      get_facts() { NAME="Test Mouse" SERIAL=DEAD42 UVENDOR=046d UMODEL=c077 IDPATH=$PORT_51; }
      covered_by() { echo serial:DEAD42; }          # tier=T3 in $TMPRULES
      systemctl() { echo "CHANGED: systemctl $*"; }
      RULES_FILE="$TMPRULES"
      main enable --path "$PORT_51" 2>&1 ); echo "exit $?"
}
check "refuse: mouse on the swap service (T3)" "Found: Test Mouse (USB port 5.1)
dualmouse: This mouse runs through the swap service (tier T3) and cannot have its own pointer yet. Nothing was changed.
exit 10"                                                               "$(refuse_t3)"

# --- second pointer: turning off always works ----------------------------------------
# Two mice have their own pointer. Nothing can be read from them: the helper is missing.
turn_off() { # $1=what readlink says about both links  $@=arguments
    ( set -e
      NODE=$1; shift
      is_root() { false; }
      readlink() { echo "$NODE"; }
      resolve_helper() { die 2 "helper not found"; }
      pointer_units() { link_to_unit by-id/usb-Test_Mouse_DEAD42-event-mouse; link_to_unit "by-path/$PORT_51-event-mouse"; }
      pointer_cleanup() { echo cleanup; }
      systemctl() { :; }
      main disable "$@" 2>&1 ); echo "exit $?"
}
if command -v systemd-escape >/dev/null; then
    off_serial="Off: by-id/usb-Test_Mouse_DEAD42-event-mouse moves the main pointer again."
    off_port="Off: mouse at USB port 5.1 moves the main pointer again."
    done_ok=$'cleanup\nexit 0'
    check "off: serial number, not plugged in"  "$off_serial"$'\n'"$done_ok"                "$(turn_off '' --serial DEAD42)"
    check "off: USB port, not plugged in"       "$off_port"$'\n'"$done_ok"                  "$(turn_off '' --path "$PORT_51")"
    check "off: all"                            "$off_serial"$'\n'"$off_port"$'\n'"$done_ok" "$(turn_off '' --all)"
    for node in /dev/input/event*; do
        [[ -e "$node" ]] || continue
        check "off: all, mice not readable"     "$off_serial"$'\n'"$off_port"$'\n'"$done_ok" "$(turn_off "$node" --all)"
        break
    done
    check "off: two mice, none named"           "exit 4"                                  "$(turn_off '' | tail -1)"
fi

# A closed terminal must not stop a command halfway.
check "messages: closed terminal"  "still here"  "$( (set -e; note lost; say lost; echo "still here" >&3) 3>&1 >&- 2>&- )"

echo
if [[ $fails -eq 0 ]]; then echo "all unit tests passed"; else echo "$fails unit test(s) failed"; exit 1; fi
