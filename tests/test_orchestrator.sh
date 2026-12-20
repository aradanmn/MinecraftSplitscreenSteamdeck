#!/bin/bash
set -euo pipefail

# =============================================================================
# Test Suite: orchestrator (minecraftSplitscreen.sh integration)
# =============================================================================
# Tests sourceability, watchdog integration, SLOT_DIED handling, the
# docked→handheld flow-switch signal, cleanup, and main() guard.
#
# #103: rewritten against the MODULAR layout — the orchestrator's symbols live
# in modules/orchestrator.sh now, not the top-level launcher, so structural
# assertions check the LOADED definitions (declare -f / declare -p) rather than
# grepping a file path that can move again. Behavioral tests target the function
# that OWNS the behavior: SLOT_DIED / DISPLAY_MODE_CHANGE are handled by
# _handle_msg, so they are driven through _handle_msg directly (deterministic,
# no acquisition/loop/timing races); handheld_flow and the full watchdog→FIFO→
# teardown pipeline keep their end-to-end coverage.
#
# Kill-safety (#103): the suite sources the REAL modules, and teardown_instance
# does process-GROUP kills (kill -TERM/-KILL "-<pid>") on whatever PID a state
# file names. Every fixture PID is above kernel.pid_max (guard below) so a group
# kill can never resolve to a live group, AND every test that runs a real flow
# mocks teardown_instance + start_watchdog so no real reap path ever sees suite
# state. Both belts are kept.
#
# Proxy-path kill-safety (#150 flipped MCSS_CONTROLLER_PROXY to 1): _handle_msg
# SLOT_DIED now also runs proxy_stop_slot + slot_free, and the real watchdog
# consults _proxy_tracked_pid. Those resolve $MCSS_HELPER_DIR/proxy-slot<N>.pid
# and the proxy-pads/proxy-virt symlink farms — the PRODUCTION runtime dir
# ($XDG_RUNTIME_DIR/mcss) unless overridden. Overriding only LAUNCHER_DIR /
# SPLITSCREEN_STATE (as this suite did before) let T6.3 kill a live session's
# slot-2 evsieve and rm its symlinks. So: every helper/proxy dir is pointed
# under $_TMPDIR BEFORE sourcing (mcss_resolve_paths honors a pre-set value),
# AND T6.3 stubs proxy_stop_slot/slot_free like test_reconnect_dispatch.sh.
#
# Run: bash tests/test_orchestrator.sh   (safe to run un-namespaced)
# =============================================================================

readonly TEST_TOTAL=12

# Fixture PIDs for the mock state-file JSON below. teardown_instance (in
# modules/instance_lifecycle.sh) sends process-GROUP kills — kill -TERM
# "-${bwrap_pid}", then kill -KILL "-${bwrap_pid}" — to whatever PID a
# state file names, and the real (un-mocked) watchdog can trigger extra
# teardown rounds against these same values. Every one MUST exceed
# kernel.pid_max: the kernel never assigns a real PID/PGID above that
# cap, so these fixtures can never resolve to a live process or group.
readonly FIXTURE_BWRAP_PID_1=4999910
readonly FIXTURE_JAVA_PID_1=4999911
readonly FIXTURE_BWRAP_PID_2=4999920
readonly FIXTURE_JAVA_PID_2=4999922

# Guard: an un-namespaced run with a reachable fixture PID can have its
# group kill land on a REAL process group — this has previously SIGKILLed
# the invoking shell's session. Refuse to run rather than risk it.
_pid_max=$(cat /proc/sys/kernel/pid_max)
for _fixture_pid in "$FIXTURE_BWRAP_PID_1" "$FIXTURE_JAVA_PID_1" \
    "$FIXTURE_BWRAP_PID_2" "$FIXTURE_JAVA_PID_2"; do
    if (( _fixture_pid <= _pid_max )); then
        echo "FATAL: fixture PID $_fixture_pid <= pid_max $_pid_max." >&2
        echo "teardown_instance does process-GROUP kills on the" >&2
        echo "state-file PID; a reachable fixture PID risks hitting a" >&2
        echo "REAL process group in an un-namespaced run (this has" >&2
        echo "SIGKILLed the invoking shell's session before)." >&2
        exit 1
    fi
done

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"

TESTS_PASSED=0
TESTS_FAILED=0

_pass() { echo "[PASS] $1"; TESTS_PASSED=$((TESTS_PASSED + 1)); }
_fail() { echo "[FAIL] $1 — $2"; TESTS_FAILED=$((TESTS_FAILED + 1)); }

