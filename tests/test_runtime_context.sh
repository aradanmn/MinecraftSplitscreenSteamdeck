#!/bin/bash
set -euo pipefail

# =============================================================================
# Test Suite: runtime_context.sh — #45 paths/screen/constants resolvers
# =============================================================================
# All tests run the module in a fresh `bash -c` subshell with a controlled
# environment (readonly constants + resolver idempotency flags must not leak
# between cases). No hardware or display required: screen tests use the env
# override and --no-probe paths, which are deterministic everywhere.
# Run: bash tests/test_runtime_context.sh
# =============================================================================

readonly TEST_TOTAL=33

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
RC_MODULE="$REPO_ROOT/modules/runtime_context.sh"

# The module honors legacy override env vars (N_SLOTS, INSTANCES_DIR, ...). If
# the developer's own shell exports any of them, they would leak into the plain
# `rc_run` subshells below and make cases pass/fail for the wrong reason — a
# CI/local split. Strip them from THIS shell so children inherit a clean base;
# cases that test an override set it explicitly via `env VAR=val`.
unset N_SLOTS INSTANCES_DIR LAUNCHER_EXEC SPLITSCREEN_SCREEN_W SPLITSCREEN_SCREEN_H \
      CONTROLLER_MONITOR_RAW_BINDING MCSS_LAUNCHER_ROOT MCSS_INSTANCES_DIR \
      MCSS_LAUNCHER_EXEC MCSS_SCREEN_W MCSS_SCREEN_H MCSS_MAX_PLAYERS \
      MCSS_STEAM_VENDOR_ID MCSS_STEAM_PRODUCT_ID MCSS_RAW_BINDING \
      XDG_CURRENT_DESKTOP KDE_FULL_SESSION MCSS_NESTED_SESSION \
      MCSS_MAX_REFRESH_HZ MCSS_CAP_FPS_TO_REFRESH \
      MCSS_KWIN_WINDOW_DETECT MCSS_GAME_X11 2>/dev/null || true

TESTS_PASSED=0
TESTS_FAILED=0

assert_equals() {
    local actual="$1" expected="$2" test_name="$3"
    if [[ "$actual" == "$expected" ]]; then
        echo "[PASS] $test_name — got \"$actual\""
        TESTS_PASSED=$((TESTS_PASSED + 1))
        return 0
    else
        echo "[FAIL] $test_name — expected \"$expected\", got \"$actual\""
        TESTS_FAILED=$((TESTS_FAILED + 1))
        return 1
    fi
}

# rc_run <bash-snippet> — fresh bash, module sourced first, snippet's stdout
# returned. env vars for the case are passed via `env` by the caller.
rc_run() {
    bash -c "set -euo pipefail; source '$RC_MODULE'; $1" 2>/dev/null
}

_scratch=$(mktemp -d)
trap 'rm -rf "$_scratch"' EXIT

# --- T1: constant defaults ---
out=$(rc_run 'echo "$MCSS_MAX_PLAYERS $MCSS_INSTANCE_PREFIX $MCSS_ACCOUNT_PREFIX $MCSS_WINDOW_TITLE_PREFIX"')
assert_equals "$out" "4 latestUpdate- Player SplitscreenP" "T1: constants default values" || true

# --- T2: Steam Deck controller ids ---
out=$(rc_run 'echo "$MCSS_STEAM_VENDOR_ID:$MCSS_STEAM_PRODUCT_ID"')
assert_equals "$out" "28de:11ff" "T2: Deck built-in vendor/product ids" || true

# --- T3: N_SLOTS legacy override feeds MCSS_MAX_PLAYERS ---
out=$(env N_SLOTS=2 bash -c "set -euo pipefail; source '$RC_MODULE'; echo \$MCSS_MAX_PLAYERS" 2>/dev/null)
assert_equals "$out" "2" "T3: N_SLOTS legacy override honored" || true

# --- T4: CONTROLLER_MONITOR_RAW_BINDING legacy override feeds MCSS_RAW_BINDING ---
out=$(env CONTROLLER_MONITOR_RAW_BINDING=0 bash -c "set -euo pipefail; source '$RC_MODULE'; echo \$MCSS_RAW_BINDING" 2>/dev/null)
assert_equals "$out" "0" "T4: RAW_BINDING legacy override honored" || true

# --- T5: double-source is safe (readonly guards) ---
out=$(rc_run "source '$RC_MODULE'; echo OK")
assert_equals "$out" "OK" "T5: re-sourcing does not trip readonly errors" || true

