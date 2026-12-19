#!/bin/bash
set -euo pipefail
# =============================================================================
# player_notice.sh — on-screen "Player N loading…" / error panel per slot
# =============================================================================
# Minecraft takes 60-90 s to open its window, and a player that fails to start
# used to leave nothing on the TV but the desktop. This module shows a plain
# panel in the player's screen area: "Player N / loading Minecraft… m:ss" while
# the game starts, or the reason a player could not start (#281).
#
# Why a window in the player's tile and not a dialog: kdialog/zenity popups were
# never visible in Game Mode (#125, #160). They were drawn on Steam's own
# Xwayland, which gamescope does not show, or under Plasma's startup splash. A
# plain X11 window in the nested session, drawn after the splash, WAS visible on
# the TV (Deck, docked, 2026-12-19, #281 comment).
#
# Lessons from the removed 2026-06 placeholders (bb66352): their PIDs lived in a
# shell variable that background subshells never saw, so they leaked and covered
# real game windows. Here:
#   - the PID and the panel's content live in FILES under MCSS_HELPER_DIR, so
#     every subshell sees the same notice (player_notice_* are the only writers);
#   - the launcher closes a slot's notice BEFORE it places that slot's game window;
#   - each panel exits by itself after PLAYER_NOTICE_MAX_LIFE_S, and an error
#     panel after PLAYER_NOTICE_ERROR_HOLD_S, so a missed close cannot linger;
#   - we only ever signal a PID whose command line is our own panel script.
# Everything fails open: no DISPLAY, python3 or tkinter -> no panel, the launch
# carries on exactly as before.
#
# Control file (one per slot, written atomically), read by the panel every 250 ms:
#   line 1: mode   — loading | error | close
#   line 2: x y w h (the player's screen area)
#   line 3+: text  — shown centred; in loading mode an elapsed-time line is added
#
# Public API:
#   player_notice_show  <slot> <mode> <text> <x> <y> <w> <h>  -> open or update
#   player_notice_set   <slot> <mode> <text>                  -> change mode/text
#   player_notice_move  <slot> <x> <y> <w> <h>                -> follow a reflow
#   player_notice_close <slot>                                -> close (idempotent)
#   player_notice_close_all
#   player_notice_is_open <slot>                              -> 0 if a panel is live
#
# Globals CONSUMED: MCSS_HELPER_DIR, MCSS_MAX_PLAYERS (runtime_context.sh), DISPLAY.
# Outputs: a python3/tkinter panel process per slot; files
#   $MCSS_HELPER_DIR/player_notice.py, notice-<slot>.ctl, notice-<slot>.pid;
#   stderr `[player_notice]` prefix.
#
# Version history (one line per version; details live in git; max 6 lines):
#   v1.0 2026-12-19  #281: per-slot loading/error panel (file-tracked, self-expiring)
# =============================================================================

source "$(dirname "${BASH_SOURCE[0]}")/runtime_context.sh"

if [[ -z "${_PLAYER_NOTICE_CONSTANTS_LOCKED:-}" ]]; then
    # Longest a panel may live: java poll (60 s) + window poll (120 s) + margin.
    readonly PLAYER_NOTICE_MAX_LIFE_S=200
    # How long an error stays on screen before the panel closes itself.
    readonly PLAYER_NOTICE_ERROR_HOLD_S=30
    # How long player_notice_close waits for a clean exit before signalling.
    readonly PLAYER_NOTICE_CLOSE_WAIT_S=1
    _PLAYER_NOTICE_CONSTANTS_LOCKED=1   # process-local — NOT exported
fi

# _player_notice_dir: Print the directory holding the panel script and the
# per-slot files (created 0700 on first use). Returns 1 if it can't be created.
_player_notice_dir() {
    mcss_resolve_paths 2>/dev/null || true
    local d="${MCSS_HELPER_DIR:-}"
    [[ -n "$d" ]] || return 1
    mkdir -p "$d" 2>/dev/null && chmod 700 "$d" 2>/dev/null || true
    [[ -d "$d" && -w "$d" ]] || return 1
    printf '%s\n' "$d"
}

# _player_notice_valid_slot: 0 if $1 is a slot number 1..MCSS_MAX_PLAYERS.
_player_notice_valid_slot() {
    [[ "${1:-}" =~ ^[1-9]$ ]] && (( $1 <= ${MCSS_MAX_PLAYERS:-4} ))
}

