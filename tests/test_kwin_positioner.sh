#!/bin/bash
set -uo pipefail

# =============================================================================
# Test Suite: kwin_window_owner_pids (Wayland window detection) and
#             kwin_set_noborder (#277, Wayland windows; T5.7-T5.9)
# =============================================================================
# GLFW 3.4 (LWJGL 3.4.x, Minecraft 26.x) opens a NATIVE Wayland window when
# WAYLAND_DISPLAY is set. dex/X11 never sees it, so _poll_for_window used to wait
# its full timeout before the KWin-by-PID placement ran. kwin_window_owner_pids
# asks KWin which of the given PIDs own a normal window: it loads a one-shot
# KWin script that print()s the answer, then reads that line back from the
# journal (KWin print() output goes to the kwin_wayland journal identifier).
#
# KWin, qdbus and journalctl are all stubbed: no session, no D-Bus, no processes
# spawned or killed, so this runs anywhere (CI included). Every case runs in its
# own subshell so stubs never leak between cases.
#
# Mutation checks (each turns a case red):
#   - drop the integer filter on the input PIDs     → T5.3
#   - drop the integer filter on the readback PIDs  → T5.4
#   - treat "no readback line" as success           → T5.2
#   - read another query's line (no name in grep)   → T5.5
#   - change the readback retry bound               → T5.2
#   - drop kwin_set_noborder's integer pid check     → T5.7
#   - call qdbus without the time limit             → T5.8
#   - skip the unload / temp-file cleanup on a timed-out load → T5.9
#   - report success when Script.run failed         → T5.8
#
# Run: bash tests/test_kwin_positioner.sh
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$REPO_ROOT/modules/kwin_positioner.sh"

readonly TEST_TOTAL=9
PASSES=0
FAILURES=0
_pass() { echo "[PASS] $1"; PASSES=$((PASSES + 1)); }
_fail() { echo "[FAIL] $1 — $2" >&2; FAILURES=$((FAILURES + 1)); }

# _query: run kwin_window_owner_pids "$@" against a stubbed KWin.
# Env in: Q_TMP (scratch dir), Q_REPLY (the pids= list KWin "prints"; the word
# NONE means KWin prints nothing), Q_OTHER (optional: a line from ANOTHER query
# also present in the journal), Q_LOAD_ID (script id loadScript returns).
# Writes the script name KWin was asked to load to $Q_TMP/name, and counts
# journal reads in $Q_TMP/reads. stdout/rc are the function's.
_query() {
    (
        sleep() { :; }
        mcss_resolve_paths() { :; }
        _kwin_import_session_env() { return 0; }
        MCSS_HELPER_DIR="$Q_TMP"
        kwin_qdbus() {
            if [[ "$3" == "org.kde.kwin.Scripting.loadScript" ]]; then
                echo "$5" > "$Q_TMP/name"
                cp "$4" "$Q_TMP/script.js"
                echo "${Q_LOAD_ID:-7}"
            fi
            return 0
        }
        journalctl() {
            echo x >> "$Q_TMP/reads"
            [[ -n "${Q_OTHER:-}" ]] && echo "$Q_OTHER"
            [[ "$Q_REPLY" == "NONE" ]] && return 0
            echo "[kwin_query] $(cat "$Q_TMP/name") pids=${Q_REPLY}"
        }
        kwin_window_owner_pids "$@"
    )
}

_new_tmp() { Q_TMP=$(mktemp -d); export Q_TMP; }

# T5.1 — KWin reports two of three PIDs: both printed, rc 0, temp script removed.
test_t5_1() {
    _new_tmp; local out rc=0
    out=$(Q_REPLY="111,333" _query 111 222 333) || rc=$?
    if (( rc == 0 )) && [[ "$out" == $'111\n333' ]] \
            && grep -q 'var want = \[111,222,333\];' "$Q_TMP/script.js" \
            && [[ -z "$(find "$Q_TMP" -name 'mcss_query_*.js')" ]]; then
        _pass "T5.1 — matched PIDs printed one per line; script asks for all PIDs and is cleaned up"
    else
        _fail "T5.1" "rc=$rc out='$out' left=$(find "$Q_TMP" -name 'mcss_query_*.js' | wc -l)"
    fi
    rm -rf "$Q_TMP"
}

