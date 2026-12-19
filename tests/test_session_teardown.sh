#!/bin/bash
set -euo pipefail

# =============================================================================
# Test Suite: nested-session teardown under Steam's reaper (#285)
# =============================================================================
# #285: after a session ended, kwin_wayland, the session dbus-daemon and the
# portals stayed alive under Steam's `reaper SteamLaunch`, so Steam sat on
# "Abort game" with nothing on screen. Three causes, one case each here:
#   - _end_nested_session returned 1 on its KILL pass (`[ ] && sleep` as the
#     loop's last command) and the errexit leaking in from the modules killed
#     the supervisor after its first pass (case 5);
#   - kwin_wayland's /proc/<pid>/environ is root-only, so the env-tag scoping
#     could never claim it (cases 1-3: ownership by reaper parentage instead);
#   - the dbus/portal helpers were never on the name list (case 3 kills
#     arbitrary leftovers, whatever their name).
# Case 4 guards the blast radius: with no reaper ancestor, nothing outside the
# run is touched.
#
# Every process this suite kills is one it started under its own fake reaper
# (a script named `reaper` run with `SteamLaunch` args, matching Steam's
# cmdline shape). No real Steam/KWin process is involved.
#
# Mutation checks: reaper match removed → 1, 3 red; ancestor chain not
# excluded → 2 red (and 3 kills itself); KILL pass dropped → 3 red (the
# TERM-ignoring sibling survives); TERM pass dropped → 3 red (the polite
# sibling never sees TERM); `return 0` dropped / old `&& sleep` → 5 red;
# leftovers not limited to the reaper's children → 4 red.
#
# Run: bash tests/test_session_teardown.sh
# =============================================================================

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
TEST_TOTAL=5
PASSES=0
FAILURES=0
_pass() { echo "[PASS] $1"; PASSES=$((PASSES + 1)); }
_fail() { echo "[FAIL] $1 — $2" >&2; FAILURES=$((FAILURES + 1)); }

WORK="$(mktemp -d)"
STARTED_PIDS=()
cleanup_suite() {
    local p
    for p in "${STARTED_PIDS[@]:-}"; do
        [[ -n "$p" ]] && kill -KILL "$p" 2>/dev/null || true
    done
    rm -rf "$WORK"
}
trap cleanup_suite EXIT

echo "=== Nested-session teardown (#285) test suite ==="

# Fake reaper: starts three "leftover" siblings (a plain sleep, a sleep that
# ignores TERM, and a shell with its own sleep child), records their PIDs,
# runs the subject after `--` as its child, then KILLs whatever is left.
mkdir -p "$WORK/steam"
cat > "$WORK/steam/reaper" <<'EOF'
#!/bin/bash
out="$REAPER_OUT"
echo "$$" > "$out.reaper"
sleep 300 & echo "$!" >> "$out.sibs"
( trap '' TERM; exec sleep 300 ) & echo "$!" >> "$out.sibs"
bash -c 'sleep 300 & echo "$!" > "$0.grandchild"; wait' "$out" & echo "$!" >> "$out.sibs"
bash -c 'trap "echo got-term > \"\$0.term\"; exit 0" TERM; while :; do sleep 0.2; done' "$out" & echo "$!" >> "$out.sibs"
sleep 0.3
while [[ "$1" != "--" ]]; do shift; done; shift
"$@" || true
for p in $(jobs -p); do kill -KILL "$p" 2>/dev/null || true; done
[[ -f "$out.grandchild" ]] && kill -KILL "$(cat "$out.grandchild")" 2>/dev/null || true
wait 2>/dev/null || true
EOF
chmod +x "$WORK/steam/reaper"

# Subject prelude: source the launcher (defines functions only), neutralise
# the environment probe and systemctl, use a unique LOG so _mcss_own_run_pids
# can never match a real process.
PRELUDE="set -euo pipefail; source '$REPO_ROOT/minecraftSplitscreen.sh' >/dev/null 2>&1;
mcss_resolve_environment() { MCSS_ENV_CONTEXT=test; }; systemctl() { :; };
LOG='$WORK/run.log'; set -euo pipefail"

alive() { kill -0 "$1" 2>/dev/null; }