# _player_notice_pid: Print the live panel PID for a slot. Returns 1 if there
# is none, or if the recorded PID is not our panel script (a recycled PID).
_player_notice_pid() {
    local slot="$1" d pid
    d=$(_player_notice_dir) || return 1
    pid=$(cat "$d/notice-${slot}.pid" 2>/dev/null || true)
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -qF "$d/player_notice.py" || return 1
    printf '%s\n' "$pid"
}

# player_notice_is_open: 0 if the slot has a live panel.
player_notice_is_open() {
    _player_notice_pid "${1:-}" >/dev/null 2>&1
}

# _player_notice_write_ctl: Atomically write a slot's control file.
# Inputs: $1 slot, $2 mode, $3 "x y w h", $4 text
_player_notice_write_ctl() {
    local slot="$1" mode="$2" geom="$3" text="$4" d tmp
    d=$(_player_notice_dir) || return 1
    tmp="$d/notice-${slot}.ctl.tmp.$$"
    printf '%s\n%s\n%s\n' "$mode" "$geom" "$text" > "$tmp" && mv -f "$tmp" "$d/notice-${slot}.ctl"
}

# _player_notice_read_ctl_line: Print line N (1-based) of a slot's control file.
_player_notice_read_ctl_line() {
    local d
    d=$(_player_notice_dir) || return 1
    sed -n "${2}p" "$d/notice-${1}.ctl" 2>/dev/null
}

# _player_notice_can_draw: 0 if a panel can be drawn here (DISPLAY set, python3
# with tkinter). Checked per call; cheap compared with a game launch.
_player_notice_can_draw() {
    [[ -n "${DISPLAY:-}" ]] || return 1
    command -v python3 >/dev/null 2>&1 || return 1
    python3 -I -c 'import tkinter' >/dev/null 2>&1
}

