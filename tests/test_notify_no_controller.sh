#!/bin/bash
set -euo pipefail

# =============================================================================
# Test Suite: _notify_no_controller_docked (#125)
# =============================================================================
# #125: docked_flow's no-controller startup timeout used to be log-only,
# reading as a silent crash (error sounds, black screen, kicked back to the
# library, no explanation — the reason was only visible in the debug log).
# _notify_no_controller_docked wraps the fix: a best-effort mcss_notify_user
# call, self-dismissing after 8s (PRINCIPLES #6 — a user with no controller
# connected has no way to dismiss a modal dialog themselves).
#
# This suite ONLY calls the extracted notify wrapper directly — never
# docked_flow itself, which spawns real monitors/FIFO machinery and must
# never be exercised raw in this environment (see the test_orchestrator kill
# hazard memory: fixture PIDs can real-kill unrelated processes here). Source
# minecraftSplitscreen.sh (which defines every function via `source`, no
# flow is *run*) to reach the function, exactly like test_kwin_wrapper.sh and
# test_home_bwrap_bind.sh already do safely.
#
# #274 (cases 3-6): when the only controller is a Valve Steam Controller (e.g.
# its wireless receiver, 28de:1305), the message says so instead of "No
# controller detected". steam_controller_present reads a fixture
# /proc/bus/input/devices via PROC_INPUT_DEVICES, never the host's.
# Mutation checks: Steam Controller check dropped → case 3 red; the Steam
# virtual (11ff) or the Deck built-in (1205) counted as a Steam Controller →
# case 4 red; DS4 counted → case 5 red; unreadable proc not failing open →
# case 6 red.
#
# Run: bash tests/test_notify_no_controller.sh
# =============================================================================

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"

FAILURES=0
PASSES=0
assert_contains() {
    local desc="$1" haystack="$2" needle="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        echo "[FAIL] $desc — expected to find: $needle" >&2
        echo "  --- actual ---" >&2
        echo "$haystack" | sed 's/^/  /' >&2
        FAILURES=$((FAILURES + 1))
    else
        echo "[PASS] $desc"
        PASSES=$((PASSES + 1))
    fi
}
assert_equals() {
    local desc="$1" actual="$2" expected="$3"
    if [[ "$actual" != "$expected" ]]; then
        echo "[FAIL] $desc — expected '$expected', got '$actual'" >&2
        FAILURES=$((FAILURES + 1))
    else
        echo "[PASS] $desc"
        PASSES=$((PASSES + 1))
    fi
}

# shellcheck source=/dev/null
source "$REPO_ROOT/minecraftSplitscreen.sh"
# #286: cases 1-6 and 2 exercise the pop-up fallback, so the real #281 panel
# must be unable to draw here (no DISPLAY), whatever machine runs the suite.
unset DISPLAY

if ! declare -f _notify_no_controller_docked >/dev/null 2>&1; then
    echo "[FAIL] _notify_no_controller_docked not defined after sourcing minecraftSplitscreen.sh" >&2
    exit 1
fi

# --- Case 1: mcss_notify_user available — called with title/body/timeout ---
_CALL_LOG="$(mktemp)"
trap 'rm -f "$_CALL_LOG"' EXIT
mcss_notify_user() { printf '%s\n' "$*" >> "$_CALL_LOG"; }
_notify_no_controller_docked
_calls="$(cat "$_CALL_LOG")"
assert_equals "exactly one mcss_notify_user call" "$(wc -l < "$_CALL_LOG" | tr -d ' ')" "1"
assert_contains "title is Minecraft Splitscreen" "$_calls" "Minecraft Splitscreen"
assert_contains "message explains WHY (no controller)" "$_calls" "No controller detected"
assert_contains "message explains WHAT'S NEEDED (external controller)" "$_calls" "external controller"
assert_contains "self-dismisses (bounded, not an unbounded modal — PRINCIPLES #6)" "$_calls" "8"
unset -f mcss_notify_user

