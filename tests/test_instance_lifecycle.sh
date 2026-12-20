#!/bin/bash
set -euo pipefail

# =============================================================================
# Test Suite: instance_lifecycle.sh
# =============================================================================
# Uses mock bwrap, mock PolyMC, and temp state files.
# No hardware, root, or Steam client required.
# Run: bash tests/test_instance_lifecycle.sh
# =============================================================================

readonly TEST_TOTAL=27

# Fixture PIDs for the T4.5/T4.8 state files. teardown_instance sends
# process-GROUP kills — kill -TERM "-${bwrap_pid}", then kill -KILL
# "-${bwrap_pid}" / kill -9 "$java_pid" — to whatever PID the state file
# names, so every fixture MUST exceed kernel.pid_max: the kernel never assigns
# a PID/PGID above that cap, so these can never resolve to a live process or
# group. (Same guard as tests/test_orchestrator.sh — the old literals
# 99998/99999 and 11110..44440 were BELOW pid_max on every Linux and a group
# kill on a reachable PGID has SIGKILLed a live session before; PRINCIPLES #7.)
readonly FIXTURE_BWRAP_PID_1=4999910
readonly FIXTURE_JAVA_PID_1=4999911
readonly FIXTURE_BWRAP_PID_2=4999920
readonly FIXTURE_JAVA_PID_2=4999922
readonly FIXTURE_BWRAP_PID_3=4999930
readonly FIXTURE_JAVA_PID_3=4999933
readonly FIXTURE_BWRAP_PID_4=4999940
readonly FIXTURE_JAVA_PID_4=4999944

_pid_max=$(cat /proc/sys/kernel/pid_max)
for _fixture_pid in "$FIXTURE_BWRAP_PID_1" "$FIXTURE_JAVA_PID_1" \
    "$FIXTURE_BWRAP_PID_2" "$FIXTURE_JAVA_PID_2" \
    "$FIXTURE_BWRAP_PID_3" "$FIXTURE_JAVA_PID_3" \
    "$FIXTURE_BWRAP_PID_4" "$FIXTURE_JAVA_PID_4"; do
    if (( _fixture_pid <= _pid_max )); then
        echo "FATAL: fixture PID $_fixture_pid <= pid_max $_pid_max." >&2
        echo "teardown_instance does process-GROUP kills on the state-file" >&2
        echo "PID; a reachable fixture PID risks hitting a REAL process group" >&2
        echo "in an un-namespaced run. Refusing to run." >&2
        exit 1
    fi
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# instance_lifecycle calls window_manager functions (compute_grid_mode, apply_layout, _kill_placeholder)
# Fix #51 (D13): _vendor_of_js_node consumes controller_monitor's
# parse_input_device_blocks — source it first, same relative order as
# runtime_modules.list.
source "$REPO_ROOT/modules/controller_monitor.sh"
source "$REPO_ROOT/modules/window_manager.sh"
source "$REPO_ROOT/modules/instance_lifecycle.sh"

TESTS_PASSED=0
TESTS_FAILED=0

_pass() {
    echo "[PASS] $1"
    TESTS_PASSED=$((TESTS_PASSED + 1))
}

_fail() {
    echo "[FAIL] $1 — $2"
    TESTS_FAILED=$((TESTS_FAILED + 1))
}

# =============================================================================
# Test T4.2 — state file atomic write (no .tmp left behind)
# =============================================================================
test_t4_2() {
    local tmpdir
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' RETURN

    local state_file="$tmpdir/splitscreen_state.json"
    SPLITSCREEN_STATE="$state_file"

    # Call update_slot_state
    update_slot_state 1 '{"active": true, "pid": 999}'

    # Verify state file is valid JSON
    if jq -e '.' "$state_file" >/dev/null 2>&1; then
        # Verify no .tmp file left behind
        local tmp_count
        tmp_count=$(find "$(dirname "$state_file")" -maxdepth 1 -name '*.tmp.*' 2>/dev/null | wc -l)
        if (( tmp_count == 0 )); then
            _pass "T4.2 — state file atomic write: valid JSON, no .tmp leftover"
        else
            _fail "T4.2" "$tmp_count .tmp file(s) left behind"
        fi
    else
        _fail "T4.2" "state file is not valid JSON"
    fi
}

# =============================================================================
# Test T4.3 — get_active_slots returns space-separated, ascending
# =============================================================================
test_t4_3() {
    local tmpdir
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' RETURN

    local state_file="$tmpdir/splitscreen_state.json"
    SPLITSCREEN_STATE="$state_file"

    # Set up: slots 1 and 3 active, 2 and 4 inactive
    cat > "$state_file" <<'JSON'
{"mode":"docked","slots":{"1":{"active":true,"pid":100,"event_node":"/dev/input/event3","js_node":"/dev/input/js0","bwrap_pid":50},"2":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null},"3":{"active":true,"pid":300,"event_node":"/dev/input/event5","js_node":"/dev/input/js2","bwrap_pid":150},"4":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null}}}
JSON

    local result
    result=$(get_active_slots)

    if [[ "$result" == "1 3" ]]; then
        _pass "T4.3 — get_active_slots: '1 3' (space-separated, ascending)"
    else
        _fail "T4.3" "expected '1 3', got '$result'"
    fi
}