# T5.2 — KWin prints nothing (journal lag / script failed): bounded retries, rc 1.
test_t5_2() {
    _new_tmp; local out rc=0
    out=$(Q_REPLY="NONE" _query 111) || rc=$?
    local reads; reads=$(wc -l < "$Q_TMP/reads" 2>/dev/null || echo 0)
    if (( rc == 1 )) && [[ -z "$out" ]] && (( reads == KWIN_QUERY_READBACK_TRIES )); then
        _pass "T5.2 — no readback: fails open (rc 1) after exactly $KWIN_QUERY_READBACK_TRIES reads"
    else
        _fail "T5.2" "rc=$rc out='$out' reads=$reads (want rc 1, $KWIN_QUERY_READBACK_TRIES reads)"
    fi
    rm -rf "$Q_TMP"
}

# T5.3 — non-integer input PIDs never reach the KWin script (no JS injection);
# all-invalid input returns 1 without loading a script.
test_t5_3() {
    _new_tmp; local out rc=0 rc2=0
    out=$(Q_REPLY="111" _query 111 '1);evil(' abc) || rc=$?
    local js; js=$(cat "$Q_TMP/script.js" 2>/dev/null)
    rm -f "$Q_TMP/name" "$Q_TMP/script.js"
    Q_REPLY="111" _query 'x' '' >/dev/null || rc2=$?
    if (( rc == 0 )) && [[ "$out" == "111" ]] && [[ "$js" == *'var want = [111];'* ]] \
            && [[ "$js" != *evil* ]] && (( rc2 == 1 )) && [[ ! -e "$Q_TMP/name" ]]; then
        _pass "T5.3 — only integer PIDs go into the script; none valid → rc 1, nothing loaded"
    else
        _fail "T5.3" "rc=$rc out='$out' rc2=$rc2 loaded2=$([[ -e "$Q_TMP/name" ]] && echo yes || echo no)"
    fi
    rm -rf "$Q_TMP"
}

# T5.4 — junk in the readback list is skipped; an empty list is "no match", rc 1.
test_t5_4() {
    _new_tmp; local out rc=0 out2 rc2=0
    out=$(Q_REPLY="12,x9,,34" _query 12 34) || rc=$?
    out2=$(Q_REPLY="" _query 12) || rc2=$?
    if (( rc == 0 )) && [[ "$out" == $'12\n34' ]] && (( rc2 == 1 )) && [[ -z "$out2" ]]; then
        _pass "T5.4 — readback parsed strictly; empty pids= means no window (rc 1)"
    else
        _fail "T5.4" "rc=$rc out='$out' rc2=$rc2 out2='$out2'"
    fi
    rm -rf "$Q_TMP"
}

# T5.5 — another query's line in the same journal window is ignored.
test_t5_5() {
    _new_tmp; local out rc=0
    out=$(Q_REPLY="NONE" Q_OTHER="[kwin_query] mcss_query_OTHER pids=999" _query 999) || rc=$?
    if (( rc == 1 )) && [[ -z "$out" ]]; then
        _pass "T5.5 — only this query's own line is read (name-keyed)"
    else
        _fail "T5.5" "rc=$rc out='$out'"
    fi
    rm -rf "$Q_TMP"
}

# T5.6 — KWin refuses the script (loadScript returns no id): rc 1, script removed.
test_t5_6() {
    _new_tmp; local out rc=0
    out=$(Q_REPLY="111" Q_LOAD_ID="Error: no such method" _query 111) || rc=$?
    if (( rc == 1 )) && [[ -z "$out" ]] && [[ ! -e "$Q_TMP/reads" ]] \
            && [[ -z "$(find "$Q_TMP" -name 'mcss_query_*.js')" ]]; then
        _pass "T5.6 — loadScript failure: rc 1, no journal read, temp script removed"
    else
        _fail "T5.6" "rc=$rc out='$out'"
    fi
    rm -rf "$Q_TMP"
}