# --- Cases 3-6 (#274): Steam Controller-specific message --------------------
_FIX_DIR="$(mktemp -d)"
trap 'rm -f "$_CALL_LOG"; rm -rf -- "$_FIX_DIR"' EXIT
# _dev <vendor> <product> <name> <handlers>: one /proc/bus/input/devices block
_dev() {
    printf 'I: Bus=0003 Vendor=%s Product=%s Version=0111\nN: Name="%s"\nP: Phys=usb-0000:00:00.0-1/input0\nS: Sysfs=/devices/x/input/input%s\nU: Uniq=\nH: Handlers=%s\nB: KEY=1\n\n' \
        "$1" "$2" "$3" "$RANDOM" "$4"
}
PUCK="$(_dev 28de 1305 'Valve Software Steam Controller Puck' 'event20')"
VIRT="$(_dev 28de 11ff 'Microsoft X-Box 360 pad 0' 'event21 js0')"
DECK="$(_dev 28de 1205 'Valve Software Steam Deck Controller' 'event7')"
DS4="$(_dev 054c 09cc 'Wireless Controller' 'event22 js1')"
# _notify_with <devices text|MISSING>: run the wrapper against a fixture proc
# file; prints the single notify message it sent.
_notify_with() {
    local f="$_FIX_DIR/devices"
    rm -f "$f"
    [[ "$1" != "MISSING" ]] && printf '%s\n' "$1" > "$f"
    : > "$_CALL_LOG"
    (
        mcss_notify_user() { printf '%s\n' "$*" >> "$_CALL_LOG"; }
        PROC_INPUT_DEVICES="$f" _notify_no_controller_docked 2>/dev/null
    )
    cat "$_CALL_LOG"
}
_out="$(_notify_with "$PUCK"$'\n\n'"$VIRT")"
assert_contains "case 3: Steam Controller receiver + Steam virtual → Steam Controller message" "$_out" "Steam Controllers can't be split-screen players"
assert_contains "case 3: names the controllers that work" "$_out" "PlayStation, Xbox or 8BitDo"
_out="$(_notify_with "$DECK"$'\n\n'"$VIRT")"
assert_contains "case 4: Deck built-in + Steam virtual only → generic message" "$_out" "No controller detected"
_out="$(_notify_with "$DS4"$'\n\n'"$VIRT")"
assert_contains "case 5: a DS4 is not a Steam Controller → generic message" "$_out" "No controller detected"
_out="$(_notify_with MISSING)"
assert_contains "case 6: unreadable device list fails open → generic message" "$_out" "No controller detected"
assert_equals "case 6: still exactly one notify call" "$(wc -l < "$_CALL_LOG" | tr -d ' ')" "1"

# --- Cases 7-8 (#286): the stop is shown on the #281 panel when it can draw --
_PANEL_LOG="$_FIX_DIR/panel.log"
_panel_run() {   # $1 = what the stub player_notice_show returns
    : > "$_CALL_LOG"; : > "$_PANEL_LOG"
    (
        mcss_notify_user() { printf '%s\n' "$*" >> "$_CALL_LOG"; }
        mcss_resolve_screen() { MCSS_SCREEN_W=1920; MCSS_SCREEN_H=1080; }
        player_notice_show() { printf 'show %s\n' "$*" >> "$_PANEL_LOG"; return "$_SHOW_RC"; }
        player_notice_close() { printf 'close %s\n' "$*" >> "$_PANEL_LOG"; }
        sleep() { printf 'sleep %s\n' "$*" >> "$_PANEL_LOG"; }
        _SHOW_RC="$1" PROC_INPUT_DEVICES="$_FIX_DIR/devices" _notify_no_controller_docked 2>/dev/null
    )
}
printf '%s\n' "$PUCK"$'\n\n'"$VIRT" > "$_FIX_DIR/devices"
_panel_run 0
_plog="$(cat "$_PANEL_LOG")"
assert_contains "case 7: full-screen error panel on slot 1" "$_plog" "show 1 error"
assert_contains "case 7: panel covers the whole screen" "$_plog" "0 0 1920 1080"
assert_contains "case 7: panel carries the reason" "$_plog" "Steam Controllers can't be split-screen players"
assert_contains "case 7: held for ORCHESTRATOR_STOP_NOTICE_HOLD_S" "$_plog" "sleep $ORCHESTRATOR_STOP_NOTICE_HOLD_S"
assert_contains "case 7: our panel is closed before exit" "$_plog" "close 1"
assert_equals "case 7: no pop-up when the panel showed" "$(wc -l < "$_CALL_LOG" | tr -d ' ')" "0"
_panel_run 1
assert_equals "case 8: panel can't draw → exactly one pop-up fallback" "$(wc -l < "$_CALL_LOG" | tr -d ' ')" "1"
assert_equals "case 8: no hold when nothing is on screen" "$(grep -c '^sleep' "$_PANEL_LOG" || true)" "0"

# --- Case 2: mcss_notify_user unavailable — no-op, does not error -----------
> "$_CALL_LOG"
unset -f mcss_notify_user 2>/dev/null || true
if declare -f mcss_notify_user >/dev/null 2>&1; then
    echo "[FAIL] setup: mcss_notify_user should be undefined for this case" >&2
    FAILURES=$((FAILURES + 1))
else
    if _notify_no_controller_docked; then
        echo "[PASS] no-op when mcss_notify_user is unavailable (fails open, no error)"
        PASSES=$((PASSES + 1))
    else
        echo "[FAIL] _notify_no_controller_docked should not error when mcss_notify_user is missing" >&2
        FAILURES=$((FAILURES + 1))
    fi
fi

echo
# Standard summary footer — the line .github/workflows/ci.yml parses for every
# suite (X/Y tests passed.); exit status is the gate.
echo "$PASSES/$((PASSES + FAILURES)) tests passed."
if (( FAILURES == 0 )); then
    exit 0
else
    exit 1
fi