# --- T6: mcss_resolve_paths detects launcher root from disk ---
mkdir -p "$_scratch/home6/.local/share/PrismLauncher/instances"
out=$(env HOME="$_scratch/home6" bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_resolve_paths; echo \$MCSS_LAUNCHER_ROOT" 2>/dev/null)
assert_equals "$out" "$_scratch/home6/.local/share/PrismLauncher" "T6: launcher root probed from disk (Prism)" || true

# --- T7: INSTANCES_DIR legacy override wins over detection ---
out=$(env HOME="$_scratch/home6" INSTANCES_DIR=/custom/instances bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_resolve_paths; echo \$MCSS_INSTANCES_DIR" 2>/dev/null)
assert_equals "$out" "/custom/instances" "T7: INSTANCES_DIR legacy override honored" || true

# --- T8: LAUNCHER_EXEC legacy override wins over cascade ---
out=$(env HOME="$_scratch/home6" LAUNCHER_EXEC=/my/launcher bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_resolve_paths; echo \$MCSS_LAUNCHER_EXEC" 2>/dev/null)
assert_equals "$out" "/my/launcher" "T8: LAUNCHER_EXEC legacy override honored" || true

# --- T9: AppRun FUSE workaround preferred over AppImage ---
mkdir -p "$_scratch/home9/.local/share/PolyMC/instances" "$_scratch/home9/.local/share/PolyMC/squashfs-root"
touch "$_scratch/home9/.local/share/PolyMC/PolyMC.AppImage" "$_scratch/home9/.local/share/PolyMC/squashfs-root/AppRun"
chmod +x "$_scratch/home9/.local/share/PolyMC/PolyMC.AppImage" "$_scratch/home9/.local/share/PolyMC/squashfs-root/AppRun"
out=$(env HOME="$_scratch/home9" bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_resolve_paths; echo \$MCSS_LAUNCHER_EXEC" 2>/dev/null)
assert_equals "$out" "$_scratch/home9/.local/share/PolyMC/squashfs-root/AppRun" "T9: AppRun preferred over AppImage" || true

# --- T10: mcss_instance_dir shape ---
out=$(env HOME="$_scratch/home9" bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_instance_dir 3" 2>/dev/null)
assert_equals "$out" "$_scratch/home9/.local/share/PolyMC/instances/latestUpdate-3" "T10: mcss_instance_dir shape" || true

# --- T11: screen env override wins WITHOUT --no-probe (override-first) ---
out=$(env SPLITSCREEN_SCREEN_W=1920 SPLITSCREEN_SCREEN_H=1080 bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_resolve_screen; echo \${MCSS_SCREEN_W}x\${MCSS_SCREEN_H}" 2>/dev/null)
assert_equals "$out" "1920x1080" "T11: screen override beats probes (override-first)" || true

# --- T12: --no-probe with no override → 1280x800 fallback (never 720) ---
out=$(rc_run 'mcss_resolve_screen --no-probe; echo "${MCSS_SCREEN_W}x${MCSS_SCREEN_H}"')
assert_equals "$out" "1280x800" "T12: --no-probe fallback is 1280x800" || true

# --- T13: --refresh re-resolves after override change ---
out=$(env SPLITSCREEN_SCREEN_W=800 SPLITSCREEN_SCREEN_H=600 bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_resolve_screen --no-probe; SPLITSCREEN_SCREEN_W=1920 SPLITSCREEN_SCREEN_H=1080 mcss_resolve_screen --refresh --no-probe; echo \${MCSS_SCREEN_W}x\${MCSS_SCREEN_H}" 2>/dev/null)
assert_equals "$out" "1920x1080" "T13: --refresh re-resolves dimensions" || true

# --- T14: mcss_exec_env_string emits set vars + extras, skips unset ---
out=$(env SPLITSCREEN_DEBUG_LOG=/tmp/x.log bash -c "set -euo pipefail; source '$RC_MODULE'; unset TEST_NUMBER MCSS_MODE 2>/dev/null || true; mcss_exec_env_string MCSS_NESTED_SESSION=1" 2>/dev/null)
case "$out" in
    *SPLITSCREEN_DEBUG_LOG=/tmp/x.log*MCSS_NESTED_SESSION=1*)
        if [[ "$out" != *TEST_NUMBER* && "$out" != *MCSS_MODE=* ]]; then
            assert_equals "ok" "ok" "T14: exec_env_string emits set vars + extras, skips unset" || true
        else
            assert_equals "$out" "(no TEST_NUMBER/MCSS_MODE)" "T14: exec_env_string emits set vars + extras, skips unset" || true
        fi
        ;;
    *)
        assert_equals "$out" "(...DEBUG_LOG + NESTED_SESSION=1...)" "T14: exec_env_string emits set vars + extras, skips unset" || true
        ;;
esac

# --- T15: mcss_exec_env_string includes MCSS_NESTED_SESSION (canonical list) ---
out=$(rc_run 'mcss_exec_env_string')
case "$out" in
    *MCSS_NESTED_SESSION=*) assert_equals "ok" "ok" "T15: exec_env_string carries MCSS_NESTED_SESSION" || true ;;
    *) assert_equals "$out" "(should contain MCSS_NESTED_SESSION)" "T15: exec_env_string carries MCSS_NESTED_SESSION" || true ;;
esac

# --- T16: exec_env_string self-resolves origin context (no prior resolve call) ---
out=$(env -u MCSS_ENV_CONTEXT XDG_CURRENT_DESKTOP=gamescope bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_exec_env_string" 2>/dev/null)
case "$out" in
    *MCSS_ENV_CONTEXT=gamescope*) assert_equals "ok" "ok" "T16: exec_env_string resolves context before emitting" || true ;;
    *) assert_equals "$out" "(should contain MCSS_ENV_CONTEXT=gamescope)" "T16: exec_env_string resolves context before emitting" || true ;;
esac

# --- T17: constants re-resolve per process (exported value does NOT beat a child override) ---
# Simulates a child that inherited the parent's resolved MCSS_MAX_PLAYERS=4 but
# was launched with its own N_SLOTS=2 override — the override must win.
out=$(env MCSS_MAX_PLAYERS=4 N_SLOTS=2 bash -c "set -euo pipefail; source '$RC_MODULE'; echo \$MCSS_MAX_PLAYERS" 2>/dev/null)
assert_equals "$out" "2" "T17: child N_SLOTS override beats inherited MCSS_MAX_PLAYERS" || true

# --- T18: mcss_resolve_screen --refresh retains last-good on an empty probe ---
# Prior good 1920x1080 (as if a previous resolution), refresh with no override
# and --no-probe (empty probe result) must NOT clobber it to the 1280x800 fallback.
out=$(env MCSS_SCREEN_W=1920 MCSS_SCREEN_H=1080 bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_resolve_screen --refresh --no-probe; echo \${MCSS_SCREEN_W}x\${MCSS_SCREEN_H}" 2>/dev/null)
assert_equals "$out" "1920x1080" "T18: --refresh retains last-good dims on empty probe" || true

# --- T19: exec_env_string — extras come LAST so env(1) last-wins overrides canonical ---
# The module always exports MCSS_NESTED_SESSION (default 0) at source time, so
# the canonical =0 is ALWAYS present here — the assertion demands strict
# ordering (=0 before =plasma) with no lax fallback arm. Review finding on
# PR #78: the old second arm also matched extras-emitted-FIRST, in which case
# env(1) would resolve =0 in the child and the gamescope guard would refuse
# inside nested Plasma while this test stayed green.
out=$(rc_run 'mcss_exec_env_string MCSS_NESTED_SESSION=plasma')
case "$out" in
    *MCSS_NESTED_SESSION=plasma*MCSS_NESTED_SESSION=0*)
        assert_equals "$out" "(plasma must come AFTER =0, not before)" "T19: extra overrides canonical by position (last-wins)" || true ;;
    *MCSS_NESTED_SESSION=0*MCSS_NESTED_SESSION=plasma*)
        assert_equals "ok" "ok" "T19: extra overrides canonical by position (last-wins)" || true ;;
    *)
        assert_equals "$out" "(canonical =0 then extra =plasma expected)" "T19: extra overrides canonical by position (last-wins)" || true ;;