# _noborder: run kwin_set_noborder "$1" against a stubbed bounded qdbus.
# Env in: Q_TMP; N_LOAD (what loadScript prints, default 9); N_RUN_RC (rc of
# Script.run, default 0). Every call is logged to $Q_TMP/calls as
# "<limit> <method>"; the script KWin was given is copied to $Q_TMP/script.js.
_noborder() {
    (
        sleep() { :; }
        mcss_resolve_paths() { :; }
        _kwin_import_session_env() { return 0; }
        MCSS_HELPER_DIR="$Q_TMP"
        kwin_qdbus() { echo "UNBOUNDED $3" >> "$Q_TMP/calls"; echo "${N_LOAD:-9}"; }
        _kwin_qdbus_bounded() {
            local limit="$1"; shift
            echo "$limit $3" >> "$Q_TMP/calls"
            case "$3" in
                org.kde.kwin.Scripting.loadScript) cp "$4" "$Q_TMP/script.js"; echo "${N_LOAD-9}" ;;
                org.kde.kwin.Script.run) return "${N_RUN_RC:-0}" ;;
            esac
            return 0
        }
        kwin_set_noborder "$1"
    )
}

# T5.7 — only an integer pid reaches the KWin script; anything else: rc 1, no load.
test_t5_7() {
    _new_tmp; local rc_bad=0 rc_empty=0 rc_ok=0
    _noborder '1);evil(' 2>/dev/null || rc_bad=$?
    _noborder '' 2>/dev/null || rc_empty=$?
    local loaded_bad; loaded_bad=$([[ -e "$Q_TMP/calls" ]] && echo yes || echo no)
    _noborder 4242 2>/dev/null || rc_ok=$?
    if (( rc_bad == 1 && rc_empty == 1 && rc_ok == 0 )) && [[ "$loaded_bad" == no ]] \
            && grep -q 'w.pid !== 4242' "$Q_TMP/script.js"; then
        _pass "T5.7 — kwin_set_noborder: integer pid only (E5), nothing loaded otherwise"
    else
        _fail "T5.7" "rc=$rc_bad/$rc_empty/$rc_ok loaded_bad=$loaded_bad"
    fi
    rm -rf "$Q_TMP"
}

# T5.8 — every qdbus call is time-limited; a failed Script.run is reported (rc 1)
# but the script is still unloaded.
test_t5_8() {
    _new_tmp; local rc=0 rc_fail=0
    _noborder 4242 2>/dev/null || rc=$?
    local calls_ok; calls_ok=$(cat "$Q_TMP/calls")
    : > "$Q_TMP/calls"
    N_RUN_RC=1 _noborder 4242 2>/dev/null || rc_fail=$?
    local calls_fail; calls_fail=$(cat "$Q_TMP/calls")
    if (( rc == 0 && rc_fail == 1 )) \
            && ! grep -q UNBOUNDED <<< "$calls_ok$calls_fail" \
            && [[ $(grep -c "^$KWIN_NOBORDER_QDBUS_TIMEOUT_S " <<< "$calls_ok") -eq 3 ]] \
            && grep -q "unloadScript" <<< "$calls_fail"; then
        _pass "T5.8 — noborder qdbus calls all bounded (${KWIN_NOBORDER_QDBUS_TIMEOUT_S}s); run failure → rc 1, still unloaded"
    else
        _fail "T5.8" "rc=$rc rc_fail=$rc_fail calls_ok=[$(tr '\n' ';' <<< "$calls_ok")] calls_fail=[$(tr '\n' ';' <<< "$calls_fail")]"
    fi
    rm -rf "$Q_TMP"
}

# T5.9 — a load that times out (no id): rc 1, unloaded by name, temp file removed.
test_t5_9() {
    _new_tmp; local rc=0
    N_LOAD="" _noborder 4242 2>/dev/null || rc=$?
    if (( rc == 1 )) && grep -q "unloadScript" "$Q_TMP/calls" \
            && ! grep -q "Script.run" "$Q_TMP/calls" \
            && [[ -z "$(find "$Q_TMP" -name 'mcss_noborder_*.js')" ]]; then
        _pass "T5.9 — timed-out load: rc 1, unloaded by name, temp script removed"
    else
        _fail "T5.9" "rc=$rc calls=[$(tr '\n' ';' < "$Q_TMP/calls")]"
    fi
    rm -rf "$Q_TMP"
}

test_t5_1
test_t5_2
test_t5_3
test_t5_4
test_t5_5
test_t5_6
test_t5_7
test_t5_8
test_t5_9

if (( PASSES + FAILURES != TEST_TOTAL )); then
    echo "[FAIL] ran $((PASSES + FAILURES)) cases, TEST_TOTAL=$TEST_TOTAL" >&2
    FAILURES=$((FAILURES + 1))
fi
echo "$PASSES/$TEST_TOTAL tests passed."
(( FAILURES == 0 ))