# =============================================================================
# Test T4.4 — slot_is_active exit codes
# =============================================================================
test_t4_4() {
    local tmpdir
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' RETURN

    local state_file="$tmpdir/splitscreen_state.json"
    SPLITSCREEN_STATE="$state_file"

    cat > "$state_file" <<'JSON'
{"mode":"docked","slots":{"1":{"active":true,"pid":100,"event_node":"/dev/input/event3","js_node":"/dev/input/js0","bwrap_pid":50},"2":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null},"3":{"active":true,"pid":300,"event_node":"/dev/input/event5","js_node":"/dev/input/js2","bwrap_pid":150},"4":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null}}}
JSON

    local test_failed=0
    local exit_code

    set +e
    slot_is_active 1; exit_code=$?; set -e
    if (( exit_code != 0 )); then _fail "T4.4.1" "slot 1 should be active"; test_failed=1; fi

    set +e
    slot_is_active 2; exit_code=$?; set -e
    if (( exit_code != 1 )); then _fail "T4.4.2" "slot 2 should be inactive"; test_failed=1; fi

    set +e
    slot_is_active 3; exit_code=$?; set -e
    if (( exit_code != 0 )); then _fail "T4.4.3" "slot 3 should be active"; test_failed=1; fi

    set +e
    slot_is_active 4; exit_code=$?; set -e
    if (( exit_code != 1 )); then _fail "T4.4.4" "slot 4 should be inactive"; test_failed=1; fi

    if (( test_failed == 0 )); then
        _pass "T4.4 — slot_is_active: all 4 exit codes correct"
    fi
}

# =============================================================================
# Test T4.5 — teardown_instance marks slot inactive
# =============================================================================
test_t4_5() {
    local tmpdir
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' RETURN

    local state_file="$tmpdir/splitscreen_state.json"
    SPLITSCREEN_STATE="$state_file"
    MCSS_LAUNCHER_ROOT="$tmpdir"
    MCSS_GEOM_DIR="$tmpdir/geom"   # never the production /tmp/mcss-geom cache

    # Set up: slot 2 active with an unreachable (> pid_max) PID pair, so the
    # real group kill in teardown_instance can only ever miss.
    cat > "$state_file" <<JSON
{"mode":"docked","slots":{"1":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null},"2":{"active":true,"pid":${FIXTURE_JAVA_PID_2},"event_node":"/dev/input/event4","js_node":"/dev/input/js1","bwrap_pid":${FIXTURE_BWRAP_PID_2}},"3":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null},"4":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null}}}
JSON

    # Tear down slot 2 (suppress stderr noise from failed kills)
    teardown_instance 2 2>/dev/null || true

    # Verify state file shows slot 2 as inactive
    local active
    active=$(jq -r '.slots["2"].active' "$state_file")
    local pid
    pid=$(jq -r '.slots["2"].pid' "$state_file")
    local bwrap_pid
    bwrap_pid=$(jq -r '.slots["2"].bwrap_pid' "$state_file")

    if [[ "$active" == "false" && "$pid" == "null" && "$bwrap_pid" == "null" ]]; then
        _pass "T4.5 — teardown_instance marks slot inactive with null pids/nodes"
    else
        _fail "T4.5" "active=$active pid=$pid bwrap_pid=$bwrap_pid (expected false/null/null)"
    fi
}

# =============================================================================
# Test T4.6 — bwrap unavailable → exit 1 with clear message
# =============================================================================
test_t4_6() {
    local tmpdir
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' RETURN

    # Create an empty dir with no bwrap
    local empty_dir="$tmpdir/empty"
    mkdir -p "$empty_dir"

    local state_file="$tmpdir/splitscreen_state.json"
    SPLITSCREEN_STATE="$state_file"
    MCSS_LAUNCHER_ROOT="$tmpdir"

    local stderr_output
    local exit_code

    set +e
    stderr_output=$(PATH="$empty_dir" BWRAP_CMD="nonexistent_bwrap" spawn_instance 1 /dev/input/event3 /dev/input/js0 2>&1 >/dev/null)
    exit_code=$?
    set -e

    if (( exit_code == 1 )) && echo "$stderr_output" | grep -qi "bwrap"; then
        _pass "T4.6 — bwrap unavailable: exit 1 with 'bwrap' in error message"
    else
        _fail "T4.6" "exit_code=$exit_code, stderr='$stderr_output'"
    fi
}

