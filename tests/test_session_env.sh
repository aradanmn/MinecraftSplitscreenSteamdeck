#!/bin/bash
set -euo pipefail

# =============================================================================
# Test Suite: _snapshot_session_env under errexit (#294)
# =============================================================================
# #294: _snapshot_session_env runs in the outer supervisor, where the
# `set -euo pipefail` leaking in from the sourced modules is live. Its
# `cur=$(systemctl --user show-environment | sed | head -1)` failed the whole
# pipeline when systemctl failed, and errexit ended the launcher before the
# nested session started (Steam bounced straight back to the library).
#
# Mutation check: drop the `|| cur=""` → case 1 red.
#
# Run: bash tests/test_session_env.sh
# =============================================================================

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
TEST_TOTAL=2
PASSES=0
FAILURES=0
_pass() { echo "[PASS] $1"; PASSES=$((PASSES + 1)); }
_fail() { echo "[FAIL] $1 — $2" >&2; FAILURES=$((FAILURES + 1)); }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "=== _snapshot_session_env (#294) test suite ==="

# _run <systemctl stub body>: source the launcher (functions only), stub
# systemctl, run the snapshot under errexit; print "after" if it returned.
_run() {
    : > "$WORK/bak"
    timeout 30 env -u WAYLAND_DISPLAY DISPLAY=:9 bash -c "
        set -euo pipefail
        source '$REPO_ROOT/minecraftSplitscreen.sh' >/dev/null 2>&1
        set -euo pipefail
        systemctl() { $1; }
        _SESSION_ENV_BAK='$WORK/bak'; LOG='$WORK/log'
        _snapshot_session_env
        echo after
    " 2>/dev/null || true
}

# --- Case 1: systemctl --user fails → falls back to our env, no errexit ----
out=$(_run 'return 1')
if [[ "$out" == "after" ]] && grep -qx "DISPLAY=:9" "$WORK/bak" && grep -qx "#UNSET WAYLAND_DISPLAY" "$WORK/bak"; then
    _pass "1 — a failing systemctl falls back to the inherited env and does not end the launcher"
else
    _fail "1" "out='$out' bak=$(tr '\n' '|' < "$WORK/bak")"
fi

# --- Case 2: systemctl works → its value wins over the inherited one -------
out=$(_run 'printf "DISPLAY=:0\nWAYLAND_DISPLAY=gamescope-0\n"')
if [[ "$out" == "after" ]] && grep -qx "DISPLAY=:0" "$WORK/bak" && grep -qx "WAYLAND_DISPLAY=gamescope-0" "$WORK/bak"; then
    _pass "2 — systemd --user's values are recorded when available"
else
    _fail "2" "out='$out' bak=$(tr '\n' '|' < "$WORK/bak")"
fi

echo
echo "$PASSES/$TEST_TOTAL tests passed."
[[ "$FAILURES" -eq 0 && "$PASSES" -eq "$TEST_TOTAL" ]]