esac

# --- T20: exec_env_string — word-unsafe value refused, not emitted corrupted ---
# .desktop Exec / env(1) do not shell-unquote, so a value with spaces must be
# refused loudly (caller passes it as its own quoted env arg instead).
out=$(rc_run 'mcss_exec_env_string "BAD_VAL=has space" GOOD=1')
if [[ "$out" != *"has"* && "$out" == *GOOD=1* ]]; then
    assert_equals "ok" "ok" "T20: word-unsafe extra refused; safe extras still emitted" || true
else
    assert_equals "$out" "(no BAD_VAL, GOOD=1 present)" "T20: word-unsafe extra refused; safe extras still emitted" || true
fi

# --- T21/T22: kscreen-doctor gated on a KDE session ------------------------
# SteamOS ships Plasma, so the kscreen-doctor BINARY exists even in Game Mode
# — but with no KWin session it blocks forever on the org.kde.KScreen D-Bus
# service (hung a Game Mode launch, 2026-07-10). The cascade must consult the
# session, not the PATH: outside KDE the probe is skipped entirely (xrandr
# answers); inside KDE it runs and its per-output answer wins. Stub all three
# probes with distinct resolutions so the winner identifies the path taken.
mkdir -p "$_scratch/kbin"
printf '#!/bin/bash\necho "Output: 1 eDP-1 enabled 1280x800@60"\necho "Output: 2 HDMI-A-1 enabled 3840x2160@60"\n' > "$_scratch/kbin/kscreen-doctor"
printf '#!/bin/bash\necho "   1920x1080*+  60.00"\n' > "$_scratch/kbin/xrandr"
printf '#!/bin/bash\necho "  dimensions:    1024x768 pixels"\n' > "$_scratch/kbin/xdpyinfo"
chmod +x "$_scratch/kbin/kscreen-doctor" "$_scratch/kbin/xrandr" "$_scratch/kbin/xdpyinfo"