# =============================================================================
# Test T4.7 — spawn_instance writes correct state fields
# =============================================================================
test_t4_7() {
    local tmpdir
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' RETURN

    local state_file="$tmpdir/splitscreen_state.json"
    SPLITSCREEN_STATE="$state_file"
    MCSS_LAUNCHER_ROOT="$tmpdir"

    local mock_bin="$tmpdir/mock_bin"
    mkdir -p "$mock_bin"

    # Mock bwrap: immediately exits with success (simulates short-lived process)
    cat > "$mock_bin/bwrap" <<'MOCKBWRAP'
#!/bin/bash
echo "mock bwrap: $@" >&2
exit 0
MOCKBWRAP
    chmod +x "$mock_bin/bwrap"

    # Mock pgrep: returns a fake PID
    cat > "$mock_bin/pgrep" <<'MOCKPGREP'
#!/bin/bash
echo "12345"
MOCKPGREP
    chmod +x "$mock_bin/pgrep"

    # Mock xdotool: returns a fake window ID
    cat > "$mock_bin/xdotool" <<'MOCKXDOTOOL'
#!/bin/bash
echo "99999"
MOCKXDOTOOL
    chmod +x "$mock_bin/xdotool"

    # Mock PolyMC launcher
    cat > "$tmpdir/PolyMC.AppImage" <<'MOCKPOLY'
#!/bin/bash
exit 0
MOCKPOLY
    chmod +x "$tmpdir/PolyMC.AppImage"

    # Run spawn_instance synchronously (it will exit quickly since mocks are fast)
    # Suppress stderr noise, capture the exit code
    set +e
    BWRAP_CMD="$mock_bin/bwrap" \
        MCSS_LAUNCHER_EXEC="$tmpdir/PolyMC.AppImage" \
        PATH="$mock_bin:$PATH" \
        spawn_instance 2 /dev/input/event4 /dev/input/js1 >/dev/null 2>&1
    set -e

    # Check state file for slot 2
    local active event_node js_node bwrap_pid
    active=$(jq -r '.slots["2"].active' "$state_file" 2>/dev/null || echo "null")
    event_node=$(jq -r '.slots["2"].event_node' "$state_file" 2>/dev/null || echo "null")
    js_node=$(jq -r '.slots["2"].js_node' "$state_file" 2>/dev/null || echo "null")
    bwrap_pid=$(jq -r '.slots["2"].bwrap_pid' "$state_file" 2>/dev/null || echo "null")

    if [[ "$active" == "true" && "$event_node" == "/dev/input/event4" && "$js_node" == "/dev/input/js1" && "$bwrap_pid" != "null" ]]; then
        _pass "T4.7 — spawn_instance writes correct state fields"
    else
        _fail "T4.7" "active=$active event_node=$event_node js_node=$js_node bwrap_pid=$bwrap_pid"
    fi
}

# =============================================================================
# Test T4.8 — teardown_all_instances clears all slots
# =============================================================================
test_t4_8() {
    local tmpdir
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' RETURN

    local state_file="$tmpdir/splitscreen_state.json"
    SPLITSCREEN_STATE="$state_file"
    MCSS_LAUNCHER_ROOT="$tmpdir"
    MCSS_GEOM_DIR="$tmpdir/geom"   # never the production /tmp/mcss-geom cache

    # All 4 slots active with unreachable (> pid_max) PIDs
    cat > "$state_file" <<JSON
{"mode":"docked","slots":{"1":{"active":true,"pid":${FIXTURE_JAVA_PID_1},"event_node":"/dev/input/event3","js_node":"/dev/input/js0","bwrap_pid":${FIXTURE_BWRAP_PID_1}},"2":{"active":true,"pid":${FIXTURE_JAVA_PID_2},"event_node":"/dev/input/event4","js_node":"/dev/input/js1","bwrap_pid":${FIXTURE_BWRAP_PID_2}},"3":{"active":true,"pid":${FIXTURE_JAVA_PID_3},"event_node":"/dev/input/event5","js_node":"/dev/input/js2","bwrap_pid":${FIXTURE_BWRAP_PID_3}},"4":{"active":true,"pid":${FIXTURE_JAVA_PID_4},"event_node":"/dev/input/event6","js_node":"/dev/input/js3","bwrap_pid":${FIXTURE_BWRAP_PID_4}}}}
JSON

    # Tear down all
    teardown_all_instances 2>/dev/null || true

    # Verify all 4 slots are inactive
    local test_failed=0
    local slot
    for slot in 1 2 3 4; do
        local active
        active=$(jq -r ".slots[\"$slot\"].active" "$state_file")
        if [[ "$active" != "false" ]]; then
            _fail "T4.8.$slot" "slot $slot still active"
            test_failed=1
        fi
    done

    if (( test_failed == 0 )); then
        _pass "T4.8 — teardown_all_instances clears all 4 slots"
    fi
}

# =============================================================================
# Test T4.9 — _ensure_state_file resets pre-existing corrupted state
# =============================================================================
test_t4_9() {
    local tmpdir
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' RETURN

    local state_file="$tmpdir/splitscreen_state.json"
    SPLITSCREEN_STATE="$state_file"

    # Pre-create a corrupted state file (zombie PIDs, wrong active flags)
    jq -n '{
        mode: "docked",
        slots: {
            "1": {active: true, pid: 99999, event_node: "/dev/input/event99", js_node: "/dev/input/js99", bwrap_pid: 88888},
            "2": {active: false, pid: 77777, event_node: null, js_node: null, bwrap_pid: null},
            "3": {active: true, pid: 66666, event_node: "/dev/input/event66", js_node: "/dev/input/js66", bwrap_pid: 55555},
            "4": {active: false, pid: null, event_node: null, js_node: null, bwrap_pid: null}
        }
    }' > "$state_file"

    # Call _ensure_state_file — should wipe and reset
    _ensure_state_file

    # Verify all slots are inactive with null PIDs
    local active_count
    active_count=$(jq '[.slots[] | select(.active == true)] | length' "$state_file")
    if (( active_count != 0 )); then
        _fail "T4.9" "expected 0 active slots, got $active_count (stale state not reset)"
        return
    fi

    # Verify all PIDs are null
    local stale_pids
    stale_pids=$(jq '[.slots[] | select(.pid != null)] | length' "$state_file")
    if (( stale_pids != 0 )); then
        _fail "T4.9" "expected 0 non-null PIDs, got $stale_pids (stale PIDs not cleared)"
        return
    fi

    # Verify mode reset to handheld
    local mode
    mode=$(jq -r '.mode' "$state_file")
    if [[ "$mode" != "handheld" ]]; then
        _fail "T4.9" "expected mode=handheld, got $mode"
        return
    fi

    _pass "T4.9 — _ensure_state_file resets pre-existing corrupted state"
}

