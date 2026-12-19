#!/bin/bash
set -uo pipefail
# =============================================================================
# probe-steam-controller.sh — READ-ONLY capture for #274 (Steam Controller as a
# split-screen player). Changes nothing, starts nothing, waits for nothing.
# =============================================================================
# Question this answers: when Steam owns a Steam Controller (USB, or through
# its wireless receiver, e.g. 28de:1305), it exposes no evdev js gamepad node;
# Steam passes it on as a 28de:11ff virtual ("Microsoft X-Box 360 pad N"),
# and so it does for other pads with Steam Input on. To count a Steam
# Controller as a player we must tell WHICH 28de:11ff virtual belongs to it,
# not to a DS4 or to a pre-created pool entry. This dumps every fact that
# could link the two, so the design can be chosen from real data.
#
# Run it once per scenario, with Steam running (Game Mode), and save each output:
#   A. no controllers connected
#   B. one Steam Controller (receiver plugged in, controller on)
#   C. one Steam Controller + one DualShock 4
#   D. like C, then turn the Steam Controller off (does its virtual go away?)
# (A second Steam Controller on the same receiver is not covered: no hardware.)
# From another machine, without copying anything to the device:
#   ssh <device> 'bash -s' < tests/probe-steam-controller.sh > probe-<scenario>.txt
#
# Privacy: Bluetooth MACs and serial numbers are replaced by a short hash
# (same input, same hash, so devices can still be matched across runs). The
# Steam controller log tail is printed with the same redaction; read it
# before posting anywhere public.
#
# Bounded (PRINCIPLES #6): every loop walks a fixed set of local files; the
# /proc fd scan only sees this user's own processes.
# =============================================================================

PROC_DEVICES="${PROC_INPUT_DEVICES:-/proc/bus/input/devices}"
STEAM_LOG="${STEAM_CONTROLLER_LOG:-$HOME/.steam/steam/logs/controller.txt}"
LOG_TAIL_LINES=60

# _hash8: short stable hash of $1 (same input, same output across runs).
_hash8() { printf '%s' "$1" | sha256sum | cut -c1-8; }

# _redact: in each line, replace a MAC address, and any 10+ character token
# made of letters AND digits (a serial number), with <id:hash>. Plain words
# ("Controller") and short ids ("28de", "event20") are kept.
_redact() {
    local line word out mac
    while IFS= read -r line; do
        out=""
        for word in $line; do
            if [[ "$word" =~ ([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2} ]]; then
                mac="${BASH_REMATCH[0]}"
                word="${word/"$mac"/<id:$(_hash8 "$mac")>}"
            elif [[ "$word" =~ [0-9A-Za-z]{10,} ]]; then
                mac="${BASH_REMATCH[0]}"   # the long token inside the word
                if [[ "$mac" =~ [0-9] && "$mac" =~ [A-Za-z] ]]; then
                    word="${word/"$mac"/<id:$(_hash8 "$mac")>}"
                fi
            fi
            out+="${out:+ }$word"
        done
        printf '%s\n' "$out"
    done
}

echo "=== probe-steam-controller $(date -Is) host-kernel $(uname -r)"

echo
echo "=== 1. input devices from Valve (vendor 28de), in creation order"
# One block per device; Uniq (often a MAC) is redacted. The sysfs mtime is
# roughly when the kernel created the device, which orders virtuals vs pads.
awk -v RS= -v ORS='\n\n' '/Vendor=28de/' "$PROC_DEVICES" 2>/dev/null | while IFS= read -r l; do
    case "$l" in
        S:\ Sysfs=*)
            s="${l#S: Sysfs=}"
            t=$(stat -c %Y "/sys$s" 2>/dev/null || echo "?")
            drv=$(basename "$(readlink -f "/sys$s/device/driver" 2>/dev/null)" 2>/dev/null)
            printf '%s\n  created_epoch=%s device_driver=%s\n' "$l" "$t" "${drv:-none}"
            ;;
        I:*|N:*|P:*|U:*|H:*) printf '%s\n' "$l" ;;
        "") echo ;;
    esac
done | _redact

echo
echo "=== 2. all gamepad-like input devices (any vendor with a js handler)"
awk -v RS= -v ORS='\n\n' '/Handlers=[^\n]*js[0-9]/' "$PROC_DEVICES" 2>/dev/null \
    | grep -E '^(I|N|P|S|H):|^$' | _redact

echo
echo "=== 3. hidraw nodes from Valve, and which of this user's processes hold them"
for h in /sys/class/hidraw/hidraw*; do
    [[ -e "$h" ]] || continue
    ue="$h/device/uevent"
    grep -qi 'HID_ID=.*000028DE' "$ue" 2>/dev/null || continue
    node="/dev/$(basename "$h")"
    echo "$node: $(grep -E '^HID_(ID|NAME)=' "$ue" | tr '\n' ' ')"
    for fd in /proc/[0-9]*/fd/*; do
        [[ "$(readlink "$fd" 2>/dev/null)" == "$node" ]] || continue
        p="${fd#/proc/}"; p="${p%%/*}"
        echo "  held by pid $p ($(cat "/proc/$p/comm" 2>/dev/null))"
    done
done | _redact

echo
echo "=== 4. Steam controller log, last $LOG_TAIL_LINES lines ($STEAM_LOG)"
if [[ -r "$STEAM_LOG" ]]; then
    tail -n "$LOG_TAIL_LINES" "$STEAM_LOG" | _redact
else
    echo "(not readable)"
fi

echo
echo "=== end"