# _wait_bounded PID SECS — wait up to SECS for PID to exit, return its exit code.
# On timeout, SIGKILL it and return 124. A test suite must NEVER hang on a
# flow-under-test that fails to exit: this turns "hung forever" into a bounded
# FAIL. Used everywhere the suite waits on a backgrounded real flow.
_wait_bounded() {
    local pid="$1" secs="$2" i=0
    local ticks=$(( secs * 10 ))
    while (( i < ticks )); do
        if ! kill -0 "$pid" 2>/dev/null; then
            wait "$pid" 2>/dev/null; return $?
        fi
        sleep 0.1
        i=$(( i + 1 ))
    done
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    return 124
}

# Pre-define stubs so sourcing the orchestrator doesn't run anything
_TMPDIR=$(mktemp -d)
trap 'rm -rf "$_TMPDIR"' EXIT

export LAUNCHER_DIR="$_TMPDIR"
export LAUNCHER_EXEC="$_TMPDIR/dummy"
export LAUNCHER_NAME="test"
export SPLITSCREEN_FIFO="$_TMPDIR/fifo"
export SPLITSCREEN_STATE="$_TMPDIR/splitscreen_state.json"
# Proxy/helper state lives under the suite tmpdir, never $XDG_RUNTIME_DIR/mcss
# (see "Proxy-path kill-safety" above). Exported before the source below so
# mcss_resolve_paths keeps them.
export MCSS_HELPER_DIR="$_TMPDIR/helper"
export MCSS_PROXY_PADS_DIR="$_TMPDIR/helper/proxy-pads"
export MCSS_PROXY_VIRT_DIR="$_TMPDIR/helper/proxy-virt"
mkdir -p "$MCSS_HELPER_DIR"

detectLauncher() { return 0; }
selfUpdate() { return 0; }
isSteamDeckGameMode() { return 1; }
get_display_mode() { echo "handheld"; }

# Pre-set the GUARDED orchestrator constants BEFORE sourcing (the
# _ORCHESTRATOR_CONSTANTS_LOCKED house pattern makes them overridable this way)
# so the flows use short timeouts. docked_flow's startup acquisition loop always
# burns the FULL acquire timeout with no early break, so the stock 5s would make
# every docked test slow and timing-fragile; 1s keeps them fast and deterministic.
export _ORCHESTRATOR_CONSTANTS_LOCKED=1
export ORCHESTRATOR_SPAWN_DELAY_S=0
export ORCHESTRATOR_FIFO_READ_TIMEOUT_S=1
export ORCHESTRATOR_EMPTY_EXIT_TICKS=2
export ORCHESTRATOR_CONTROLLER_ACQUIRE_TIMEOUT_S=1
export ORCHESTRATOR_UNDOCK_GRACE_S=120
export ORCHESTRATOR_STOP_NOTICE_HOLD_S=0
export ORCHESTRATOR_RELAUNCH_NOTICE_SLOT=2

source "$REPO_ROOT/minecraftSplitscreen.sh"