# =============================================================================
# T4.10 — N5(a): a slot's OWN node is never masked, even if another slot claims it
# =============================================================================
test_t4_10() {
    local tmpdir; tmpdir=$(mktemp -d); trap 'rm -rf "$tmpdir"' RETURN
    local own_e="$tmpdir/event22" own_j="$tmpdir/js2"; touch "$own_e" "$own_j"
    # Disconnect→reconnect→same-node: an orphaned slot still claims our reused node,
    # so the mask pair equals our OWN node. Masking it would /dev/null our controller.
    local out
    out=$(MCSS_LAUNCHER_EXEC=/fake/PolyMC.AppImage BWRAP_CMD=bwrap \
        _build_bwrap_command 2 "$own_e" "$own_j" "$own_e" "$own_j" 2>/dev/null)
    if grep -q -- "--dev-bind $own_j $own_j" <<<"$out" && ! grep -q -- "--bind /dev/null $own_j" <<<"$out"; then
        _pass "T4.10 — own node NOT masked when another slot claims the same node (N5a)"
    else
        _fail "T4.10" "own js masked or unbound: $(grep -oE -- "--bind /dev/null $own_j|--dev-bind $own_j $own_j" <<<"$out" | tr '\n' ';')"
    fi
}

# =============================================================================
# T4.11 — a genuinely-other slot's node IS masked; own node stays intact
# =============================================================================
test_t4_11() {
    local tmpdir; tmpdir=$(mktemp -d); trap 'rm -rf "$tmpdir"' RETURN
    local own_e="$tmpdir/event22" own_j="$tmpdir/js2"; touch "$own_e" "$own_j"
    local oth_e="$tmpdir/event30" oth_j="$tmpdir/js4"; touch "$oth_e" "$oth_j"
    local out
    out=$(MCSS_LAUNCHER_EXEC=/fake/PolyMC.AppImage BWRAP_CMD=bwrap \
        _build_bwrap_command 2 "$own_e" "$own_j" "$oth_e" "$oth_j" 2>/dev/null)
    if grep -q -- "--bind /dev/null $oth_j" <<<"$out" && ! grep -q -- "--bind /dev/null $own_j" <<<"$out"; then
        _pass "T4.11 — other slot's node masked, own node left intact"
    else
        _fail "T4.11" "expected other masked + own intact"
    fi
}

# =============================================================================
# T4.12 — N5(b): a trailing UNPAIRED mask arg is masked (not silently dropped) + warns
# =============================================================================
test_t4_12() {
    local tmpdir; tmpdir=$(mktemp -d); trap 'rm -rf "$tmpdir"' RETURN
    local own_e="$tmpdir/event22" own_j="$tmpdir/js2"; touch "$own_e" "$own_j"
    local oth_e="$tmpdir/event30"; touch "$oth_e"
    local out
    out=$(MCSS_LAUNCHER_EXEC=/fake/PolyMC.AppImage BWRAP_CMD=bwrap \
        _build_bwrap_command 2 "$own_e" "$own_j" "$oth_e" 2>"$tmpdir/err")
    local err; err=$(cat "$tmpdir/err")
    if grep -q -- "--bind /dev/null $oth_e" <<<"$out" && grep -qi 'odd controller-mask' <<<"$err"; then
        _pass "T4.12 — trailing unpaired mask arg masked (not dropped) + warns (N5b)"
    else
        _fail "T4.12" "trailing arg dropped or no warning (masked=$(grep -qc -- "--bind /dev/null $oth_e" <<<"$out"), err='$err')"
    fi
}

# =============================================================================
# T4.13 — setInstanceCfgValue exists (was lost in modularization → exit 127 on
# Deck) and _set_jvm_window_title merges the title into existing JvmArgs
# instead of clobbering the installer's GC flags
# =============================================================================
test_t4_13() {
    local tmpdir; tmpdir=$(mktemp -d); trap 'rm -rf "$tmpdir"' RETURN
    local cfg="$tmpdir/instance.cfg"
    local gc_flags="-XX:+UseG1GC -XX:MaxGCPauseMillis=200 -XX:+PerfDisableSharedMem"
    printf 'OverrideJavaArgs=true\nJvmArgs=%s\nMaxMemAlloc=3072\n' "$gc_flags" > "$cfg"

    if ! type setInstanceCfgValue >/dev/null 2>&1; then
        _fail "T4.13" "setInstanceCfgValue is not defined"
        return
    fi

    # First spawn as slot 2, then re-spawn as slot 3: flags must survive both,
    # the old title must be replaced (not accumulated), one JvmArgs line total.
    _set_jvm_window_title "$cfg" 2
    _set_jvm_window_title "$cfg" 3
    local args line_count
    args=$(grep '^JvmArgs=' "$cfg" | cut -d= -f2-)
    line_count=$(grep -c '^JvmArgs=' "$cfg")
    local want="$gc_flags -Dorg.lwjgl.opengl.Window.title=${MCSS_WINDOW_TITLE_PREFIX}3"
    if [[ "$args" == "$want" && "$line_count" -eq 1 ]]; then
        _pass "T4.13 — _set_jvm_window_title keeps GC flags, replaces stale title"
    else
        _fail "T4.13" "expected '$want' (1 line), got '$args' ($line_count line(s))"
    fi
}