out=$(env PATH="$_scratch/kbin:$PATH" XDG_CURRENT_DESKTOP=gamescope bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_resolve_screen; echo \${MCSS_SCREEN_W}x\${MCSS_SCREEN_H}" 2>/dev/null)
assert_equals "$out" "1920x1080" "T21: non-KDE session skips kscreen-doctor, xrandr answers" || true

out=$(env PATH="$_scratch/kbin:$PATH" XDG_CURRENT_DESKTOP=KDE bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_resolve_screen; echo \${MCSS_SCREEN_W}x\${MCSS_SCREEN_H}" 2>/dev/null)
assert_equals "$out" "3840x2160" "T22: KDE session probes kscreen-doctor, external output wins over eDP" || true

# --- T23-T26: mcss_detect_max_refresh (#70) --------------------------------
# Reuses mcss_query_displays (kscreen-doctor gated on KDE, then xrandr). Stub
# kscreen-doctor with two enabled outputs at different current-mode refreshes
# so the MAX-across-enabled result is unambiguous. Own kbin dir (rbin) so the
# T21/T22 stubs are untouched. The `@RR*` marks the current mode.
mkdir -p "$_scratch/rbin"
printf '#!/bin/bash\necho "Output: 1 eDP-1 enabled 1280x800@60*!"\necho "Output: 2 HDMI-A-1 enabled 2560x1440@144*!"\n' > "$_scratch/rbin/kscreen-doctor"
printf '#!/bin/bash\ntrue\n' > "$_scratch/rbin/xrandr"
chmod +x "$_scratch/rbin/kscreen-doctor" "$_scratch/rbin/xrandr"

# T23: max current-mode refresh across enabled outputs (KDE session) → 144.
out=$(env PATH="$_scratch/rbin:$PATH" XDG_CURRENT_DESKTOP=KDE bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_detect_max_refresh" 2>/dev/null)
assert_equals "$out" "144" "T23: max refresh across enabled outputs (60,144) → 144" || true

# T24: clamp to [FLOOR=30, CEIL=360] (defends against parse/concat errors; 30Hz
# is a legit battery-saver mode so it is the accepted floor).
printf '#!/bin/bash\necho "Output: 1 eDP-1 enabled 1280x800@600*!"\n' > "$_scratch/rbin/kscreen-doctor"
out=$(env PATH="$_scratch/rbin:$PATH" XDG_CURRENT_DESKTOP=KDE bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_detect_max_refresh" 2>/dev/null)
assert_equals "$out" "360" "T24a: refresh 600 clamped to ceiling 360" || true
printf '#!/bin/bash\necho "Output: 1 eDP-1 enabled 1280x800@20*!"\n' > "$_scratch/rbin/kscreen-doctor"
out=$(env PATH="$_scratch/rbin:$PATH" XDG_CURRENT_DESKTOP=KDE bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_detect_max_refresh" 2>/dev/null)
assert_equals "$out" "30" "T24b: refresh 20 clamped up to floor 30" || true

# T25: a pre-set MCSS_MAX_REFRESH_HZ is the override/host-cache — honored
# WITHOUT re-probing (a nested re-probe would return the synthetic 60), still
# clamped. Stub advertises 144 to prove the override wins over the probe.
printf '#!/bin/bash\necho "Output: 1 eDP-1 enabled 1280x800@144*!"\n' > "$_scratch/rbin/kscreen-doctor"
out=$(env PATH="$_scratch/rbin:$PATH" XDG_CURRENT_DESKTOP=KDE MCSS_MAX_REFRESH_HZ=90 bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_detect_max_refresh" 2>/dev/null)
assert_equals "$out" "90" "T25a: pre-set MCSS_MAX_REFRESH_HZ override honored (no re-probe)" || true
out=$(env PATH="$_scratch/rbin:$PATH" XDG_CURRENT_DESKTOP=KDE MCSS_MAX_REFRESH_HZ=999 bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_detect_max_refresh" 2>/dev/null)
assert_equals "$out" "360" "T25b: override still clamped to ceiling 360" || true

# T26: nothing detected → documented fallback (60). A gamescope session gates
# out kscreen-doctor and the xrandr stub answers nothing.
out=$(env PATH="$_scratch/rbin:$PATH" XDG_CURRENT_DESKTOP=gamescope bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_detect_max_refresh" 2>/dev/null)
assert_equals "$out" "60" "T26: no probe answer → fallback 60" || true

# T27: Game-Mode xrandr path rounds, does not floor. Under gamescope the outer
# XWayland advertises the active output's refresh a hair UNDER nominal — on real
# hardware 90Hz OLED reports "89.89*" and a docked 60Hz panel reports "59.96*"
# (verified on-Deck 2026-07-20, both handheld and docked). int(x+0) floored those
# to 89/59; int(x+0.5) rounds to the true 90/60. kscreen-doctor is gated out by
# the gamescope session, so only the xrandr branch runs — the production path.
printf '#!/bin/bash\necho "eDP-1 connected 1280x800+0+0 (normal) 0mm x 0mm"\necho "   1280x800     89.89*+"\n' > "$_scratch/rbin/xrandr"
chmod +x "$_scratch/rbin/xrandr"
out=$(env PATH="$_scratch/rbin:$PATH" XDG_CURRENT_DESKTOP=gamescope bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_detect_max_refresh" 2>/dev/null)
assert_equals "$out" "90" "T27a: gamescope xrandr 89.89* rounds to 90 (handheld OLED)" || true
printf '#!/bin/bash\necho "DP-1 connected 1920x1080+0+0 (normal) 0mm x 0mm"\necho "   1920x1080     59.96*+"\n' > "$_scratch/rbin/xrandr"
chmod +x "$_scratch/rbin/xrandr"
out=$(env PATH="$_scratch/rbin:$PATH" XDG_CURRENT_DESKTOP=gamescope bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_detect_max_refresh" 2>/dev/null)
assert_equals "$out" "60" "T27b: gamescope xrandr 59.96* rounds to 60 (docked)" || true

# --- T28-T30: #277 window flags survive the nested re-exec ------------------
# The nested session is a FRESH process (env does not carry over); only what
# mcss_exec_env_string emits reaches the launcher that acts on these flags.
# Without them in the canonical list, MCSS_KWIN_WINDOW_DETECT=1 set in Steam's
# launch options silently read as 0 inside the nested session.
out=$(env MCSS_KWIN_WINDOW_DETECT=1 MCSS_GAME_X11=1 bash -c "set -euo pipefail; source '$RC_MODULE'; mcss_exec_env_string" 2>/dev/null)
case " $out " in
    *" MCSS_KWIN_WINDOW_DETECT=1 "*) assert_equals ok ok "T28: exec_env_string carries MCSS_KWIN_WINDOW_DETECT=1" || true ;;
    *) assert_equals "$out" "(…MCSS_KWIN_WINDOW_DETECT=1…)" "T28: exec_env_string carries MCSS_KWIN_WINDOW_DETECT=1" || true ;;
esac
case " $out " in
    *" MCSS_GAME_X11=1 "*) assert_equals ok ok "T29: exec_env_string carries MCSS_GAME_X11=1" || true ;;
    *) assert_equals "$out" "(…MCSS_GAME_X11=1…)" "T29: exec_env_string carries MCSS_GAME_X11=1" || true ;;
esac
out=$(rc_run 'echo "$MCSS_GAME_X11 $MCSS_KWIN_WINDOW_DETECT"')
assert_equals "$out" "0 0" "T30: MCSS_GAME_X11 and MCSS_KWIN_WINDOW_DETECT default OFF" || true

# --- Summary ---
echo ""
echo "$TESTS_PASSED/$TEST_TOTAL tests passed."

# Exit non-zero if any assertion failed — the contract every other tests/test_*.sh
# honors (an all-|| true suite that always exits 0 hides regressions from any
# pre-push / verify chain that gates on exit status).
[[ "$TESTS_FAILED" -eq 0 ]]