# Structural guard (same shape as the pid_max guard): after sourcing, every
# proxy/helper path MUST resolve under the suite tmpdir. If a future edit
# drops the exports above, the real proxy_stop_slot in T6.3 would reach
# $XDG_RUNTIME_DIR/mcss and kill a live session's slot-2 evsieve. Refuse.
mcss_resolve_paths
if [[ "$MCSS_HELPER_DIR" != "$_TMPDIR"/* ]]; then
    echo "FATAL: MCSS_HELPER_DIR=$MCSS_HELPER_DIR is not under the suite tmpdir $_TMPDIR" >&2
    echo "The proxy-path kill-safety exports above are missing. Refusing to run." >&2
    exit 1
fi

# Neutralize environment-touching helpers so the flow/handler LOGIC is
# deterministic in CI (no X server, no real devices). These are peripheral to
# every assertion below — the behaviors under test (SLOT_DIED→teardown,
# DISPLAY_MODE_CHANGE→return 1, watchdog→FIFO→teardown) don't depend on them.
_reflow_layout() { return 0; }
_reap_dead_slots() { return 0; }
_check_monitor_heartbeats() { return 0; }
watch_display_mode() { return 0; }
mcss_resolve_screen() { return 0; }
_collect_mask_pairs() { return 0; }
start_controller_monitor() { return 0; }

# =============================================================================
# T6.1 — start_watchdog is defined after sourcing the orchestrator
# =============================================================================
test_t6_1() {
    if declare -f start_watchdog >/dev/null 2>&1; then
        _pass "T6.1 — start_watchdog is defined after sourcing orchestrator"
    else
        _fail "T6.1" "start_watchdog not found"
    fi
}

# =============================================================================
# T6.2 — _WATCHDOG_PID is a defined global after sourcing the orchestrator
# =============================================================================
# #103: was `grep '_WATCHDOG_PID=""' minecraftSplitscreen.sh` — the var moved to
# modules/orchestrator.sh, so grep the launcher always failed. Assert the LOADED
# symbol instead (robust to which module owns it).
test_t6_2() {
    if declare -p _WATCHDOG_PID >/dev/null 2>&1; then
        _pass "T6.2 — _WATCHDOG_PID is defined after sourcing orchestrator"
    else
        _fail "T6.2" "_WATCHDOG_PID not defined after sourcing"
    fi
}

# =============================================================================
# T6.3 — _handle_msg tears down the slot on SLOT_DIED <n>
# =============================================================================
# The SLOT_DIED behavior is OWNED by _handle_msg (modules/orchestrator.sh), so
# drive it directly — no docked_flow acquisition/loop/timing to race.
test_t6_3() {
    local tmpdir
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' RETURN

    local state_file="$tmpdir/state.json"
    cat > "$state_file" <<JSON
{"mode":"docked","slots":{"1":{"active":true,"pid":${FIXTURE_JAVA_PID_1},"event_node":"/dev/input/event3","js_node":"/dev/input/js0","bwrap_pid":${FIXTURE_BWRAP_PID_1}},"2":{"active":true,"pid":${FIXTURE_JAVA_PID_2},"event_node":"/dev/input/event4","js_node":"/dev/input/js1","bwrap_pid":${FIXTURE_BWRAP_PID_2}},"3":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null},"4":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null}}}
JSON

    local sentinel="$tmpdir/teardown_slot2"
    (
        export SPLITSCREEN_STATE="$state_file"
        teardown_instance() { [[ "$1" == "2" ]] && touch "$sentinel"; return 0; }
        # Flag-on branch of SLOT_DIED: never the real proxy stop / identity
        # free here — under test is "SLOT_DIED → teardown_instance", nothing
        # else (the proxy path has its own suite, test_controller_proxy.sh).
        proxy_stop_slot() { return 0; }
        slot_free() { return 0; }
        _handle_msg "SLOT_DIED 2"
    ) >/dev/null 2>&1 &
    _wait_bounded "$!" 8 >/dev/null 2>&1 || true

    if [[ -f "$sentinel" ]]; then
        _pass "T6.3 — _handle_msg SLOT_DIED 2 tears down slot 2"
    else
        _fail "T6.3" "teardown_instance was not called for slot 2 on SLOT_DIED 2"
    fi
}

# =============================================================================
# T6.4 — handheld_flow exits cleanly when SLOT_DIED 1 is written to FIFO
# =============================================================================
test_t6_4() {
    local tmpdir
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' RETURN

    local fifo="$tmpdir/fifo"
    mkfifo "$fifo"
    exec 9<>"$fifo"

    local state_file="$tmpdir/splitscreen_state.json"

    cat > "$state_file" <<'JSON'
{"mode":"handheld","slots":{"1":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null},"2":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null},"3":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null},"4":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null}}}
JSON

    (
        export SPLITSCREEN_FIFO="$fifo"
        export SPLITSCREEN_STATE="$state_file"
        list_eligible_controllers() { echo "/dev/input/event3 /dev/input/js0 28de 11ff"; }
        spawn_instance() {
            # jp/bp: FIXTURE_JAVA_PID_1/FIXTURE_BWRAP_PID_1 (never a live PID).
            jq --arg slot "$1" \
                --argjson jp "$FIXTURE_JAVA_PID_1" \
                --argjson bp "$FIXTURE_BWRAP_PID_1" \
                '.slots[$slot] = {active: true, pid: $jp,
                    event_node: "/dev/input/event3",
                    js_node: "/dev/input/js0", bwrap_pid: $bp}' \
                "$state_file" > "${state_file}.tmp" &&
                mv "${state_file}.tmp" "$state_file"
            return 0
        }
        # Kill-scoping (#103): mock teardown so no real process-GROUP kill runs;
        # the mock also marks the slot inactive so handheld_flow's loop exits.
        # start_watchdog is mocked so no real watchdog reaps against fixtures.
        teardown_instance() {
            jq ".slots[\"$1\"] = {active:false,pid:null,event_node:null,js_node:null,bwrap_pid:null}" \
                "$state_file" > "${state_file}.tmp" && mv "${state_file}.tmp" "$state_file"
            return 0
        }
        start_watchdog() { return 0; }
        teardown_all_instances() { return 0; }
        restorePanels() { return 0; }
        docked_flow() { return 0; }
        handheld_flow
    ) >/dev/null 2>&1 &
    local hf_pid=$!

    sleep 0.3
    echo "SLOT_DIED 1" >> "$fifo"

    local exit_code
    set +e
    _wait_bounded "$hf_pid" 8   # bounded: a stuck flow FAILS, never hangs the suite
    exit_code=$?
    set -e

    exec 9>&- || true
    rm -f "$fifo"

    if (( exit_code == 0 )); then
        _pass "T6.4 — handheld_flow exits cleanly on SLOT_DIED 1"
    else
        _fail "T6.4" "expected exit 0, got $exit_code"
    fi
}

# =============================================================================
# T6.5 — #229: losing the external display never tears down on the message
# =============================================================================
# Was: _handle_msg DISPLAY_MODE_CHANGE handheld tore down every non-P1 slot at
# once and returned 1. On 2026-12-19 a TV signal drop and a ~45 s dock
# disconnect each closed players that way. Now, in docked_flow the message only
# starts a grace (ORCHESTRATOR_UNDOCK_GRACE_S); in handheld_flow it is a no-op
# (it used to `break` the loop and end the session — the original #229).
# Each case runs in a bounded subshell with teardown_instance, layout and the
# screen probe mocked; the sentinel file records any teardown.
_t65_state() {
    cat > "$1" <<JSON
{"mode":"docked","slots":{"1":{"active":true,"pid":${FIXTURE_JAVA_PID_1},"event_node":"/dev/input/event3","js_node":"/dev/input/js0","bwrap_pid":${FIXTURE_BWRAP_PID_1}},"2":{"active":true,"pid":${FIXTURE_JAVA_PID_2},"event_node":"/dev/input/event4","js_node":"/dev/input/js1","bwrap_pid":${FIXTURE_BWRAP_PID_2}},"3":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null},"4":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null}}}
JSON
}
# _t65_run <tmpdir> <script>: run <script> with the mocks; prints its stdout.
_t65_run() {
    local tmpdir="$1" script="$2"
    _t65_state "$tmpdir/state.json"
    (
        export SPLITSCREEN_STATE="$tmpdir/state.json"
        teardown_instance() { echo "$1" >> "$tmpdir/torn"; return 0; }
        get_active_slots() { echo "1 2"; }
        slot_is_active() { [[ "$1" == "1" ]]; }
        _reflow_layout() { :; }
        mcss_resolve_screen() { :; }
        eval "$script"
    ) 2>"$tmpdir/err" > "$tmpdir/out" &
    _wait_bounded "$!" 8 || true
    cat "$tmpdir/out"
}

test_t6_5() {
    local tmpdir out
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' RETURN

    # a) docked: display lost → rc 0, nothing torn down, grace started
    out=$(_t65_run "$tmpdir" '_ORCH_FLOW=docked; _UNDOCK_PENDING_SINCE=""; _handle_msg "DISPLAY_MODE_CHANGE handheld"; echo "rc=$? pending=${_UNDOCK_PENDING_SINCE:+set}"')
    local a_ok=0; [[ "$out" == "rc=0 pending=set" && ! -f "$tmpdir/torn" ]] && a_ok=1
    rm -f "$tmpdir/torn"

    # b) display back inside the grace → pending cleared, nothing torn down,
    #    and the next tick does nothing
    out=$(_t65_run "$tmpdir" '_ORCH_FLOW=docked; _UNDOCK_PENDING_SINCE=""; _handle_msg "DISPLAY_MODE_CHANGE handheld"; _handle_msg "DISPLAY_MODE_CHANGE docked"; _undock_tick; echo "rc=$? pending=${_UNDOCK_PENDING_SINCE:-none}"')
    local b_ok=0; [[ "$out" == "rc=0 pending=none" && ! -f "$tmpdir/torn" ]] && b_ok=1
    rm -f "$tmpdir/torn"

    # c) tick before the grace runs out → 0, nothing torn down;
    #    tick after it → 1, slot 2 (only) torn down, mode handheld
    out=$(_t65_run "$tmpdir" '_ORCH_FLOW=docked; _UNDOCK_PENDING_SINCE=$(( SECONDS - ORCHESTRATOR_UNDOCK_GRACE_S + 30 )); _undock_tick; echo "early=$?"; _UNDOCK_PENDING_SINCE=$(( SECONDS - ORCHESTRATOR_UNDOCK_GRACE_S )); _undock_tick; echo "late=$? mode=$(jq -r .mode "$SPLITSCREEN_STATE")"')
    local c_ok=0; [[ "$out" == $'early=0\nlate=1 mode=handheld' && "$(cat "$tmpdir/torn" 2>/dev/null)" == "2" ]] && c_ok=1
    rm -f "$tmpdir/torn"

    # d) #229: in handheld_flow the message is a no-op (rc 0, no teardown, no grace)
    out=$(_t65_run "$tmpdir" '_ORCH_FLOW=handheld; _UNDOCK_PENDING_SINCE=""; _handle_msg "DISPLAY_MODE_CHANGE handheld"; echo "rc=$? pending=${_UNDOCK_PENDING_SINCE:-none}"')
    local d_ok=0; [[ "$out" == "rc=0 pending=none" && ! -f "$tmpdir/torn" ]] && d_ok=1

    if (( a_ok && b_ok && c_ok && d_ok )); then
        _pass "T6.5 — display loss: grace instead of teardown; back in time keeps everyone; teardown only after ${ORCHESTRATOR_UNDOCK_GRACE_S}s; no-op in handheld_flow (#229)"
    else
        _fail "T6.5" "a=$a_ok b=$b_ok c=$c_ok d=$d_ok"
    fi
}

# =============================================================================
# T6.6 — cleanup() kills _WATCHDOG_PID
# =============================================================================
# #103: was `awk '/^cleanup\(\)/,/^}/' minecraftSplitscreen.sh` — cleanup() moved
# to modules/orchestrator.sh. Inspect the LOADED function body instead.
test_t6_6() {
    # #290: behaviour, not text — real processes this test starts stand in for
    # the three monitors (one with a child, like the dock monitor's inotifywait).
    local w c d dchild tmpdir ok=1
    tmpdir=$(mktemp -d)
    ( trap '' TERM; exec sleep 300 ) & w=$!   # ignores TERM: proves the KILL pass
    sleep 300 & c=$!
    bash -c 'sleep 300 & echo $! > "$0"; wait' "$tmpdir/child" & d=$!
    local i; for i in 1 2 3 4 5 6 7 8 9 10; do [[ -s "$tmpdir/child" ]] && break; sleep 0.1; done
    dchild=$(cat "$tmpdir/child" 2>/dev/null)
    local vars
    vars=$( _WATCHDOG_PID=$w; _CONTROLLER_MONITOR_PID=$c; _DOCK_MONITOR_PID=$d
            _stop_monitors >/dev/null 2>&1
            echo "${_WATCHDOG_PID}|${_CONTROLLER_MONITOR_PID}|${_DOCK_MONITOR_PID}" )
    sleep 0.3
    local p; for p in $w $c $d $dchild; do kill -0 "$p" 2>/dev/null && { ok=0; kill -KILL "$p" 2>/dev/null; }; done
    rm -rf "$tmpdir"
    if (( ok )) && [[ "$vars" == "||" ]] && declare -f cleanup | grep -q '_stop_monitors'; then
        _pass "T6.6 — _stop_monitors kills all three monitors (+ children) and clears their PIDs; cleanup() uses it"
    else
        _fail "T6.6" "all-dead=$ok vars='$vars'"
    fi
}

# =============================================================================
# T6.11 — #292: a TV in a handheld session keeps one player + shows the panel
# =============================================================================
# Scott's choice (2026-12-19): P1 keeps playing full-screen on the TV, nobody is
# spawned, mode stays handheld (so CONTROLLER_ADD stays ignored), and a strip
# panel says "quit, then press Play again" to add players. Undock closes it.
test_t6_11() {
    local tmpdir out ok=1
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' RETURN
    out=$(_t65_run "$tmpdir" '
        _reflow_layout() { echo reflow >> "'"$tmpdir"'/calls"; }
        player_notice_show() { echo "show $1 $2 $5 $6 $7" >> "'"$tmpdir"'/calls"; printf "%s" "$3" > "'"$tmpdir"'/text"; }
        player_notice_close() { echo "close $1" >> "'"$tmpdir"'/calls"; }
        _launch_slot() { echo spawn >> "'"$tmpdir"'/calls"; }
        slot_claim() { echo spawn >> "'"$tmpdir"'/calls"; echo "SPAWN 2"; }
        MCSS_SCREEN_W=1920; MCSS_SCREEN_H=1080
        _ORCH_FLOW=handheld; _UNDOCK_PENDING_SINCE=""; _set_mode handheld
        _handle_msg "DISPLAY_MODE_CHANGE docked"; echo "rc=$? mode=$MCSS_MODE file=$(jq -r .mode "$SPLITSCREEN_STATE")"
        _handle_msg "CONTROLLER_ADD /dev/input/event90 /dev/input/js90 054c 09cc aa:bb:cc:dd:ee:ff"
        echo "-- undock" >> "'"$tmpdir"'/calls"
        _handle_msg "DISPLAY_MODE_CHANGE handheld"; echo "rc2=$?"')
    [[ "$out" == $'rc=0 mode=handheld file=handheld\nrc2=0' ]] || { ok=0; echo "  out='$out'" >&2; }
    local calls; calls=$(cat "$tmpdir/calls" 2>/dev/null)
    [[ "$calls" == $'reflow\nshow 2 error 864 1920 216\n-- undock\nreflow\nclose 2' ]] \
        || { ok=0; echo "  calls='$calls'" >&2; }
    grep -q "press Play again" "$tmpdir/text" 2>/dev/null || { ok=0; echo "  panel text missing" >&2; }
    [[ ! -f "$tmpdir/torn" ]] || { ok=0; echo "  something was torn down" >&2; }
    if (( ok )); then
        _pass "T6.11 — TV in a handheld session: P1 kept, nobody spawned, relaunch panel shown, closed on undock (#292)"
    else
        _fail "T6.11" "see stderr above"
    fi
}

# =============================================================================
# T6.10 — #290: CONTROLLER_ADD is ignored in handheld mode
# =============================================================================
test_t6_10() {
    local tmpdir out rc=0
    tmpdir=$(mktemp -d)
    out=$( (
        export MCSS_MODE=handheld
        _launch_slot() { touch "$tmpdir/spawned"; }
        slot_claim() { touch "$tmpdir/spawned"; echo "SPAWN 2"; }
        _handle_msg "CONTROLLER_ADD /dev/input/event90 /dev/input/js90 054c 09cc aa:bb:cc:dd:ee:ff"
    ) 2>&1 ) || rc=$?
    if (( rc == 0 )) && [[ ! -e "$tmpdir/spawned" && "$out" == *"Ignoring CONTROLLER_ADD in handheld mode"* ]]; then
        _pass "T6.10 — CONTROLLER_ADD in handheld mode spawns nothing (#290)"
    else
        _fail "T6.10" "rc=$rc spawned=$([[ -e "$tmpdir/spawned" ]] && echo yes || echo no)"
    fi
    rm -rf "$tmpdir"
}

# =============================================================================
# T6.7 — main() is defined and the launcher entry is BASH_SOURCE-guarded
# =============================================================================
# #103: was `grep '^main()' minecraftSplitscreen.sh` — main() moved to
# modules/orchestrator.sh. Assert the LOADED symbol; keep the guard check on the
# launcher (whose own prologue/dispatch is what must stay passive on source).
test_t6_7() {
    local test_failed=0

    if ! declare -f main >/dev/null 2>&1; then
        _fail "T6.7" "main() function not defined after sourcing"
        test_failed=1
    fi

    if ! grep -q 'BASH_SOURCE\[0\]' "$REPO_ROOT/minecraftSplitscreen.sh"; then
        _fail "T6.7" "BASH_SOURCE guard not found in launcher entry script"
        test_failed=1
    fi

    if (( test_failed == 0 )); then
        _pass "T6.7 — main() defined + launcher BASH_SOURCE-guarded"
    fi
}

# =============================================================================
# T6.8 — Integration: watchdog detects dead bwrap, docked_flow tears down slot
# =============================================================================
# This is the full crash recovery pipeline:
#   watchdog polls bwrap PID → bwrap gone → SLOT_DIED written to FIFO →
#   docked_flow reads SLOT_DIED → teardown_instance → state marks slot inactive
# =============================================================================
test_t6_8() {
    local tmpdir
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' RETURN

    local fifo="$tmpdir/fifo"
    mkfifo "$fifo"
    exec 9<>"$fifo"

    local state_file="$tmpdir/state.json"

    # Spawn a short-lived process to get a dead PID
    sleep 0.05 &
    local dead_pid=$!
    wait "$dead_pid" 2>/dev/null || true

    # "pid" (java) is FIXTURE_JAVA_PID_1 (never live); bwrap_pid is a real dead
    # PID from $! so the watchdog's kill -0 finds it gone.
    cat > "$state_file" <<JSON
{"mode":"docked","slots":{"1":{"active":true,"pid":${FIXTURE_JAVA_PID_1},"event_node":"/dev/input/event3","js_node":"/dev/input/js0","bwrap_pid":${dead_pid}},"2":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null},"3":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null},"4":{"active":false,"pid":null,"event_node":null,"js_node":null,"bwrap_pid":null}}}
JSON

    local teardown_sentinel="$tmpdir/teardown_slot1"

    # Run watchdog and docked_flow concurrently, both pointing at the same FIFO.
    # All mocks defined inside each subshell to avoid polluting global scope.
    (
        export SPLITSCREEN_FIFO="$fifo"
        export SPLITSCREEN_STATE="$state_file"
        WATCHDOG_POLL_INTERVAL_S=0.1 start_watchdog
    ) >/dev/null 2>&1 &
    local wd_pid=$!

    (
        export SPLITSCREEN_FIFO="$fifo"
        export SPLITSCREEN_STATE="$state_file"
        # docked_flow's startup acquisition needs ≥1 eligible controller or it
        # exits before the message loop — emit one (5-field docked format).
        list_eligible_controllers() { echo "/dev/input/event9 /dev/input/js9 054c 05c4 uniqT"; }
        spawn_instance() { return 0; }
        teardown_instance() {
            local s="$1"
            if [[ "$s" == "1" ]]; then
                touch "$teardown_sentinel"
                jq '.slots["1"] = {active:false,pid:null,event_node:null,js_node:null,bwrap_pid:null}' \
                    "$state_file" > "${state_file}.tmp" && mv "${state_file}.tmp" "$state_file"
            fi
        }
        teardown_all_instances() { return 0; }
        restorePanels() { return 0; }
        slot_is_active() {
            jq -e ".slots[\"$1\"].active == true" "$state_file" >/dev/null 2>&1
        }
        get_active_slots() {
            jq -r '[.slots | to_entries[] | select(.value.active == true) | .key] | sort | join(" ")' \
                "$state_file" 2>/dev/null || true
        }
        # Mock the watchdog docked_flow starts INTERNALLY: otherwise it spawns a
        # REAL watchdog grandchild that survives when we kill the docked_flow
        # subshell (orphaned, still holding the CI `out=$(bash …)` capture pipe →
        # $(...) hangs forever). The test runs its OWN real watchdog separately
        # (wd_pid) to drive the pipeline.
        start_watchdog() { return 0; }
        _CONTROLLER_MONITOR_PID=""
        docked_flow
    ) >/dev/null 2>&1 &
    local df_pid=$!

    # Give up to 5s for the full pipeline to fire
    local elapsed=0
    while (( elapsed < 50 )); do
        if [[ -f "$teardown_sentinel" ]]; then
            break
        fi
        sleep 0.1
        elapsed=$(( elapsed + 1 ))
    done

    kill "$wd_pid" "$df_pid" 2>/dev/null || true
    _wait_bounded "$wd_pid" 3 >/dev/null 2>&1 || true
    _wait_bounded "$df_pid" 3 >/dev/null 2>&1 || true
    exec 9>&- || true

    if [[ -f "$teardown_sentinel" ]]; then
        _pass "T6.8 — Integration: watchdog→FIFO→docked_flow→teardown pipeline works end-to-end"
    else
        _fail "T6.8" "teardown_instance for slot 1 not called within 5s (watchdog→docked_flow pipeline broken)"
    fi
}

# =============================================================================
# T6.9 — _open_fifo_reader closes the back-to-back FIFO write race (#151-adjacent)
# =============================================================================
test_t6_9() {
    local tmpdir
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' RETURN

    local fifo="$tmpdir/fifo"
    mkfifo "$fifo"
    local result_file="$tmpdir/result"

    (
        export SPLITSCREEN_FIFO="$fifo"
        _open_fifo_reader || { echo "FIFO_OPEN_FAILED" > "$result_file"; exit 1; }

        # #151-adjacent (2026-08-02): two independent short-lived writers, each
        # its own open-write-close — the EXACT shape controller_monitor.sh uses
        # for two back-to-back CONTROLLER_REMOVE messages when 2+ pads drop in
        # the same debounce window. Before _open_fifo_reader existed, the
        # SECOND of two such writes reliably never reached the orchestrator
        # (confirmed live on Deck hardware, 3/3 iterations of the #151
        # reconnect-swap probe) because the reader's fd closed right after
        # consuming the first message, leaving a gap for the second write to
        # race into. With a persistent reader fd held open the whole time,
        # both writers find a reader present and neither write can be lost.
        ( echo "MSG_A" >> "$fifo" ) &
        local w1=$!
        _wait_bounded "$w1" 3 >/dev/null 2>&1 || true
        ( echo "MSG_B" >> "$fifo" ) &
        local w2=$!
        _wait_bounded "$w2" 3 >/dev/null 2>&1 || true

        local got_a got_b
        got_a=$(_read_fifo_msg 2) || got_a="<timeout>"
        got_b=$(_read_fifo_msg 2) || got_b="<timeout>"

        if [[ "$got_a" == "MSG_A" && "$got_b" == "MSG_B" ]]; then
            echo "OK" > "$result_file"
        else
            echo "MISMATCH got_a=$got_a got_b=$got_b" > "$result_file"
        fi
    ) &
    local outer_pid=$!
    _wait_bounded "$outer_pid" 10 >/dev/null 2>&1 || true

    local result
    result=$(cat "$result_file" 2>/dev/null || echo "<no result — test subshell likely hung/killed>")

    if [[ "$result" == "OK" ]]; then
        _pass "T6.9 — _open_fifo_reader closes the back-to-back-write race (#151-adjacent)"
    else
        _fail "T6.9" "expected both back-to-back FIFO writes to arrive in order, got: $result"
    fi
}

# =============================================================================
# T6.12 — #218: the STARTUP GUARD must not SIGKILL the launcher itself
# =============================================================================
# The launcher is deployed INSIDE the launcher root (…/PolyMC/minecraftSplitscreen.sh),
# so a bare `pkill -9 -f "<root basename>"` matched its own cmdline (and Steam's
# reaper) and killed the supervisor mid-reap. This runs launchFromPlasma in a
# child bash whose own cmdline carries the root basename, forces the guard with a
# throwaway process carrying the instance prefix, and checks that the child gets
# past the guard AND that the guard really reaped the leftover.
# Kill-safety: every pattern the guard pkills is unique to this test (PID-suffixed
# root name and instance prefix), and the PID-list sweeps (_mcss_stale_tree_pids,
# _mcss_nested_pids) and systemctl are stubbed, so no real process can be hit.
test_t6_12() {
    local tmpdir name leftover result
    tmpdir=$(mktemp -d)
    name="mcss218root$$"
    mkdir -p "$tmpdir/$name/instances"
    local prefix="mcss218inst$$-"
    # The leftover is a bash loop whose own cmdline carries the prefix. Not a
    # renamed copy of sleep: a multi-call coreutils binary picks its applet
    # from argv[0] and would exit at once, so the guard would never fire.
    bash -c "while :; do sleep 1; done; : ${prefix}1" &
    leftover=$!
    env SPLITSCREEN_DEBUG_LOG="$tmpdir/log" MCSS_LAUNCHER_ROOT="$tmpdir/$name" \
    MCSS_INSTANCE_PREFIX="$prefix" MCSS_GEOM_DIR="$tmpdir/geom" \
    MCSS_AUTOSTART_DIR="$tmpdir/autostart" T612_OUT="$tmpdir/out" \
    T612_LAUNCHER="$REPO_ROOT/minecraftSplitscreen.sh" \
    bash -c '
        source "$T612_LAUNCHER" >/dev/null 2>&1
        mcss_require_gamescope() { return 0; }
        _mcss_stale_tree_pids() { return 0; }
        _mcss_nested_pids() { return 0; }
        systemctl() { return 0; }
        _start_nested_plasma() { _NESTED_SESSION_PID=""; }
        _restore_session_env() { return 0; }
        _supervise_reap_nested_session() { return 0; }
        rc=0; launchFromPlasma || rc=$?
        echo "SURVIVED rc=$rc" > "$T612_OUT"
    ' "$name" >/dev/null 2>&1 &
    _wait_bounded $! 20 >/dev/null 2>&1 || true
    local reaped=no
    kill -0 "$leftover" 2>/dev/null || reaped=yes
    kill -KILL "$leftover" 2>/dev/null || true
    wait "$leftover" 2>/dev/null || true
    result=$(cat "$tmpdir/out" 2>/dev/null || echo "<launcher died in the guard>")
    if [[ "$result" == "SURVIVED rc=0" && "$reaped" == yes ]] \
            && grep -q "STARTUP GUARD: reap done" "$tmpdir/log" 2>/dev/null; then
        _pass "T6.12 — startup guard reaps the leftover without killing the launcher itself (#218)"
    else
        _fail "T6.12" "result='$result' leftover-reaped=$reaped log='$(tr '\n' '|' < "$tmpdir/log" 2>/dev/null)'"
    fi
    rm -rf "$tmpdir"
}

# =============================================================================
# Run all tests
# =============================================================================
echo "=== orchestrator test suite ==="
echo ""
test_t6_1
test_t6_2
test_t6_3
test_t6_4
test_t6_5
test_t6_6
test_t6_7
test_t6_8
test_t6_9
test_t6_10
test_t6_11
test_t6_12
echo ""
echo "$TESTS_PASSED/$TEST_TOTAL tests passed."

if (( TESTS_FAILED == 0 && TESTS_PASSED == TEST_TOTAL )); then
    exit 0
else
    exit 1
fi