# =============================================================================
# Run all tests
# =============================================================================
echo "=== instance_lifecycle test suite ==="
echo ""

test_t4_2
test_t4_3
test_t4_4
test_t4_5
test_t4_6
test_t4_7
test_t4_8
test_t4_9
test_t4_10
test_t4_11
test_t4_12

# =============================================================================
# T4.14/T4.15 — Fix #174: teardown_instance stops the slot's controller proxy.
#
# The bug these guard: proxy_stop_slot was reachable ONLY from the orchestrator's
# SLOT_DIED handler, so an unexpected slot death cleaned up but a NORMAL quit
# left one evsieve per slot running. Orphaned, it reparents to Steam's `reaper`,
# which blocks in do_wait until its children exit — wedging the session on the
# Abort Game black screen (confirmed on-Deck 2026-07-31).
#
# Note what the old suites asserted: the SLOT_DIED path — the one path that
# ALREADY stopped the proxy. Testing only the working path is why this shipped.
# =============================================================================
test_t4_14() {
    local tmpdir; tmpdir=$(mktemp -d); trap 'rm -rf "$tmpdir"' RETURN
    local record="$tmpdir/proxy_stop.calls"
    : > "$record"
    (
        proxy_stop_slot() { echo "$1" >> "$record"; }
        slot_is_active()  { return 0; }
        _get_slot_field() { echo ""; }
        update_slot_state() { :; }
        MCSS_GEOM_DIR="$tmpdir/geom"
        teardown_instance 2 >/dev/null 2>&1
    )
    local got; got="$(cat "$record" 2>/dev/null)"
    if [[ "$got" == "2" ]]; then
        _pass "T4.14 — teardown_instance stops the slot's proxy (#174)"
    else
        _fail "T4.14" "expected proxy_stop_slot called with slot 2, got '$got'"
    fi
}

test_t4_15() {
    local tmpdir; tmpdir=$(mktemp -d); trap 'rm -rf "$tmpdir"' RETURN
    local marker="$tmpdir/reached_state_update"
    local err="$tmpdir/stderr"
    (
        unset -f proxy_stop_slot 2>/dev/null || true
        slot_is_active()  { return 0; }
        _get_slot_field() { echo ""; }
        update_slot_state() { echo ok > "$marker"; }
        MCSS_GEOM_DIR="$tmpdir/geom"
        teardown_instance 3 >/dev/null
    ) 2>"$err" || true

    # Two assertions, because the marker alone is not discriminating: assert the
    # state update was REACHED *and* that nothing tried to call a function that
    # does not exist. An unguarded proxy_stop_slot shows up as "command not
    # found" and, under the production -e, aborts teardown before the state
    # update — the exact regression this guards.
    local reached=0 clean=0
    [[ -f "$marker" ]] && reached=1
    grep -q "command not found" "$err" || clean=1
    if (( reached == 1 && clean == 1 )); then
        _pass "T4.15 — teardown completes cleanly when proxy_stop_slot is absent"
    else
        _fail "T4.15" "reached_state_update=$reached no_missing_cmd=$clean; stderr: $(head -2 "$err" | tr '\n' ' ')"
    fi
}


test_t4_13
test_t4_14

# =============================================================================
# T4.16/T4.17 — Fix #172: the idempotent cleanups must run even when the slot
# is ALREADY INACTIVE, which is the normal case at session end (SLOT_DIED marks
# it inactive before cleanup() calls teardown). Measured on-Deck 2026-07-31: a
# normal quit logged only "Slot 1 is not active, nothing to tear down" and left
# a stale geom cache entry behind, which mispositioned the NEXT session.
# =============================================================================
test_t4_16() {
    local tmpdir; tmpdir=$(mktemp -d); trap 'rm -rf "$tmpdir"' RETURN
    mkdir -p "$tmpdir/geom"
    echo "20971527 0 0 1280 720 full" > "$tmpdir/geom/slot1"
    (
        slot_is_active() { return 1; }        # INACTIVE — the normal end-of-session state
        _get_slot_field() { echo ""; }
        update_slot_state() { :; }
        MCSS_GEOM_DIR="$tmpdir/geom"
        teardown_instance 1 >/dev/null 2>&1
    ) || true
    if [[ ! -f "$tmpdir/geom/slot1" ]]; then
        _pass "T4.16 — geom cache cleared even when the slot is already inactive (#172)"
    else
        _fail "T4.16" "stale entry survived: $(cat "$tmpdir/geom/slot1")"
    fi
}