run_under_reaper() {   # $1 = output prefix, $2 = subject script
    REAPER_OUT="$1" timeout 60 "$WORK/steam/reaper" SteamLaunch AppId=1 -- bash -c "$PRELUDE; $2" > "$1.stdout" 2> "$1.stderr" || true
}

# --- Case 1: reaper found from a direct child and through a wrapper ---------
test_1() {
    local o="$WORK/c1"
    run_under_reaper "$o" 'echo "direct=$(_mcss_steam_reaper_pid)"; bash -c "'"$PRELUDE"'; echo nested=\$(_mcss_steam_reaper_pid)"'
    local r; r=$(cat "$o.reaper")
    if grep -qx "direct=$r" "$o.stdout" && grep -qx "nested=$r" "$o.stdout"; then
        _pass "1 — _mcss_steam_reaper_pid finds Steam's reaper (direct child and via a wrapper)"
    else
        _fail "1" "reaper=$r stdout=$(tr '\n' '|' < "$o.stdout")"
    fi
}

# --- Case 2: leftovers = the reaper's other children, never our own chain ---
test_2() {
    local o="$WORK/c2"
    run_under_reaper "$o" 'bash -c "'"$PRELUDE"'; _mcss_reaper_leftovers \$(_mcss_steam_reaper_pid) | sort -n | tr \"\\n\" \" \""'
    local want; want=$(sort -n "$o.sibs" | tr '\n' ' ')
    if [[ "$(cat "$o.stdout")" == "$want" ]]; then
        _pass "2 — _mcss_reaper_leftovers lists exactly the reaper's other children"
    else
        _fail "2" "want='$want' got='$(cat "$o.stdout")'"
    fi
}

# --- Case 3: supervised reap kills every leftover tree, then reports clean --
test_3() {
    local o="$WORK/c3"
    run_under_reaper "$o" '_supervise_reap_nested_session ""; echo "returned=$?"; for p in $(cat '"'$o.sibs'"') $(cat '"'$o.grandchild'"'); do kill -0 $p 2>/dev/null && echo "alive=$p"; done; true'
    if grep -qx "returned=0" "$o.stdout" && ! grep -q "^alive=" "$o.stdout" \
       && [[ -f "$o.term" ]] \
       && grep -q "steam reaper: $(cat "$o.reaper")" "$WORK/run.log" \
       && grep -q "confirmed clean" "$WORK/run.log"; then
        _pass "3 — supervised reap kills all leftovers (incl. a TERM-ignoring one and a grandchild; TERM is sent before KILL) and returns 0"
    else
        _fail "3" "stdout=$(tr '\n' '|' < "$o.stdout") log=$(tail -3 "$WORK/run.log" | tr '\n' '|')"
    fi
}

# --- Case 4: no reaper ancestor → nothing outside the run is touched --------
test_4() {
    local o="$WORK/c4" bystander
    sleep 300 & bystander=$!; STARTED_PIDS+=("$bystander")
    : > "$WORK/run.log"
    timeout 60 bash -c "$PRELUDE; _supervise_reap_nested_session ''; echo returned=\$?" > "$o.stdout" 2>&1 || true
    if alive "$bystander" && grep -qx "returned=0" "$o.stdout" && grep -q "steam reaper: none" "$WORK/run.log"; then
        _pass "4 — without a Steam reaper the reap touches nothing else"
    else
        _fail "4" "bystander alive=$(alive "$bystander" && echo y || echo n) stdout=$(tr '\n' '|' < "$o.stdout")"
    fi
    kill -KILL "$bystander" 2>/dev/null || true
}

# --- Case 5: _end_nested_session returns 0 under errexit --------------------
test_5() {
    local out
    out=$(timeout 30 bash -c "$PRELUDE; _end_nested_session; echo after" 2>/dev/null || true)
    if [[ "$out" == "after" ]]; then
        _pass "5 — _end_nested_session returns 0, so errexit no longer kills the supervisor"
    else
        _fail "5" "got '$out'"
    fi
}

test_1; test_2; test_3; test_4; test_5

echo
echo "$PASSES/$TEST_TOTAL tests passed."
[[ "$FAILURES" -eq 0 && "$PASSES" -eq "$TEST_TOTAL" ]]
