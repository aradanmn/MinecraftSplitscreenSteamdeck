#!/bin/bash
set -euo pipefail
# =============================================================================
# controlify_config.sh — keep Controlify's split-screen input settings on
# =============================================================================
# Every split-screen player has its own game window, and only one window can
# have focus. Controlify ignores controller input for an unfocused window
# unless `global.out_of_focus_input` is true, so without it only the focused
# player can move (#95, #282). Controlify also shows a one-time "Steam Input is
# Bypassed" screen that an unfocused player cannot dismiss; setting
# `global.seen_bypass_steam_input_notice` skips it.
#
# #282: Controlify 4.x keeps its settings in config/controlify/controlify.json.
# Older builds used config/controlify.json. The launcher used to write only the
# old path, so on current Controlify the fix-up silently did nothing.
#
# This is the ONE place that knows the paths and keys. Both the installer
# (instance_creation.sh, seed before first boot) and the launcher
# (instance_lifecycle.sh, re-assert before every spawn) call it.
#
# Public API:
#   controlify_config_paths <dot_minecraft>    -> print candidate paths, current first
#   controlify_enforce_input <dot_minecraft>   -> set the keys in every existing
#                                                 file; seed the current path if none
#
# Inputs:  <instance>/.minecraft directory; jq.
# Outputs: Controlify config file(s) rewritten atomically (temp file + mv),
#          stderr `[controlify_config]` prefix.
#
# Version history (one line per version; details live in git; max 6 lines):
#   v1.0 2026-12-19  #282: one owner for Controlify paths/keys; 4.x subfolder path
# =============================================================================

# The keys we force on, as a jq update expression (one encoding for both the
# merge into an existing file and the fresh seed below).
# Guarded like the other modules' constants (modules are re-sourceable).
if [[ -z "${_CONTROLIFY_CONFIG_CONSTANTS_LOCKED:-}" ]]; then
    readonly CONTROLIFY_CONFIG_JQ='.global.out_of_focus_input = true | .global.seen_bypass_steam_input_notice = true'
    _CONTROLIFY_CONFIG_CONSTANTS_LOCKED=1   # process-local — NOT exported
fi

# controlify_config_paths: Print the config files Controlify may read, the
# current (4.x) location first. Pure: no filesystem access.
# Inputs:
#   $1 — the instance's .minecraft directory
# Outputs:
#   stdout — one path per line
controlify_config_paths() {
    local mc_dir="$1"
    printf '%s\n' "$mc_dir/config/controlify/controlify.json" \
                  "$mc_dir/config/controlify.json"
}

# controlify_enforce_input: Make sure Controlify will accept input while its
# window is unfocused and will not show the bypass notice.
#   - Every candidate file that exists gets the keys merged in; all other
#     settings (bindings, devices, seen servers) are kept.
#   - If no file exists yet (fresh instance), the current path is seeded.
#   - A file jq cannot parse is left untouched (fail open: never replace a
#     user's settings with a guess).
# Controlify reads its config once at startup and rewrites it on exit, so call
# this before the game starts.
# Inputs:
#   $1 — the instance's .minecraft directory
# Outputs:
#   return — 0 if every existing file was updated (or one was seeded);
#            1 if jq is missing, the directory is empty, or any file was skipped
#   side effects — config file(s) written; stderr messages
controlify_enforce_input() {
    local mc_dir="${1:-}"
    if [[ -z "$mc_dir" ]]; then
        echo "[controlify_config] ERROR: no .minecraft directory given" >&2
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        echo "[controlify_config] WARNING: jq not found; Controlify settings not checked" >&2
        return 1
    fi

    local path tmp found=0 rc=0
    while IFS= read -r path; do
        [[ -f "$path" ]] || continue
        found=1
        tmp="${path}.mcss-tmp.$$"
        if jq "$CONTROLIFY_CONFIG_JQ" "$path" > "$tmp" 2>/dev/null && [[ -s "$tmp" ]]; then
            mv -f "$tmp" "$path"
            echo "[controlify_config] Unfocused-input settings on in $path" >&2
        else
            rm -f "$tmp"
            echo "[controlify_config] WARNING: could not parse $path; left unchanged" >&2
            rc=1
        fi
    done < <(controlify_config_paths "$mc_dir")

    if (( found == 0 )); then
        path=$(controlify_config_paths "$mc_dir" | head -1)
        mkdir -p "$(dirname "$path")"
        jq -n "$CONTROLIFY_CONFIG_JQ" > "$path"
        echo "[controlify_config] Seeded $path ahead of first boot" >&2
    fi
    return "$rc"
}