test_t4_17() {
    local tmpdir; tmpdir=$(mktemp -d); trap 'rm -rf "$tmpdir"' RETURN
    local record="$tmpdir/stop.calls"; : > "$record"
    (
        proxy_stop_slot() { echo "$1" >> "$record"; }
        slot_is_active() { return 1; }        # INACTIVE
        _get_slot_field() { echo ""; }
        update_slot_state() { :; }
        MCSS_GEOM_DIR="$tmpdir/geom"
        teardown_instance 2 >/dev/null 2>&1
    ) || true
    if [[ "$(cat "$record" 2>/dev/null)" == "2" ]]; then
        _pass "T4.17 — proxy stopped even when the slot is already inactive (#174 gap)"
    else
        _fail "T4.17" "proxy_stop_slot not called for an inactive slot"
    fi
}


# =============================================================================
# T4.18-T4.21 — _poll_for_window detects the game's windowing scheme per slot:
# an X11 window is found by dex; a NATIVE Wayland window (GLFW 3.4 / LWJGL
# 3.4.x), which dex/X11 can never see, is found by asking KWin. Seen on a
# Steam Machine 2026-12-16: the poll ran its full 120 s, so the game window sat
# at its default size for two minutes before the KWin-by-PID placement ran.
# #277: no flag any more — detection is always on (T4.22 pins that).
# Mutation checks: drop the strategy-3 block → T4.18/T4.20 fail; ask KWin
# before trying dex → T4.19 fails; treat an unknown KWin answer as a match →
# T4.21 fails; gate strategy 3 on a flag again → T4.22 fails.
# sleep is stubbed so the full-timeout cases run instantly.
# =============================================================================
_t4_kwin_poll() {   # $1 tmpdir, $2 value for the retired MCSS_KWIN_WINDOW_DETECT
                    # (must be ignored), $3 kwin answer (pid|none|unknown),
                    # $4 dex wid, $5 "x11" = dex finds it from the start (an X11
                    # window), else only after KWin was asked (the race re-check)
    local tmpdir="$1" flag="$2" kwin_answer="$3" dex_wid="$4" dex_when="${5:-}"
    (
        sleep() { :; }
        dex_set_name() { :; }
        _collect_slot_pids() { echo "$FIXTURE_JAVA_PID_1"; }
        kwin_positioner_available() { return 0; }
        update_slot_state() { echo "$1 $2" >> "$tmpdir/state.writes"; }
        dex_search() {
            echo x >> "$tmpdir/dex.calls"
            [[ ( -f "$tmpdir/kwin.calls" || "$dex_when" == "x11" ) && -n "$dex_wid" && "$1" == "--pid" ]] && echo "$dex_wid"
            return 0
        }
        kwin_window_owner_pids() {
            echo x >> "$tmpdir/kwin.calls"
            case "$kwin_answer" in
                none|unknown) return 1 ;;
                *)            echo "$kwin_answer"; return 0 ;;
            esac
        }
        MCSS_KWIN_WINDOW_DETECT="$flag"
        _poll_for_window 1 2>/dev/null
    )
}

test_t4_18() {
    local tmpdir; tmpdir=$(mktemp -d); trap 'rm -rf "$tmpdir"' RETURN
    local out rc=0
    out=$(_t4_kwin_poll "$tmpdir" 1 "$FIXTURE_JAVA_PID_1" "") || rc=$?
    local dex_calls; dex_calls=$(wc -l < "$tmpdir/dex.calls")
    if (( rc == 0 )) && [[ -z "$out" ]] && [[ -s "$tmpdir/kwin.calls" ]] \
            && (( dex_calls < INSTANCE_LIFECYCLE_WINDOW_POLL_ITERS )); then
        _pass "T4.18 — Wayland window found via KWin: success, no wid, well before the timeout"
    else
        _fail "T4.18" "rc=$rc out='$out' kwin_calls=$(wc -l < "$tmpdir/kwin.calls" 2>/dev/null || echo 0) dex_calls=$dex_calls"
    fi
}

test_t4_19() {
    local tmpdir; tmpdir=$(mktemp -d); trap 'rm -rf "$tmpdir"' RETURN
    local out rc=0
    out=$(_t4_kwin_poll "$tmpdir" "" "$FIXTURE_JAVA_PID_1" "4242" x11) || rc=$?
    if (( rc == 0 )) && [[ "$out" == "4242" ]] && [[ ! -e "$tmpdir/kwin.calls" ]]; then
        _pass "T4.19 — X11 window: found by dex, KWin never asked (override_redirect path kept)"
    else
        _fail "T4.19" "rc=$rc out='$out' kwin_called=$([[ -e "$tmpdir/kwin.calls" ]] && echo yes || echo no)"
    fi
}

test_t4_20() {
    local tmpdir; tmpdir=$(mktemp -d); trap 'rm -rf "$tmpdir"' RETURN
    local out rc=0
    out=$(_t4_kwin_poll "$tmpdir" 1 "$FIXTURE_JAVA_PID_1" "4242") || rc=$?
    if (( rc == 0 )) && [[ "$out" == "4242" ]]; then
        _pass "T4.20 — KWin match re-checks dex: an X11 window keeps its wid (override_redirect path)"
    else
        _fail "T4.20" "rc=$rc out='$out' (want the dex wid 4242)"
    fi
}