# _player_notice_install_script: Write the panel program to MCSS_HELPER_DIR.
_player_notice_install_script() {
    local d
    d=$(_player_notice_dir) || return 1
    cat > "$d/player_notice.py" <<'PY'
#!/usr/bin/env python3
"""Minecraft Splitscreen per-player panel (#281). Args: ctl_path max_life_s error_hold_s.
Reads the control file every 250 ms; exits on mode 'close', a missing file, or a time limit."""
import sys, time, tkinter as tk

ctl, max_life, err_hold = sys.argv[1], float(sys.argv[2]), float(sys.argv[3])

def read_ctl():
    try:
        with open(ctl, encoding="utf-8") as f:
            lines = f.read().split("\n")
    except OSError:
        return None
    mode = lines[0].strip() if lines else "close"
    try:
        geom = tuple(int(v) for v in lines[1].split()[:4])
        if len(geom) != 4 or geom[2] <= 0 or geom[3] <= 0:
            geom = None
    except (IndexError, ValueError):
        geom = None
    return mode, geom, "\n".join(lines[2:]).strip()

root = tk.Tk()
root.overrideredirect(True)
root.configure(bg="black")
label = tk.Label(root, bg="black", justify="center")
label.pack(expand=True, fill="both")
t0 = time.monotonic()
state = {"geom": None, "err_since": None}

def tick():
    now = time.monotonic()
    got = read_ctl()
    if got is None or got[0] == "close" or now - t0 > max_life:
        root.destroy()
        return
    mode, geom, text = got
    if geom and geom != state["geom"]:
        x, y, w, h = geom
        root.geometry(f"{w}x{h}+{x}+{y}")
        label.config(font=("Sans", max(14, h // 16), "bold"), wraplength=max(100, w - 40))
        state["geom"] = geom
    if mode == "error":
        if state["err_since"] is None:
            state["err_since"] = now
        if now - state["err_since"] > err_hold:
            root.destroy()
            return
        label.config(text=text, fg="#ffb000")
    else:
        state["err_since"] = None
        e = int(now - t0)
        label.config(text=f"{text}\n{e // 60}:{e % 60:02d}", fg="white")
    root.lift()
    root.after(250, tick)

tick()
root.mainloop()
PY
}

# player_notice_show: Open a panel for a slot, or update the existing one.
# Inputs: $1 slot, $2 mode (loading|error), $3 text, $4-$7 x y w h
# Outputs:
#   return — 0 if a panel is showing the request; 1 if it can't be drawn
#            (bad arguments, no DISPLAY/python3/tkinter) — callers continue
#   side effects — control/pid files; a background panel process
player_notice_show() {
    local slot="${1:-}" mode="${2:-loading}" text="${3:-}" x="${4:-}" y="${5:-}" w="${6:-}" h="${7:-}"
    _player_notice_valid_slot "$slot" || return 1
    [[ "$mode" == "loading" || "$mode" == "error" ]] || return 1
    [[ "$x" =~ ^[0-9]+$ && "$y" =~ ^[0-9]+$ && "$w" =~ ^[1-9][0-9]*$ && "$h" =~ ^[1-9][0-9]*$ ]] || return 1

    if player_notice_is_open "$slot"; then
        _player_notice_write_ctl "$slot" "$mode" "$x $y $w $h" "$text"
        return
    fi
    if ! _player_notice_can_draw; then
        echo "[player_notice] No panel for slot $slot (no DISPLAY, python3 or tkinter); continuing" >&2
        return 1
    fi
    local d
    d=$(_player_notice_dir) || return 1
    _player_notice_install_script || return 1
    _player_notice_write_ctl "$slot" "$mode" "$x $y $w $h" "$text" || return 1
    setsid python3 -I "$d/player_notice.py" "$d/notice-${slot}.ctl" \
        "$PLAYER_NOTICE_MAX_LIFE_S" "$PLAYER_NOTICE_ERROR_HOLD_S" \
        </dev/null >/dev/null 2>&1 &
    printf '%s\n' "$!" > "$d/notice-${slot}.pid"
    echo "[player_notice] Slot $slot panel ($mode) pid $!" >&2
    return 0
}

# player_notice_set: Change a live panel's mode and text, keeping its position.
# Returns 1 (no-op) if the slot has no live panel.
player_notice_set() {
    local slot="${1:-}" mode="${2:-}" text="${3:-}" geom
    _player_notice_valid_slot "$slot" || return 1
    [[ "$mode" == "loading" || "$mode" == "error" ]] || return 1
    player_notice_is_open "$slot" || return 1
    geom=$(_player_notice_read_ctl_line "$slot" 2)
    _player_notice_write_ctl "$slot" "$mode" "$geom" "$text"
}

# player_notice_move: Move a live panel to a new screen area (layout reflow).
# Returns 1 (no-op) if the slot has no live panel or the geometry is invalid.
player_notice_move() {
    local slot="${1:-}" x="${2:-}" y="${3:-}" w="${4:-}" h="${5:-}" d mode text
    _player_notice_valid_slot "$slot" || return 1
    [[ "$x" =~ ^[0-9]+$ && "$y" =~ ^[0-9]+$ && "$w" =~ ^[1-9][0-9]*$ && "$h" =~ ^[1-9][0-9]*$ ]] || return 1
    player_notice_is_open "$slot" || return 1
    d=$(_player_notice_dir) || return 1
    mode=$(_player_notice_read_ctl_line "$slot" 1)
    text=$(sed -n '3,$p' "$d/notice-${slot}.ctl" 2>/dev/null)
    _player_notice_write_ctl "$slot" "${mode:-loading}" "$x $y $w $h" "$text"
}

# player_notice_close: Close a slot's panel. Asks it to exit via the control
# file, waits up to PLAYER_NOTICE_CLOSE_WAIT_S, then signals it — only if the
# PID is still our panel script. Idempotent; always returns 0.
player_notice_close() {
    local slot="${1:-}" d pid _i
    _player_notice_valid_slot "$slot" || return 0
    d=$(_player_notice_dir) || return 0
    if pid=$(_player_notice_pid "$slot"); then
        printf 'close\n' > "$d/notice-${slot}.ctl" 2>/dev/null || true
        for (( _i = 0; _i < PLAYER_NOTICE_CLOSE_WAIT_S * 10; _i++ )); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.1
        done
        if pid=$(_player_notice_pid "$slot"); then
            kill -TERM "$pid" 2>/dev/null || true
        fi
        echo "[player_notice] Slot $slot panel closed" >&2
    fi
    rm -f "$d/notice-${slot}.ctl" "$d/notice-${slot}.pid" 2>/dev/null || true
    return 0
}

# player_notice_close_all: Close every slot's panel (session end).
player_notice_close_all() {
    local s
    for (( s = 1; s <= ${MCSS_MAX_PLAYERS:-4}; s++ )); do
        player_notice_close "$s"
    done
}
