#!/bin/bash
set -euo pipefail

# =============================================================================
# Test Suite: per-player loading / error panel (#281)
# =============================================================================
# Part A runs the real panel program (player_notice.py, extracted from
# modules/player_notice.sh) against a fake tkinter on a simulated clock, so the
# control-file behaviour is checked without a display.
# Part B checks the bash side (modules/player_notice.sh) with a stub python3
# that stands in for the panel process.
# Part C checks the launcher wiring: the shared layout rule, the account check,
# apply_layout following a reflow, and spawn_instance's panel calls.
# Run: bash tests/test_player_notice.sh
# =============================================================================

readonly TEST_TOTAL=17

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

TESTS_PASSED=0
TESTS_FAILED=0
_pass() { echo "[PASS] $1"; TESTS_PASSED=$((TESTS_PASSED + 1)); }
_fail() { echo "[FAIL] $1 — $2"; TESTS_FAILED=$((TESTS_FAILED + 1)); }

WORK=$(mktemp -d)
cleanup() {
    # Stop only stub panels this suite started (their PIDs are in its pid files).
    local f p
    for f in "$WORK"/helper/notice-*.pid; do
        [[ -f "$f" ]] || continue
        p=$(cat "$f" 2>/dev/null || true)
        [[ "$p" =~ ^[0-9]+$ ]] && kill "$p" 2>/dev/null || true
    done
    [[ -n "${FOREIGN_PID:-}" ]] && kill "$FOREIGN_PID" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

# --- Part A: the panel program on a fake tkinter ------------------------------

PANEL_PY="$WORK/player_notice.py"
# Part B later puts a stub python3 first on PATH; Part A needs the real one.
REAL_PYTHON3=$(command -v python3 || true)
sed -n "/<<'PY'$/,/^PY$/p" "$REPO_ROOT/modules/player_notice.sh" | sed '1d;$d' > "$PANEL_PY"

# _run_panel <name> <ctl-content> <max_life> <err_hold> <script-json> [max_t]
# Runs the panel; its event log ends up in $WORK/<name>.log.
_run_panel() {
    local name="$1" content="$2" life="$3" hold="$4" script="$5" max_t="${6:-300}"
    local ctl="$WORK/$name.ctl"
    printf '%s' "$content" > "$ctl"
    script="${script//@CTL@/$ctl}"
    : > "$WORK/$name.log"
    FAKE_TK_LOG="$WORK/$name.log" FAKE_TK_SCRIPT="$script" FAKE_TK_MAX_T="$max_t" \
        PYTHONPATH="$SCRIPT_DIR/fake_tkinter" timeout 20 "$REAL_PYTHON3" "$PANEL_PY" "$ctl" "$life" "$hold" \
        >/dev/null 2>&1 || true
}
_destroy_t() { jq -r 'select(.ev=="destroy") | .t' "$WORK/$1.log" | head -1; }

test_a1() {
    _run_panel a1 $'loading\n640 0 640 360\nPlayer 2\nloading Minecraft…\n' 200 30 \
        '[[5.0, "@CTL@", "close\n"]]'
    local geom label
    geom=$(jq -r 'select(.ev=="geometry") | .value' "$WORK/a1.log" | head -1)
    label=$(jq -c 'select(.ev=="label" and (.text|test("0:04"))) | .text' "$WORK/a1.log" | head -1)
    if [[ "$geom" == "640x360+640+0" && "$label" == '"Player 2\nloading Minecraft…\n0:04"' ]] \
        && grep -q '"ev": "overrideredirect", "value": true' "$WORK/a1.log"; then
        _pass "A1 — loading panel placed in the slot's area, text plus running clock"
    else
        _fail "A1" "geom=$geom label=$label"
    fi
}

test_a2() {
    _run_panel a2 $'loading\n0 0 100 100\nx\n' 200 30 '[[3.0, "@CTL@", "close\n"]]'
    local t; t=$(_destroy_t a2)
    if [[ -n "$t" ]] && awk "BEGIN{exit !($t >= 3 && $t <= 3.5)}"; then
        _pass "A2 — 'close' in the control file ends the panel within 0.5 s"
    else
        _fail "A2" "destroy at '$t'"
    fi
}

test_a3() {
    _run_panel a3 $'loading\n0 0 100 100\nx\n' 200 5 \
        '[[2.0, "@CTL@", "error\n0 0 100 100\nPlayer 1 didn'"'"'t start\n"]]'
    local t fg; t=$(_destroy_t a3)
    fg=$(jq -r 'select(.ev=="label" and .fg=="#ffb000") | .text' "$WORK/a3.log" | head -1)
    if [[ "$fg" == "Player 1 didn't start" && -n "$t" ]] && awk "BEGIN{exit !($t >= 7 && $t <= 7.6)}"; then
        _pass "A3 — error text shown without a clock, panel ends after the hold"
    else
        _fail "A3" "fg_text=$fg destroy=$t"
    fi
}

test_a4() {
    _run_panel a4 $'loading\n0 0 100 100\nx\n' 10 30 '[]'
    local t; t=$(_destroy_t a4)
    if [[ -n "$t" ]] && awk "BEGIN{exit !($t >= 10 && $t <= 10.5)}"; then
        _pass "A4 — panel ends by itself at its maximum lifetime"
    else
        _fail "A4" "destroy at '$t'"
    fi
}

test_a5() {
    _run_panel a5 $'loading\n0 0 1280 800\nx\n' 200 30 \
        '[[4.0, "@CTL@", "loading\n640 0 640 400\nx\n"], [6.0, "@CTL@", null]]'
    local geoms t
    geoms=$(jq -r 'select(.ev=="geometry") | .value' "$WORK/a5.log" | paste -sd' ')
    t=$(_destroy_t a5)
    if [[ "$geoms" == "1280x800+0+0 640x400+640+0" && -n "$t" ]] && awk "BEGIN{exit !($t >= 6 && $t <= 6.5)}"; then
        _pass "A5 — panel follows a geometry change; a deleted control file ends it"
    else
        _fail "A5" "geoms=$geoms destroy=$t"
    fi
}

# --- Part B: the bash module with a stub panel --------------------------------

STUB_BIN="$WORK/bin"
mkdir -p "$STUB_BIN" "$WORK/helper"
cat > "$STUB_BIN/python3" <<'STUB'
#!/bin/bash
# Stub panel: "-I -c ..." answers the tkinter probe; "-I <script> <ctl> ..." acts
# like the panel (exits on 'close' or a missing control file), bounded to 30 s.
[[ "${1:-}" == "-I" ]] && shift
[[ "${1:-}" == "-c" ]] && exit 0
ctl="${2:-}"
for (( i = 0; i < 300; i++ )); do
    [[ -f "$ctl" ]] || exit 0
    [[ "$(head -1 "$ctl")" == "close" ]] && exit 0
    sleep 0.1
done
STUB
chmod +x "$STUB_BIN/python3"
export PATH="$STUB_BIN:$PATH"
export DISPLAY=":99"
export MCSS_HELPER_DIR="$WORK/helper"

source "$REPO_ROOT/modules/player_notice.sh"
H="$WORK/helper"

test_b1() {
    player_notice_show 2 loading $'Player 2\nloading Minecraft…' 640 0 640 360 2>/dev/null
    local pid ctl
    pid=$(cat "$H/notice-2.pid" 2>/dev/null || true)
    ctl=$(cat "$H/notice-2.ctl" 2>/dev/null || true)
    if [[ "$ctl" == $'loading\n640 0 640 360\nPlayer 2\nloading Minecraft…' ]] \
        && kill -0 "$pid" 2>/dev/null && player_notice_is_open 2 && [[ -f "$H/player_notice.py" ]]; then
        _pass "B1 — show writes the control file, starts one panel and tracks its PID in a file"
    else
        _fail "B1" "pid=$pid ctl=$ctl"
    fi
}

test_b2() {
    local pid_before pid_after
    pid_before=$(cat "$H/notice-2.pid")
    player_notice_set 2 error "Player 2 can't start" 2>/dev/null
    player_notice_show 2 error "Player 2 can't start" 640 0 640 360 2>/dev/null
    pid_after=$(cat "$H/notice-2.pid")
    if [[ "$(cat "$H/notice-2.ctl")" == $'error\n640 0 640 360\nPlayer 2 can\'t start' \
          && "$pid_before" == "$pid_after" && "$(pgrep -fc "$H/player_notice.py" || true)" == 1 ]]; then
        _pass "B2 — set/show on an open panel update it in place (no second process)"
    else
        _fail "B2" "ctl=$(cat "$H/notice-2.ctl") pids=$pid_before/$pid_after"
    fi
}

test_b3() {
    player_notice_move 2 0 0 1280 400 2>/dev/null
    local rc=0
    player_notice_move 3 0 0 10 10 2>/dev/null || rc=$?
    if [[ "$(cat "$H/notice-2.ctl")" == $'error\n0 0 1280 400\nPlayer 2 can\'t start' && "$rc" == 1 \
          && ! -e "$H/notice-3.ctl" ]]; then
        _pass "B3 — move updates only the geometry; a slot without a panel is a no-op"
    else
        _fail "B3" "ctl=$(cat "$H/notice-2.ctl") rc=$rc"
    fi
}

test_b4() {
    local pid; pid=$(cat "$H/notice-2.pid")
    player_notice_close 2 2>/dev/null
    local alive=0; kill -0 "$pid" 2>/dev/null && alive=1
    player_notice_close 2 2>/dev/null   # idempotent
    if (( alive == 0 )) && [[ ! -e "$H/notice-2.ctl" && ! -e "$H/notice-2.pid" ]] && ! player_notice_is_open 2; then
        _pass "B4 — close ends the panel and removes its files; closing twice is fine"
    else
        _fail "B4" "alive=$alive files=$(ls "$H")"
    fi
}

test_b5() {
    sleep 30 & FOREIGN_PID=$!
    printf '%s\n' "$FOREIGN_PID" > "$H/notice-3.pid"
    player_notice_close 3 2>/dev/null
    if kill -0 "$FOREIGN_PID" 2>/dev/null && ! player_notice_is_open 3; then
        _pass "B5 — a recorded PID that isn't our panel is never signalled"
    else
        _fail "B5" "foreign process was killed or counted as a panel"
    fi
    kill "$FOREIGN_PID" 2>/dev/null || true; FOREIGN_PID=""
}

test_b6() {
    local rc1=0 rc2=0 rc3=0 rc4=0
    DISPLAY="" player_notice_show 1 loading x 0 0 10 10 2>/dev/null || rc1=$?
    player_notice_show 5 loading x 0 0 10 10 2>/dev/null || rc2=$?
    player_notice_show 1 loading x 0 0 0 10 2>/dev/null || rc3=$?
    player_notice_show 1 blink x 0 0 10 10 2>/dev/null || rc4=$?
    if [[ "$rc1$rc2$rc3$rc4" == "1111" && ! -e "$H/notice-1.ctl" && ! -e "$H/notice-1.pid" ]]; then
        _pass "B6 — no DISPLAY, bad slot, bad size or bad mode: refused, nothing started or written"
    else
        _fail "B6" "rcs=$rc1$rc2$rc3$rc4 files=$(ls "$H")"
    fi
}

# --- Part C: launcher wiring ---------------------------------------------------

source "$REPO_ROOT/modules/utilities.sh"
source "$REPO_ROOT/modules/controller_monitor.sh"
source "$REPO_ROOT/modules/window_manager.sh"
source "$REPO_ROOT/modules/instance_lifecycle.sh"

test_c1() {
    local q3 q4 h4 f2 rc=0
    q3=$(slot_screen_area 3 "1 2 3" 1280 800)
    q4=$(slot_screen_area 4 "1 2 4" 1280 800)
    h4=$(slot_screen_area 4 "2 4" 1280 800)
    f2=$(slot_screen_area 2 "2" 1280 800)
    slot_screen_area 1 "2 3" 1280 800 >/dev/null || rc=$?
    if [[ "$q3" == "0 400 640 400" && "$q4" == "640 400 640 400" && "$h4" == "0 400 1280 400" && "$f2" == "0 0 1280 800" && "$rc" == 1 ]]; then
        _pass "C1 — slot_screen_area: quad by slot, halves/full by order, inactive slot refused"
    else
        _fail "C1" "q3=$q3 q4=$q4 h4=$h4 f2=$f2 rc=$rc"
    fi
}

test_c2() {
    local root="$WORK/launcher" rc_present=0 rc_missing=0 rc_nofile=0
    mkdir -p "$root"
    MCSS_LAUNCHER_ROOT="$root"
    _polymc_account_present Player1 || rc_nofile=$?
    echo '{"accounts":[{"profile":{"name":"P1"}},{"profile":{"name":"Player2"}}]}' > "$root/accounts.json"
    _polymc_account_present Player2 || rc_present=$?
    _polymc_account_present Player1 || rc_missing=$?
    if [[ "$rc_present$rc_missing$rc_nofile" == "012" ]]; then
        _pass "C2 — account check: present 0, missing 1, can't tell 2"
    else
        _fail "C2" "present=$rc_present missing=$rc_missing nofile=$rc_nofile"
    fi
}

test_c3() {
    local calls="$WORK/c3.calls"
    : > "$calls"
    (
        player_notice_move() { echo "move $*" >> "$calls"; }
        _position_slot() { :; }
        _get_wid_from_state() { echo ""; }
        _verify_window_geometry() { :; }
        mcss_resolve_paths() { MCSS_GEOM_DIR="$WORK/geom"; }
        unset -f dex_list_windows 2>/dev/null || true
        WINDOW_MANAGER_REASSERT=0 apply_layout "1 2" 1280 800 2>/dev/null
    )
    if [[ "$(cat "$calls")" == $'move 1 0 0 1280 400\nmove 2 0 400 1280 400' ]]; then
        _pass "C3 — apply_layout moves each loading panel to the slot's new area"
    else
        _fail "C3" "calls=$(cat "$calls")"
    fi
}

# _c_spawn <name> <accounts-json|""> <poll_for_window rc> <java_pid|""> — run
# spawn_instance for slot 2 with everything external stubbed; record panel calls
# and the layout call, in order, to $WORK/<name>.calls.
_c_spawn() {
    local name="$1" accounts="$2" win_rc="$3" jpid="$4"
    local root="$WORK/$name-root" calls="$WORK/$name.calls"
    mkdir -p "$root/instances/latestUpdate-2/.minecraft"
    [[ -n "$accounts" ]] && echo "$accounts" > "$root/accounts.json"
    : > "$calls"
    (
        MCSS_LAUNCHER_ROOT="$root"
        SPLITSCREEN_STATE="$root/state.json"
        _ensure_state_file docked 2>/dev/null
        _slot_notice() { echo "notice $2 ${3//$'\n'/|}" >> "$calls"; }
        player_notice_close() { echo "close $1" >> "$calls"; }
        _poll_for_java() { [[ -n "$jpid" ]] && echo "$jpid"; return 0; }
        _poll_for_window() { return "$win_rc"; }
        sync_apply_layout() { echo "layout" >> "$calls"; }
        _build_bwrap_command() { echo "sleep 5"; }
        _build_direct_command() { echo "sleep 5"; }
        BWRAP_CMD="$STUB_BIN/python3" spawn_instance 2 /dev/input/event4 /dev/input/js1 >/dev/null 2>&1 || true
    )
}

test_c4() {
    _c_spawn c4 '{"accounts":[{"profile":{"name":"P1"}},{"profile":{"name":"P2"}}]}' 1 ""
    if head -1 "$WORK/c4.calls" | grep -q "^notice error Player 2 can't start|No PolyMC account named Player2." \
        && ! grep -q "notice loading" "$WORK/c4.calls"; then
        _pass "C4 — missing account: the panel says which account is missing (and the launch still runs)"
    else
        _fail "C4" "calls=$(cat "$WORK/c4.calls")"
    fi
}

test_c5() {
    _c_spawn c5 '{"accounts":[{"profile":{"name":"Player2"}}]}' 0 "$$"
    if [[ "$(cat "$WORK/c5.calls")" == $'notice loading Player 2|loading Minecraft…\nclose 2\nlayout' ]]; then
        _pass "C5 — normal start: loading panel, closed BEFORE the window is placed"
    else
        _fail "C5" "calls=$(cat "$WORK/c5.calls")"
    fi
}

test_c6() {
    _c_spawn c6 '{"accounts":[{"profile":{"name":"Player2"}}]}' 1 ""
    local c; c=$(cat "$WORK/c6.calls")
    if [[ "$c" == *"notice error Player 2 didn't start|Minecraft did not launch"* && "$c" != *"close 2"* ]]; then
        _pass "C6 — Minecraft never starts: the panel says so"
    else
        _fail "C6" "calls=$c"
    fi
}

echo "=== Player notice panel (#281) test suite ==="
echo ""
if [[ -n "$REAL_PYTHON3" ]] && command -v jq >/dev/null 2>&1; then
    test_a1; test_a2; test_a3; test_a4; test_a5
else
    echo "[SKIP] Part A needs python3 and jq"
fi
test_b1; test_b2; test_b3; test_b4; test_b5; test_b6
test_c1; test_c2; test_c3; test_c4; test_c5; test_c6

echo ""
echo "$TESTS_PASSED/$TEST_TOTAL tests passed."
if (( TESTS_FAILED == 0 && TESTS_PASSED == TEST_TOTAL )); then exit 0; else exit 1; fi