test_t4_21() {
    local tmpdir; tmpdir=$(mktemp -d); trap 'rm -rf "$tmpdir"' RETURN
    local out rc=0
    out=$(_t4_kwin_poll "$tmpdir" 1 unknown "") || rc=$?
    if (( rc == 1 )) && [[ -z "$out" ]] && [[ -s "$tmpdir/kwin.calls" ]]; then
        _pass "T4.21 — unknown KWin answer fails open: keeps polling to the timeout (PRINCIPLES #5)"
    else
        _fail "T4.21" "rc=$rc out='$out'"
    fi
}


# =============================================================================
# T4.22-T4.26 — #277: Wayland windows handled without a setting.
# Mutation checks (each turns a case red):
#   - _poll_for_window does not record window_pid on a KWin-only match    → T4.23
#   - window_pid recorded on the X11 (dex) branch too                     → T4.23
#   - _get_pid_from_state ignores window_pid / drops the java fallback    → T4.24
#   - _strip_wayland_decorations runs for an X11 window or with no pid    → T4.25
#   - a noborder failure returned as a spawn failure                      → T4.25
#   - window_pid missing from the state schema                            → T4.26
# =============================================================================
# T4.22 — no flag: a leftover MCSS_KWIN_WINDOW_DETECT=0 in the environment
# (from old launch options) does NOT turn detection off.
test_t4_22() {
    local tmpdir; tmpdir=$(mktemp -d)
    local out rc=0
    out=$(_t4_kwin_poll "$tmpdir" 0 "$FIXTURE_JAVA_PID_1" "") || rc=$?
    if (( rc == 0 )) && [[ -z "$out" ]] && [[ -s "$tmpdir/kwin.calls" ]]; then
        _pass "T4.22 — detection always on: MCSS_KWIN_WINDOW_DETECT=0 is ignored"
    else
        _fail "T4.22" "rc=$rc out='$out' kwin_called=$([[ -e "$tmpdir/kwin.calls" ]] && echo yes || echo no)"
    fi
    rm -rf "$tmpdir"
}

# T4.23 — a KWin-only (Wayland) match records the matched pid as window_pid; an
# X11 match does not.
test_t4_23() {
    local t1 t2 out1 out2
    t1=$(mktemp -d); t2=$(mktemp -d)
    out1=$(_t4_kwin_poll "$t1" 1 "$FIXTURE_JAVA_PID_2" "") || true
    out2=$(_t4_kwin_poll "$t2" 1 "$FIXTURE_JAVA_PID_2" "4242") || true
    local w1 w2
    w1=$(cat "$t1/state.writes" 2>/dev/null || true); w2=$(cat "$t2/state.writes" 2>/dev/null || true)
    if [[ -z "$out1" && "$w1" == "1 {\"window_pid\": ${FIXTURE_JAVA_PID_2}}" ]] \
            && [[ "$out2" == "4242" && -z "$w2" ]]; then
        _pass "T4.23 — Wayland match stores window_pid; X11 match stores none"
    else
        _fail "T4.23" "wayland writes='$w1' x11 out='$out2' x11 writes='$w2'"
    fi
    rm -rf "$t1" "$t2"
}

# T4.24 — placement PID: window_pid wins, the java pid is the fallback.
test_t4_24() {
    local a b
    a=$( get_window_pid() { echo "$FIXTURE_JAVA_PID_2"; }; get_java_pid() { echo "$FIXTURE_JAVA_PID_1"; }; _get_pid_from_state 1 )
    b=$( get_window_pid() { echo ""; }; get_java_pid() { echo "$FIXTURE_JAVA_PID_1"; }; _get_pid_from_state 1 )
    if [[ "$a" == "$FIXTURE_JAVA_PID_2" && "$b" == "$FIXTURE_JAVA_PID_1" ]]; then
        _pass "T4.24 — _get_pid_from_state prefers window_pid, falls back to the java pid"
    else
        _fail "T4.24" "with window_pid='$a' without='$b'"
    fi
}

# T4.25 — decorations are stripped via KWin only for a Wayland window with a
# known window_pid, and a failure never fails the spawn.
test_t4_25() {
    local tmpdir; tmpdir=$(mktemp -d)
    _t4_strip() {   # $1 wid, $2 window_pid, $3 noborder rc
        (
            WP="$2"; NB_RC="$3"
            get_window_pid() { echo "$WP"; }
            kwin_set_noborder() { echo "$1" >> "$tmpdir/noborder.calls"; return "$NB_RC"; }
            _strip_wayland_decorations 3 "$1" 2>/dev/null
        )
    }
    local rc_x11=0 rc_nopid=0 rc_wl=0 rc_fail=0
    _t4_strip "4242" "$FIXTURE_JAVA_PID_3" 0 || rc_x11=$?
    _t4_strip "" "" 0 || rc_nopid=$?
    local before; before=$(cat "$tmpdir/noborder.calls" 2>/dev/null || true)
    _t4_strip "" "$FIXTURE_JAVA_PID_3" 0 || rc_wl=$?
    _t4_strip "" "$FIXTURE_JAVA_PID_3" 1 || rc_fail=$?
    local calls; calls=$(cat "$tmpdir/noborder.calls" 2>/dev/null || true)
    if [[ -z "$before" ]] && [[ "$calls" == "$FIXTURE_JAVA_PID_3"$'\n'"$FIXTURE_JAVA_PID_3" ]] \
            && (( rc_x11 == 0 && rc_nopid == 0 && rc_wl == 0 && rc_fail == 0 )); then
        _pass "T4.25 — KWin noBorder only for Wayland windows with a window_pid; failure is non-fatal"
    else
        _fail "T4.25" "before='$before' calls='$(tr '\n' ' ' <<< "$calls")' rc=$rc_x11/$rc_nopid/$rc_wl/$rc_fail"
    fi
    rm -rf "$tmpdir"
}

# T4.26 — a fresh state file has window_pid:null on every slot.
test_t4_26() {
    local tmpdir; tmpdir=$(mktemp -d)
    local n
    n=$( SPLITSCREEN_STATE="$tmpdir/s.json"; _ensure_state_file >/dev/null 2>&1
         jq '[.slots[] | has("window_pid") and .window_pid == null] | map(select(.)) | length' "$tmpdir/s.json" 2>/dev/null )
    if [[ "$n" == "4" ]]; then
        _pass "T4.26 — state schema carries window_pid (null) for all four slots"
    else
        _fail "T4.26" "slots with window_pid:null = '$n'"
    fi
    rm -rf "$tmpdir"
}

# =============================================================================
# T4.27 — #219: spawn_instance's reserve write nulls wid/window_pid, so a
# previous occupant's window is never evaluated against the new incarnation.
# =============================================================================
test_t4_27() {
    local tmpdir; tmpdir=$(mktemp -d)
    local state_file="$tmpdir/splitscreen_state.json"
    SPLITSCREEN_STATE="$state_file"
    MCSS_LAUNCHER_ROOT="$tmpdir"
    jq -n '{mode:"docked", slots:{"2":{active:false, pid:null, bwrap_pid:null,
           event_node:null, js_node:null, wid:77777, window_pid:88888}}}' > "$state_file"
    local seen="$tmpdir/seen"
    (
        # The account check is the first call after the reserve write: record
        # what the write left in state, then end this subshell (nothing launches).
        _build_bwrap_command() { echo true; }
        _build_direct_command() { echo true; }
        _polymc_account_present() { jq -c '.slots["2"] | {wid, window_pid, active}' "$state_file" > "$seen"; exit 0; }
        BWRAP_CMD="$(command -v true)" spawn_instance 2 /dev/input/event4 /dev/input/js1 >/dev/null 2>&1
    ) || true
    local got; got=$(cat "$seen" 2>/dev/null || echo "<reserve write not reached>")
    if [[ "$got" == '{"wid":null,"window_pid":null,"active":true}' ]]; then
        _pass "T4.27 — spawn_instance reserve write nulls a previous occupant's wid/window_pid (#219)"
    else
        _fail "T4.27" "slot 2 after reserve: $got"
    fi
    rm -rf "$tmpdir"
}

# =============================================================================
# T4.28 — #219: an INACTIVE slot that still tracks a live process group (what
# slot_free leaves behind) is torn down: the group is killed and the slot reset.
# The victim is a setsid'd sleep this test starts (its own process group).
# =============================================================================
_t428_alive() {   # alive and not a zombie
    local st
    st=$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null) || return 1
    [[ -n "$st" && "$st" != "Z" ]]
}
test_t4_28() {
    local tmpdir; tmpdir=$(mktemp -d)
    local state_file="$tmpdir/splitscreen_state.json"
    local victim
    victim=$( (setsid sleep 300 >/dev/null 2>&1 & echo $!) )
    jq -n --argjson p "$victim" '{mode:"docked", slots:{"2":{active:false, pid:null,
           bwrap_pid:$p, event_node:null, js_node:null, wid:12345, window_pid:null}}}' > "$state_file"
    (
        SPLITSCREEN_STATE="$state_file"
        MCSS_GEOM_DIR="$tmpdir/geom"
        proxy_stop_slot() { :; }
        player_notice_close() { :; }
        teardown_instance 2 >/dev/null 2>&1
    ) || true
    local _i alive=dead
    for _i in 1 2 3 4 5 6 7 8 9 10; do _t428_alive "$victim" || break; sleep 0.2; done
    _t428_alive "$victim" && alive=alive
    local rec; rec=$(jq -c '.slots["2"] | {bwrap_pid, wid}' "$state_file")
    kill -9 "$victim" 2>/dev/null || true
    if [[ "$alive" == dead && "$rec" == '{"bwrap_pid":null,"wid":null}' ]]; then
        _pass "T4.28 — inactive slot still tracking a live group is killed and reset (#219)"
    else
        _fail "T4.28" "victim=$alive state=$rec"
    fi
    rm -rf "$tmpdir"
}

test_t4_15
test_t4_16
test_t4_17
test_t4_18
test_t4_19
test_t4_20
test_t4_21
test_t4_22
test_t4_23
test_t4_24
test_t4_25
test_t4_26
test_t4_27
test_t4_28

echo ""
echo "$TESTS_PASSED/$TEST_TOTAL tests passed."

if (( TESTS_FAILED == 0 && TESTS_PASSED == TEST_TOTAL )); then
    exit 0
else
    exit 1
fi
