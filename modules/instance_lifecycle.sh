#!/bin/bash
set -euo pipefail

# =============================================================================
# INSTANCE LIFECYCLE MODULE
# =============================================================================
# Spawns and terminates individual Minecraft instances inside bwrap sandboxes.
# Manages the shared JSON state file (atomic writes via jq + tmp + mv).
# Coordinates with the window manager for layout application.
#
# Dependencies (sourced at the top of the orchestrator):
#   dock_detection.sh, controller_monitor.sh, window_manager.sh
#
# Public API:
#   spawn_instance(slot, event_node, js_node)
#   teardown_instance(slot)
#   teardown_all_instances()
#   slot_is_active(slot)          — exit 0 if active, 1 otherwise
#
# State file:
#   read_state()                  — stdout: JSON or "null"
#   update_slot_state(slot, jq_expr)
#   get_active_slots()            — stdout: "1 3" (space-separated, ascending)
#   get_bwrap_pid(slot)           — stdout: PID or empty
#   get_java_pid(slot)            — stdout: PID or empty
#   get_window_id(slot)           — stdout: X11 WID or empty
#   get_window_pid(slot)          — stdout: PID KWin matched a Wayland-only
#                                   window to (#277), or empty
#   _get_slot_field(slot, field, [jq_default]) — generic getter; the ONE
#                                   encoding of .slots[$slot].<field> (#51/D11)
#
# Globals PROVIDED: none cross-module of note (this module owns the state
#   JSON file, not any global variable).
#
# Globals CONSUMED (from runtime_context.sh unless noted):
#   MCSS_ACCOUNT_PREFIX, MCSS_INSTANCE_PREFIX, MCSS_WINDOW_TITLE_PREFIX,
#   MCSS_RAW_BINDING, MCSS_LAUNCHER_EXEC (legacy LAUNCHER_EXEC),
#   MCSS_LAUNCHER_ROOT, MCSS_GEOM_DIR, MCSS_PULSE_SERVER,
#   MCSS_STATE_LOCK_TIMEOUT_S, SPLITSCREEN_STATE, LOG (launcher entry script).
#   MCSS_CAP_FPS_TO_REFRESH, MCSS_MAX_REFRESH_HZ (#70: host-sampled maxFps cap).
#
# Functions CONSUMED from other modules (type-guarded — absent is survivable):
#   proxy_start_slot/proxy_virtual_nodes — controller_proxy.sh (#38 PR-b spawn)
#   proxy_stop_slot                      — controller_proxy.sh (#174 teardown)
#   kwin_window_owner_pids, kwin_set_noborder — kwin_positioner.sh (#277)
#   CONTROLLER_MONITOR_STEAM_VENDOR — legacy alias for MCSS_STEAM_VENDOR_ID,
#   still read by _build_bwrap_command's vendor comparison.
#   Test-only overrides: SPLITSCREEN_MOCK_SPAWN, BWRAP_CMD.
#
# Inputs:  SPLITSCREEN_STATE JSON, /proc pid trees (pgrep-based), js/event
#          device nodes under /dev/input.
# Outputs: atomic writes to the state JSON (tmp+mv via _atomic_write), spawns
#          bwrap+JVM processes, stderr lines prefixed `[instance_lifecycle]`
#          (and per-function prefixes like `[spawn_instance]`).
#
# Environment overrides (for testing):
#   BWRAP_CMD                     — override bwrap path
#   MCSS_LAUNCHER_EXEC            — override PolyMC executable path (legacy name
#                                     LAUNCHER_EXEC still works via mcss_resolve_paths)
#   SPLITSCREEN_STATE             — override state file path
#   MCSS_LAUNCHER_ROOT — override launcher base dir (resolved by runtime_context.sh)
#
# Version history (one line per version; details live in git; max 6 lines):
#   v1.12 2026-12-20 #219: teardown guard keys on tracked pids/wid; reserve nulls wid
#   v1.11 2026-12-19 #281: on-screen loading/error panel; PolyMC account check
#   v1.10 2026-12-19 #282: Controlify re-assert via controlify_config.sh (4.x subfolder path)
#   v1.9 2026-12-19  #277: X11 vs Wayland windows detected per slot (no flag);
#                    window_pid + borderless-once for Wayland windows
#   v1.8 2026-12-16  MCSS_KWIN_WINDOW_DETECT: _poll_for_window asks KWin (Wayland)
# =============================================================================

# #45: instance prefix, account prefix, window-title prefix, slot count, and
# raw-binding flag are owned by runtime_context.sh. Sourcing it here is
# idempotent (process-local sentinels) and makes standalone sourcing (unit
# tests) behave like the launcher prologue, which sources it first.
source "$(dirname "${BASH_SOURCE[0]}")/runtime_context.sh"

# --- Module-level constants ---
# Guarded (house pattern from runtime_context.sh's _MCSS_CONSTANTS_LOCKED):
# modules are re-sourceable within one process, so an unguarded readonly
# would abort on the second source.
if [[ -z "${_INSTANCE_LIFECYCLE_CONSTANTS_LOCKED:-}" ]]; then
    readonly INSTANCE_LIFECYCLE_POLL_INTERVAL_S=0.5
    readonly INSTANCE_LIFECYCLE_POLL_TIMEOUT_S=60
    # Fix #86: INSTANCE_LIFECYCLE_WINDOW_WAIT_TIMEOUT_S deleted — zero references
    # repo-wide (dead constant, #86 item c).
    readonly INSTANCE_LIFECYCLE_TEARDOWN_GRACE_S=10
    # Title-keeper: after the window is found, Minecraft's own startup overwrites the
    # caption (SplitscreenP<slot> → "Minecraft* <ver>" — the flash). Re-assert our name
    # a few times over this window to win the race so the label sticks on screen.
    readonly INSTANCE_LIFECYCLE_TITLE_REASSERT_COUNT=15
    readonly INSTANCE_LIFECYCLE_TITLE_REASSERT_INTERVAL_S=1
    # Map-keeper (Fix #57, UNTESTED 2026-07-05): in handheld/full-screen the game's own
    # LATE window setup (GL context / fullscreen switch, well after apply_layout positioned
    # the window) can leave the override_redirect'd window UNMAPPED → black screen with audio
    # (the first on-Deck handheld symptom). Poll the window over its startup and re-map it if
    # the game unmapped it. Longer than the title flash because the unmap can land after MC
    # finishes loading assets: ~90s of coverage (45 × 2s) then self-exit.
    readonly INSTANCE_LIFECYCLE_MAP_KEEP_COUNT=45
    readonly INSTANCE_LIFECYCLE_MAP_KEEP_INTERVAL_S=2
    # Window poll can take longer than the java poll (MC takes 60-90s to open its window).
    readonly INSTANCE_LIFECYCLE_WINDOW_POLL_TIMEOUT_S=120
    # #277 window detection: ask KWin every 4th window-poll iteration (every 2 s at
    # the 0.5 s interval) — a KWin query costs a script load plus a journal read.
    readonly INSTANCE_LIFECYCLE_KWIN_QUERY_EVERY=4
    # H11: derive loop iteration counts from timeout / interval instead of hardcoding 120/240
    # (which silently duplicated the constants). awk handles the fractional 0.5s interval.
    INSTANCE_LIFECYCLE_JAVA_POLL_ITERS=$(awk "BEGIN{print int(${INSTANCE_LIFECYCLE_POLL_TIMEOUT_S}/${INSTANCE_LIFECYCLE_POLL_INTERVAL_S})}")
    INSTANCE_LIFECYCLE_WINDOW_POLL_ITERS=$(awk "BEGIN{print int(${INSTANCE_LIFECYCLE_WINDOW_POLL_TIMEOUT_S}/${INSTANCE_LIFECYCLE_POLL_INTERVAL_S})}")
    readonly INSTANCE_LIFECYCLE_JAVA_POLL_ITERS INSTANCE_LIFECYCLE_WINDOW_POLL_ITERS
    _INSTANCE_LIFECYCLE_CONSTANTS_LOCKED=1   # process-local — NOT exported
fi

# --- Internal functions ---

# Launcher root/executable come from runtime_context.sh's mcss_resolve_paths
# (#45): bare reads of MCSS_LAUNCHER_ROOT / MCSS_LAUNCHER_EXEC, same
# fail-loud-on-lost-export contract as SPLITSCREEN_STATE below. This module's
# old _get_launcher_dir/_get_launcher_exec pair carried a launcher-exec default
# (bare <root>/PolyMC.AppImage) that had silently diverged from the entry
# script's flatpak/PATH cascade — the resolver is now the only cascade.
# Test override: preset MCSS_LAUNCHER_ROOT (replaces INSTANCE_LIFECYCLE_LAUNCHER_DIR).

# _get_state_file: Return the state file path.
_get_state_file() {
    # #50: SPLITSCREEN_STATE is resolved+exported once in runtime_context.sh;
    # no per-module fallback — a lost export must fail loud, not fork the system
    # across two state files.
    echo "$SPLITSCREEN_STATE"
}

# _get_bwrap_cmd: Return the bwrap command path.
_get_bwrap_cmd() {
    echo "${BWRAP_CMD:-bwrap}"
}

# _ensure_state_file: Reset the state file to default (all slots inactive).
# Called on every startup to guarantee a known clean state.
# $1 (optional) = mode (docked|handheld); defaults via get_display_mode. #46:
# this is now the ONLY initializer — the launcher's three inline JSON blobs
# (hardcoded "docked") had already drifted against this function's hardcoded
# "handheld", and none of the four consulted dock detection.
_ensure_state_file() {
    local mode="${1:-}"
    if [[ -z "$mode" ]]; then
        mode=$(get_display_mode 2>/dev/null) || mode=""
    fi
    [[ "$mode" == "docked" || "$mode" == "handheld" ]] || mode="handheld"

    local state_file
    state_file=$(_get_state_file)

    local dir
    dir=$(dirname "$state_file")
    mkdir -p "$dir"

    # Always reset — stale state from a previous crashed session poisons the next.
    # wid field holds the X11 window ID (hex integer) so apply_layout can locate
    # the Minecraft window without relying on xdotool name-search (which fails in
    # gamescope's XWayland where xdotool set_window --name doesn't persist).
    # Fix #51 (D11): atomic write — lock-free readers rely on mv atomicity,
    # and _set_mode's initializer (which now delegates here) wrote atomically.
    _atomic_write "$state_file" "$(jq -n --arg mode "$mode" '{
        mode: $mode,
        slots: {
            "1": {active: false, pid: null, event_node: null, js_node: null, bwrap_pid: null, wid: null, window_pid: null},
            "2": {active: false, pid: null, event_node: null, js_node: null, bwrap_pid: null, wid: null, window_pid: null},
            "3": {active: false, pid: null, event_node: null, js_node: null, bwrap_pid: null, wid: null, window_pid: null},
            "4": {active: false, pid: null, event_node: null, js_node: null, bwrap_pid: null, wid: null, window_pid: null}
        }
    }')"
    # Fix #172: the per-slot geom cache is session-scoped and must not outlive
    # the state file it describes. Teardown clears each slot's entry, but a
    # session that crashes or is killed never runs teardown at all — and a
    # surviving entry mispositions the NEXT session, because X11 recycles window
    # ids so the cache's WID key matches a different window instance and
    # apply_layout skips repositioning. Resetting state is exactly the moment
    # any prior session's geometry stops being true.
    rm -f "${MCSS_GEOM_DIR:-/tmp/mcss-geom}"/slot* 2>/dev/null || true
    echo "[instance_lifecycle] Reset state file: $state_file (geom cache cleared)" >&2
}

# _atomic_write: Write JSON content atomically to a file.
# $1 = file path, $2 = JSON content
_atomic_write() {
    local target="$1"
    local content="$2"
    # H3 (UNTESTED 2026-06-27): unique temp per writer. `$$` is the PARENT shell pid — it is
    # IDENTICAL across backgrounded `{ } &` subshells (only $BASHPID differs), so two
    # concurrent spawns would write the SAME ".tmp.$$" and clobber each other before mv,
    # corrupting the state file. mktemp gives each writer its own temp.
    local tmp
    tmp=$(mktemp "${target}.tmp.XXXXXX") || {
        echo "[instance_lifecycle] ERROR: mktemp failed for $target" >&2
        return 1
    }
    printf '%s\n' "$content" > "$tmp" && mv -f "$tmp" "$target" || {
        rm -f "$tmp" 2>/dev/null
        return 1
    }
}

# (_write_splitscreen_properties removed 2026-06-23 — the Splitscreen Support mod that
# consumed .minecraft/config/splitscreen.properties is no longer installed; KWin does the
# window tiling. See [[windowing-solution-confirmed]].)

# _vendor_of_js_node: Given $1 = a /dev/input/jsN path, echo the lowercased Vendor of the
# /proc/bus/input/devices block whose `H: Handlers=` field contains that EXACT jsN token.
# Token equality (split on whitespace, compare ==), NEVER substring — so js1 does NOT match
# js10/js11; otherwise a wrong-but-parseable 28de match could flip the per-slot ALLOW.
# Echoes the 4-hex vendor (lowercased) or empty (no match / unparseable).
_vendor_of_js_node() {
    local js_path="${1:-}"
    [[ -z "$js_path" ]] && return 0
    local want
    want=$(basename "$js_path")            # e.g. "js1"
    [[ -z "$want" ]] && return 0

    # Fix #51 (D13): block capture via controller_monitor's
    # parse_input_device_blocks (sourced before this module per
    # runtime_modules.list). Keying stays here: exact handler-token equality
    # (never substring, so "js1" != "js10").
    local vendor product name handlers sysfs phys keybits uniq _h
    # shellcheck disable=SC2034  # fixed-width record (#38 PR3 field 8: uniq):
    # only vendor+handlers used
    while IFS=$'\x1f' read -r vendor product name handlers sysfs phys \
        keybits uniq; do
        for _h in $handlers; do
            if [[ "$_h" == "$want" ]]; then
                echo "$vendor"
                return 0
            fi
        done
    done < <(parse_input_device_blocks \
        "${PROC_INPUT_DEVICES:-/proc/bus/input/devices}" 2>/dev/null || true)
    return 0
}

# _vp_of_js_node: like _vendor_of_js_node, but echoes "vendor product" (both
# 4-hex lowercased, or empty) for the block owning the exact jsN token. #38
# PR-b: this is the device-id the per-slot evsieve virtual advertises, so
# Controlify sees the right controller type through the proxy.
_vp_of_js_node() {
    local js_path="${1:-}"
    [[ -z "$js_path" ]] && return 0
    local want
    want=$(basename "$js_path")
    [[ -z "$want" ]] && return 0
    local vendor product name handlers sysfs phys keybits uniq _h
    # shellcheck disable=SC2034  # fixed-width record; only vendor/product/handlers used
    while IFS=$'\x1f' read -r vendor product name handlers sysfs phys \
        keybits uniq; do
        for _h in $handlers; do
            if [[ "$_h" == "$want" ]]; then
                echo "$vendor $product"
                return 0
            fi
        done
    done < <(parse_input_device_blocks \
        "${PROC_INPUT_DEVICES:-/proc/bus/input/devices}" 2>/dev/null || true)
    return 0
}

# _maybe_proxy_swap: #38 PR-b. Given a slot and its PHYSICAL pad nodes, return
# the nodes to actually --dev-bind into the sandbox. With MCSS_CONTROLLER_PROXY
# on, start (or idempotently resume) the slot's evsieve proxy reading the
# physical pad and bind its PERSISTENT VIRTUAL node instead — the node a
# reconnect can never invalidate (the whole point of #38; see
# docs/DESIGN-38-RECONNECT-WIRING.md §3.1, on-Deck-proven that no off-the-shelf
# node survives a reconnect). Falls back to the raw physical nodes on ANY proxy
# failure (missing binary, virtual never came up), so a proxy problem degrades
# to today's raw binding rather than launching controller-less. No-op (echoes
# the physical nodes) when the flag is off or there is no pad (handheld).
#
# The physical nodes stay the slot's identity in state — the caller records
# THOSE, and CONTROLLER_REMOVE matches on them. Only the bind target is swapped.
# Inputs:  $1 slot   $2 physical event_node   $3 physical js_node
# Outputs: stdout — "<bind_event> <bind_js>"
_maybe_proxy_swap() {
    local slot="$1" event_node="$2" js_node="$3"
    if [[ "${MCSS_CONTROLLER_PROXY:-0}" != "1" || -z "$js_node" ]]; then
        echo "$event_node $js_node"
        return 0
    fi
    local vendor product
    read -r vendor product < <(_vp_of_js_node "$js_node")
    if ! proxy_start_slot "$slot" "$event_node" "${vendor:-0000}" "${product:-0000}" \
            >/dev/null 2>&1; then
        echo "[instance_lifecycle] slot $slot: proxy_start_slot failed —" \
             "falling back to raw pad bind" >&2
        echo "$event_node $js_node"
        return 0
    fi
    # proxy_virtual_nodes returns "<virt_ev> /dev/input/js<M>" only when the
    # virtual is live (its own -e check), so trust its exit + non-empty output.
    local vnodes virt_ev virt_js
    if vnodes=$(proxy_virtual_nodes "$slot" 2>/dev/null) && [[ -n "$vnodes" ]]; then
        read -r virt_ev virt_js <<< "$vnodes"
        if [[ -n "$virt_ev" && -n "$virt_js" ]]; then
            echo "[instance_lifecycle] slot $slot: binding proxy virtual" \
                 "($virt_ev, $virt_js) for physical ($event_node, $js_node)" >&2
            echo "$virt_ev $virt_js"
            return 0
        fi
    fi
    echo "[instance_lifecycle] slot $slot: proxy virtual node not live —" \
         "falling back to raw pad bind" >&2
    echo "$event_node $js_node"
    return 0
}

# _detect_xauthority: Resolve the X authority cookie for launcher children.
# Fix #51 (D10): factored from _build_direct_command/_build_bwrap_command —
# the two inline copies had drifted (one verified the file exists, one only
# checked non-empty; the stricter check survives, so a stale $XAUTHORITY
# pointing at a deleted file no longer wins). SSH sessions don't carry the
# cookie; the kwin_wayland cmdline names the actual file regardless of login
# session or boot path.
# Inputs:
#   Globals: XAUTHORITY (read, optional)
# Outputs:
#   stdout — xauthority path, or empty when undetectable
_detect_xauthority() {
    if [[ -n "${XAUTHORITY:-}" && -e "${XAUTHORITY:-}" ]]; then
        echo "$XAUTHORITY"
        return 0
    fi
    ps -C kwin_wayland -o args= 2>/dev/null \
        | grep -oP '(?<=--xwayland-xauthority )\S+' | head -1
}

# _launcher_env_core: Env assignments shared by BOTH launch builders.
# Fix #51 (D10): one home for the common core; the per-mode SDL isolation
# vars stay with their builder.
#   APPIMAGE_EXTRACT_AND_RUN=1: the AppImage cannot FUSE-mount inside the
#     sandbox (no fusermount on PATH → "Cannot mount AppImage");
#     extract-and-run sidesteps FUSE entirely.
#   QT_QPA_PLATFORM=xcb: force the launcher's Qt GUI onto X11 — the nested
#     KDE session exports QT_QPA_PLATFORM=wayland, which it would inherit.
#   PULSE_SERVER: absolute path to the host socket so audio works regardless
#     of XDG_RUNTIME_DIR.
#   DISABLE_GAMESCOPE_WSI=1 + RADV_SYS_MEM_LIMIT=50: DRAFT 2026-06-27
#     (research, UNTESTED) — gamescope WSI layer off (the layer keys on the
#     var's PRESENCE; ENABLE_GAMESCOPE_WSI=0 does NOT disable it) + cap
#     RADV's claim on the 16GB unified APU RAM. See
#     docs/RESEARCH-WINDOWING-GAMESCOPE-2026-06-27.md.
# Inputs:
#   $1 — name of the caller's env array (appended to via nameref)
#   Globals: MCSS_PULSE_SERVER (read)
_launcher_env_core() {
    local -n _core_out="$1"
    _core_out+=(
        APPIMAGE_EXTRACT_AND_RUN=1
        QT_QPA_PLATFORM=xcb
        "PULSE_SERVER=$MCSS_PULSE_SERVER"
        DISABLE_GAMESCOPE_WSI=1
        RADV_SYS_MEM_LIMIT=50
    )
}

# _build_direct_command: HANDHELD launch — NO bwrap, full system access. Handheld is one
# player on the Deck's built-in controls; there is NOTHING to isolate, and the sandbox
# actively BREAKS the built-in: `--dev /dev` leaves an empty /dev/input, so the built-in's
# Steam 28de:11ff virtual has no device node to open and Controlify reports "No controllers
# found". Launching directly (like a normal Deck Minecraft run) gives full /dev/input access
# so the built-in works. $1 = slot. Output: a printf '%q'-quoted "env … launcher … -l … -a"
# command string (same shape spawn_instance expects, just without the bwrap prefix).
_build_direct_command() {
    local slot="$1"
    # Path-group values (launcher exec, pulse socket) resolve on call, not
    # source — idempotent, so standalone callers (tests) get canonical values.
    mcss_resolve_paths
    local launcher_exec
    launcher_exec="$MCSS_LAUNCHER_EXEC"

    # Reach the nested session's XWayland the same way the sandbox path does.
    local _xauth
    _xauth=$(_detect_xauthority)

    # Fix #51 (D10): shared core via _launcher_env_core.
    local -a _env=()
    _launcher_env_core _env
    _env+=(
        # Full controller access — the built-in reaches the game as a Steam 28de:11ff
        # virtual, so allow Steam virtual gamepads. Deliberately NO isolation hints
        # (DISABLE_UDEV / udev tmpfs / pipe mask): we WANT normal udev + Steam discovery so
        # the built-in is actually found.
        SDL_GAMECONTROLLER_ALLOW_STEAM_VIRTUAL_GAMEPAD=1
    )
    [[ -n "$_xauth" ]] && _env+=("XAUTHORITY=$_xauth")

    local -a cmd=(
        env
        -u ENABLE_GAMESCOPE_WSI
        "${_env[@]}"
        "${launcher_exec}"
        -l "${MCSS_INSTANCE_PREFIX}${slot}"
        -a "${MCSS_ACCOUNT_PREFIX}${slot}"
    )
    printf '%q ' "${cmd[@]}"
}

# _home_bwrap_bind_args: Return (stdout, word-split, one bwrap flag/value per
# word) the bwrap args to bind $1 (default /home) into the sandbox. Pure — no
# side effects — so a test can point it at a fake symlink instead of the real
# /home.
# #199: on Bazzite (Fedora Silverblue/Kinoite ostree convention), /home is a
# symlink to /var/home, not a real mount point, and bwrap refuses to mount
# onto a symlinked destination ("Can't mount on symlink destination /home"),
# aborting every spawn. Bind the resolved real target instead and recreate
# the symlink inside the sandbox so in-sandbox references to $path/$USER
# still resolve. The Deck's /home is its own real (non-symlink) partition —
# see ff63dce, the original reason this explicit bind exists at all even
# though _build_bwrap_command's --dev-bind / / is already recursive — so it
# takes the plain branch, unchanged from before #199.
_home_bwrap_bind_args() {
    local path="${1:-/home}"
    if [[ -L "$path" ]]; then
        local real
        real="$(readlink -f "$path")"
        printf -- '--dev-bind %s %s --symlink %s %s\n' "$real" "$real" "$real" "$path"
    else
        printf -- '--dev-bind %s %s\n' "$path" "$path"
    fi
}

# _build_bwrap_command: Construct a bwrap command string with printf '%q'
# quoting — the DOCKED/multi-player launch path (see _build_direct_command
# for the handheld/no-sandbox path).
# Inputs:
#   $1 — slot, $2 — event_node, $3 — js_node
#   $4+ — pairs of (mask_event, mask_js) for other controllers to mask
#   Globals: MCSS_RAW_BINDING, MCSS_INSTANCE_PREFIX, MCSS_ACCOUNT_PREFIX,
#     MCSS_PULSE_SERVER (read via _launcher_env_core),
#     CONTROLLER_MONITOR_STEAM_VENDOR (read, legacy alias)
# Outputs:
#   stdout — a single command string (printf '%q' quoted) ready for eval
_build_bwrap_command() {
    local slot="$1"
    local event_node="$2"
    local js_node="$3"
    shift 3
    # Path-group values resolve on call (see _build_direct_command).
    mcss_resolve_paths
    local launcher_exec
    launcher_exec="$MCSS_LAUNCHER_EXEC"

    local -a cmd=(
        $(_get_bwrap_cmd)
        --dev-bind / /
        --dev /dev
        --dev-bind /dev/fuse /dev/fuse
        # Each slot gets an isolated tmpfs for /tmp so PolyMC's qtsingleapp
        # socket is NOT shared between slots. Without this, slot 2's PolyMC
        # would see slot 1's socket, forward its args to slot 1, and exit —
        # leaving slot 2 with no running Minecraft process.
        --tmpfs /tmp
        --dev-bind /tmp/.X11-unix /tmp/.X11-unix
        --dev-bind /run /run
        --dev-bind /dev/dri /dev/dri
        $(_home_bwrap_bind_args /home)
    )
    # STRICT vs POROUS sandbox, decided by whether a specific pad's jsN is bound:
    #   DOCKED / multi-player (a real pad's jsN bound) → STRICT isolation. SDL/Controlify
    #     enumerate controllers via udev (/run/udev) + the Steam IPC pipe + sysfs, NOT just
    #     /dev/input — so bind-isolating /dev/input alone LEAKS every controller (proven:
    #     bind 1 pad, /sys/class/input still listed all 9). Blank the udev DB + mask the Steam
    #     pipe; with SDL_JOYSTICK_DISABLE_UDEV=1 (env below) SDL is forced onto scandir-only,
    #     seeing ONLY the one jsN we bind. Validated live w/ 4 DS4s.
    #   HANDHELD / single player (NO jsN bound — the built-in reaches the game as a Steam
    #     28de:11ff virtual, not a bound node) → POROUS. The built-in is DISCOVERED through
    #     udev + the Steam pipe, so blanking them + DISABLE_UDEV would leave SDL with no
    #     controller (the "built-in dead in handheld" bug). One player ⇒ nothing to isolate.
    local _strict=0
    [[ -n "$js_node" ]] && _strict=1
    if (( _strict )); then
        cmd+=(--tmpfs /run/udev)
        [[ -e "$HOME/.steam/steam.pipe" ]] && cmd+=(--bind /dev/null "$HOME/.steam/steam.pipe")
    fi

    local _raw="$MCSS_RAW_BINDING"
    local _js_bound=0

    # event_node bind: under RAW binding WITH a real js_node we bind js-ONLY and SKIP the
    # eventN. Steam Input's EVIOCGRAB lives on the evdev eventN, NOT on the separate legacy
    # jsN char device (jsN is multiply-openable and has no grab ioctl), so never placing the
    # eventN in this namespace means a grabbed/dead evdev can't be surfaced to Controlify's
    # SDL. When the flag is OFF (legacy virtual path) OR this is the handheld/controller-less
    # case (empty js_node), bind the eventN exactly as before. event_node is otherwise
    # optional — skip an empty/missing source rather than aborting the whole sandbox launch.
    if [[ "$_raw" == "1" && -n "$js_node" ]]; then
        : # raw js-only mode — intentionally do NOT --dev-bind the eventN
    elif [[ -n "$event_node" && -e "$event_node" ]]; then
        cmd+=(--dev-bind "${event_node}" "${event_node}")
    fi

    # js_node is optional — char devices fail -f; use -e which matches any file type
    if [[ -e "$js_node" ]]; then
        cmd+=(--dev-bind "${js_node}" "${js_node}")
        # Set SDL_JOYSTICK_DEVICE to the assigned joystick only
        cmd+=(--setenv "SDL_JOYSTICK_DEVICE" "${js_node}")
        _js_bound=1
    fi

    # SDL_GAMECONTROLLER_ALLOW_STEAM_VIRTUAL_GAMEPAD is per-slot + mode-independent (see the
    # env block below). DEFENSIVE-ONLY under js-only raw binding — no 28de node is ever in a
    # raw namespace, so correctness rests on js-only binding + SDL_JOYSTICK_DISABLE_UDEV, not
    # this hint. Rule: a real raw pad bound (vendor parsed != 28de, OR vendor empty/
    # unparseable) → 0 (don't let SDL fall back to a Steam virtual); the 28de virtual itself
    # OR no js bound (handheld slot 1) → 1.
    local _allow=1
    if (( _js_bound == 1 )); then
        local _js_vendor
        _js_vendor=$(_vendor_of_js_node "$js_node")
        if [[ "$_js_vendor" == "${CONTROLLER_MONITOR_STEAM_VENDOR:-28de}" ]]; then
            _allow=1
        else
            _allow=0
        fi
    fi

    # Mask other controllers so this sandbox can't see another player's pad.
    # Use if-statements, not &&, to avoid set -e treating "file not found" as fatal.
    # INERT under --dev /dev + js-only binding: the fresh devtmpfs at /dev holds NO input
    #   nodes except the single jsN we bind in, so the masked targets simply do not exist
    #   and the -e guard below skips them. The REAL isolation is --dev /dev +
    #   SDL_JOYSTICK_DISABLE_UDEV (proven by the live in-sandbox `ls /dev/input` test), not
    #   this masking. KEPT for revert-safety and for the legacy (flag-OFF) path.
    # N5 (a): NEVER mask THIS slot's own node. If another (e.g. orphaned) slot still
    #   claims the same reused node, masking it would --bind /dev/null over our own
    #   --dev-bind (last bind wins) and leave us with no controller. Confirmed live
    #   2026-06-26 on the disconnect→reconnect→same-node path. Compare per node.
    # N5 (b): don't silently DROP a trailing unpaired arg — mask it too (so no node is
    #   left visible cross-slot) and warn, since an odd count means a producer-side bug.
    while [[ $# -ge 2 ]]; do
        local mask_event="$1" mask_js="$2"
        shift 2
        if [[ -e "$mask_event" && "$mask_event" != "$event_node" ]]; then cmd+=(--bind /dev/null "${mask_event}"); fi
        if [[ -e "$mask_js"    && "$mask_js"    != "$js_node"    ]]; then cmd+=(--bind /dev/null "${mask_js}"); fi
    done
    if [[ $# -ge 1 ]]; then
        echo "[instance_lifecycle] WARNING: slot ${slot} got an odd controller-mask arg count; masking trailing node '$1'" >&2
        if [[ -e "$1" && "$1" != "$event_node" && "$1" != "$js_node" ]]; then cmd+=(--bind /dev/null "$1"); fi
    fi

    # SDL env vars — explicitly override Steam's inherited environment:
    #   SDL_GAMECONTROLLER_ALLOW_STEAM_VIRTUAL_GAMEPAD=${_allow}:
    #     Per-slot and mode-INDEPENDENT (computed above from the bound jsN's vendor).
    #     DEFENSIVE-ONLY under raw js-only binding: EVIOCGRAB is on the evdev eventN, NOT the
    #     legacy jsN, so under raw mode we bind js-ONLY and never place an eventN (nor any
    #     28de node) in this namespace — SDL therefore cannot see a Steam virtual at all and
    #     this hint is moot. It is set =1 only when the bound device IS the 28de virtual
    #     (legacy path) or when no js is bound (handheld slot 1, which depends on Steam
    #     minting the built-in's virtual); =0 when a real raw pad is bound so SDL won't
    #     prefer a phantom Steam virtual. Correctness rests on js-only binding +
    #     SDL_JOYSTICK_DISABLE_UDEV, not on this hint.
    #   SDL_GAMECONTROLLER_IGNORE_DEVICES= (empty):
    #     Left empty (do NOT add 0x28de/0x11ff): under js-only raw binding no 28de node is
    #     ever in the namespace, the 0xVVVV/0xPPPP format is unverified against Controlify's
    #     SDL, and js-only binding already removes the contention. Clearing Steam's inherited
    #     exclusion list keeps SDL free to use the one bound jsN via the classic path.
    #   SDL_JOYSTICK_HIDAPI=0:
    #     Disables HIDAPI backend (no /dev/hidraw* nodes in this sandbox).
    #     SDL3 falls back to pure evdev where our bound event/js nodes live.
    #   SDL_LINUX_JOYSTICK_CLASSIC=1:
    #     Forces classic joystick driver path, ensuring SDL_JOYSTICK_DEVICE
    #     pinning is honoured on Linux. Required for compatibility with the
    #     older Controllable mod's bundled SDL and some gamescope builds.
    # XAUTHORITY: bwrap inherits env but SSH sessions don't have the cookie
    # set — _detect_xauthority (D10) falls back to the kwin_wayland cmdline.
    local _xauth
    _xauth=$(_detect_xauthority)

    # Fix #51 (D10): shared core (AppImage/Qt/audio/WSI) via
    # _launcher_env_core; the SDL isolation vars below are sandbox-specific.
    local -a _env_vars=()
    _launcher_env_core _env_vars
    _env_vars+=(
        SDL_GAMECONTROLLER_ALLOW_STEAM_VIRTUAL_GAMEPAD=${_allow}
        SDL_GAMECONTROLLER_IGNORE_DEVICES=
        SDL_JOYSTICK_HIDAPI=0
        SDL_LINUX_JOYSTICK_CLASSIC=1
    )
    # SDL_JOYSTICK_DISABLE_UDEV=1 — THE key strict-isolation hint, but set ONLY in
    # strict/docked mode. SDL does NOT detect a plain bwrap sandbox as a container, so by
    # default it stays on libudev enumeration and reads every device from the (reachable)
    # udev DB, bypassing our /dev/input bind; this hint is checked BEFORE that sandbox check
    # and forces the scandir("/dev/input") fallback so SDL sees only nodes in this namespace
    # (the one bound pad). In POROUS/handheld mode we must NOT set it — the built-in is
    # discovered via udev, so DISABLE_UDEV would hide it (the built-in-dead-in-handheld bug).
    # (SDL_LINUX_JOYSTICK_CLASSIC does NOT do this — it only filters js vs event node names.)
    # Root-caused via deep-research + live Deck testing 2026-06-26.
    (( _strict )) && _env_vars+=(SDL_JOYSTICK_DISABLE_UDEV=1)
    if [[ -n "$_xauth" ]]; then
        _env_vars+=("XAUTHORITY=$_xauth")
        # If xauth file is in /tmp, bind it into the isolated tmpfs
        [[ "$_xauth" == /tmp/* ]] && cmd+=(--bind "$_xauth" "$_xauth")
    fi

    cmd+=(
        --
        env
        -u ENABLE_GAMESCOPE_WSI
        "${_env_vars[@]}"
        "${launcher_exec}"
        -l "${MCSS_INSTANCE_PREFIX}${slot}"
        -a "${MCSS_ACCOUNT_PREFIX}${slot}"
    )

    # Output the command as a safely-quoted single string
    printf '%q ' "${cmd[@]}"
}

# _poll_for_java: Poll for the Java process PID by matching the slot's
# natives-dir pattern in the process table.
# Inputs:
#   $1 — slot
#   Globals: MCSS_LAUNCHER_ROOT, MCSS_INSTANCE_PREFIX (read),
#     INSTANCE_LIFECYCLE_JAVA_POLL_ITERS, INSTANCE_LIFECYCLE_POLL_INTERVAL_S
# Outputs:
#   stdout — PID, or empty string if not found within the poll timeout
#   return — 0 if found, 1 on timeout (WARNING logged to stderr)
_poll_for_java() {
    local slot="$1"
    local launcher_dir
    launcher_dir="$MCSS_LAUNCHER_ROOT"
    local search_pattern="instances/${MCSS_INSTANCE_PREFIX}${slot}/natives"

    local max_iterations="$INSTANCE_LIFECYCLE_JAVA_POLL_ITERS"

    local _i
    for (( _i = 0; _i < max_iterations; _i++ )); do
        local found_pid
        found_pid=$(pgrep -af "$search_pattern" 2>/dev/null | head -1 | awk '{print $1}' || true)
        if [[ -n "$found_pid" ]]; then
            echo "$found_pid"
            return 0
        fi
        sleep "$INSTANCE_LIFECYCLE_POLL_INTERVAL_S"
    done

    echo "[instance_lifecycle] WARNING: Java process for slot $slot not found within ${INSTANCE_LIFECYCLE_POLL_TIMEOUT_S}s" >&2
    echo ""
    return 1
}

# _collect_slot_pids: echo every PID that could own the slot's Minecraft window —
# all java processes referencing the slot's natives dir PLUS their full descendant
# trees. A modern Minecraft instance has >1 java process (the launcher's child + the
# game JVM), and the GLFW window's _NET_WM_PID can belong to a child we did NOT store
# as get_java_pid (which is just head -1 of the natives match). Searching only that
# one PID is why window detection returned wid=null in production (2026-06-23). One
# PID per line, de-duplicated.
_collect_slot_pids() {
    local slot="$1"
    local search_pattern="instances/${MCSS_INSTANCE_PREFIX}${slot}/natives"
    local roots root
    roots=$(pgrep -f "$search_pattern" 2>/dev/null || true)
    {
        local pid
        for root in $roots; do
            _emit_pid_tree "$root"
        done
    } | awk 'NF && !seen[$0]++'
}

# _emit_pid_tree: recursively echo a PID and all of its descendants (one per line).
_emit_pid_tree() {
    local pid="$1"
    [[ -n "$pid" ]] || return 0
    echo "$pid"
    local child
    for child in $(pgrep -P "$pid" 2>/dev/null || true); do
        _emit_pid_tree "$child"
    done
}

# _poll_for_window: Wait for the Minecraft window to appear.
# Inputs:
#   $1 — slot
#   Globals: MCSS_WINDOW_TITLE_PREFIX (read),
#     INSTANCE_LIFECYCLE_WINDOW_POLL_ITERS, INSTANCE_LIFECYCLE_POLL_INTERVAL_S,
#     INSTANCE_LIFECYCLE_KWIN_QUERY_EVERY
# Outputs:
#   stdout — X11 window ID; empty when the window was found via KWin only (a
#     Wayland client: no X11 id exists) or not found within the poll timeout
#   return — 0 if found (either way), 1 on timeout (WARNING logged to stderr)
# Strategy (via dex — the single X11 layer):
#   1. dex_search --name "SplitscreenP<slot>" — works only with LWJGL 2 (the title
#      property is ignored by LWJGL 3 / GLFW, and modern MC overwrites the caption to
#      "Minecraft* <ver>" right after mapping — the title-flash — so this rarely hits).
#   2. dex_search --pid <pid> across the slot's WHOLE java subtree (matches _NET_WM_PID)
#      — LWJGL 3 (MC 1.18+). On match: rename WM_NAME (dex_set_name) so apply_layout /
#      _get_wid_from_state can find it by name on future calls. Positioning is
#      apply_layout's job. Searching the subtree (not just the stored java_pid) is what
#      makes this tolerant of the two-java-per-instance / wrong-stored-pid case.
#   3. kwin_window_owner_pids over the same subtree (#277: always on, no flag) —
#      a NATIVE Wayland window (GLFW 3.4 / LWJGL 3.4.x) is invisible to 1-2. On a
#      KWin match with no X11 window: return 0 with EMPTY stdout (no wid), record
#      the matched pid as the slot's window_pid (#277), and apply_layout
#      positions the window by that PID through KWin.
_poll_for_window() {
    local slot="$1"

    local max_iterations="$INSTANCE_LIFECYCLE_WINDOW_POLL_ITERS"

    local _i
    for (( _i = 0; _i < max_iterations; _i++ )); do
        # Strategy 1: title-based (works if the LWJGL2 title property was honoured)
        local wid
        wid=$(dex_search --name "${MCSS_WINDOW_TITLE_PREFIX}${slot}" 2>/dev/null | head -1 || true)
        if [[ -n "$wid" ]]; then
            echo "$wid"
            return 0
        fi

        # Strategy 2: PID-based after a short warm-up (LWJGL3 ignores the title
        # property; match the JVM's _NET_WM_PID instead). Try EVERY pid in the slot's
        # java subtree, not just the stored java_pid — the window can belong to a child.
        if (( _i > 10 )); then
            local cand_pid
            while IFS= read -r cand_pid; do
                [[ -n "$cand_pid" ]] || continue
                # tail -1 picks the most-recently-opened window for this PID
                # (avoids grabbing PrismLauncher's own launch dialog if still open)
                wid=$(dex_search --pid "$cand_pid" 2>/dev/null | tail -1 || true)
                if [[ -n "$wid" ]]; then
                    echo "[instance_lifecycle] Found window by PID $cand_pid for slot $slot: wid=$wid" >&2
                    # Rename WM_NAME so apply_layout / _get_wid_from_state can find
                    # it by name on subsequent calls — and so it survives the caption
                    # flash to "Minecraft* <ver>".
                    dex_set_name "$wid" "${MCSS_WINDOW_TITLE_PREFIX}${slot}" 2>/dev/null || true

                    # NOTE: window POSITIONING (override_redirect + move/resize) is
                    # intentionally NOT done here. apply_layout() positions every
                    # active slot via dex right after spawn_instance records this WID.
                    echo "$wid"
                    return 0
                fi
            done < <(_collect_slot_pids "$slot")
        fi

        # Strategy 3: ask KWin. This is how the launcher tells which windowing
        # scheme the game picked, per slot, with no setting: an X11 window is
        # found by dex (strategies 1-2, and the re-check below) and keeps the
        # override_redirect path; a window only KWin sees is a native Wayland
        # one and goes down the KWin path (window_pid, KWin noBorder, placement
        # by PID). #277: was behind MCSS_KWIN_WINDOW_DETECT (default off); with
        # it off a Wayland window was still placed by the same KWin-by-PID
        # fallback, only after the full timeout, so always asking changes when,
        # not how. GLFW 3.4 (LWJGL 3.4.x)
        # opens a NATIVE Wayland window inside the nested Plasma session, which
        # strategies 1-2 (X11 via dex) can never see, so this poll used to run its
        # full timeout before apply_layout's KWin-by-PID fallback placed the window.
        # KWin sees Wayland and X11 windows alike; once it has one for this slot's
        # java subtree, return success with NO wid: apply_layout then positions it
        # by PID through KWin (window_manager's managed frameGeometry path). The
        # X11 strategies stay first so an X11 window keeps the override_redirect
        # path, and dex is re-checked once on a KWin match to close the race where
        # an X11 window maps between the two checks. Every
        # INSTANCE_LIFECYCLE_KWIN_QUERY_EVERY iterations, not every one: each query
        # is a KWin script load plus a journal read. Fails open (PRINCIPLES #5): an
        # unknown answer just keeps polling, exactly as before.
        if (( _i > 10 )) \
                && (( _i % INSTANCE_LIFECYCLE_KWIN_QUERY_EVERY == 0 )) \
                && type kwin_window_owner_pids >/dev/null 2>&1 \
                && kwin_positioner_available; then
            local -a slot_pids=()
            mapfile -t slot_pids < <(_collect_slot_pids "$slot")
            local kwin_pid
            if (( ${#slot_pids[@]} > 0 )) \
                    && kwin_pid=$(kwin_window_owner_pids "${slot_pids[@]}" | head -1) \
                    && [[ -n "$kwin_pid" ]]; then
                wid=$(dex_search --pid "$kwin_pid" 2>/dev/null | tail -1 || true)
                if [[ -n "$wid" ]]; then
                    echo "[instance_lifecycle] Found window by PID $kwin_pid for slot $slot: wid=$wid" >&2
                    dex_set_name "$wid" "${MCSS_WINDOW_TITLE_PREFIX}${slot}" 2>/dev/null || true
                    echo "$wid"
                    return 0
                fi
                echo "[instance_lifecycle] Window for slot $slot found via KWin (pid $kwin_pid, no X11 window: Wayland client); positioning by PID" >&2
                # #277: remember WHICH pid owns the window — placement matches
                # by PID, and it may not be the stored java pid.
                update_slot_state "$slot" "{\"window_pid\": ${kwin_pid}}" || true
                echo ""
                return 0
            fi
        fi

        sleep "$INSTANCE_LIFECYCLE_POLL_INTERVAL_S"
    done

    echo "[instance_lifecycle] WARNING: Window for slot $slot not found within ${INSTANCE_LIFECYCLE_WINDOW_POLL_TIMEOUT_S}s" >&2
    echo ""
    return 1
}

# --- State file management ---

# read_state: Return the current state file as compact JSON, or "null" if the
# file doesn't exist/parse.
read_state() {
    local state_file
    state_file=$(_get_state_file)

    jq -c '.' "$state_file" 2>/dev/null || echo "null"
}

# update_slot_state: Merge a JSON object into one slot's state, atomically.
# The provided object is recursively merged with the existing slot data via
# jq's * operator; lock-serialized so concurrent spawns can't lose a field.
# Inputs:
#   $1 — slot (1-4)
#   $2 — JSON object to merge into .slots[$1]
#   Globals: MCSS_STATE_LOCK_TIMEOUT_S (read)
# Outputs:
#   return — 0 on success; 1 on lock timeout or jq failure (logged to stderr)
#   side effects — atomic write to the state file (tmp+mv, flock-guarded)
update_slot_state() {
    local slot="$1"
    local merge_json="$2"
    local state_file
    state_file=$(_get_state_file)

    # Only initialize if missing — main() calls _ensure_state_file at startup
    if [[ ! -f "$state_file" ]]; then
        _ensure_state_file
    fi

    # H3 (UNTESTED 2026-06-27): serialize the read-modify-write across processes. Up to 4
    # CONTROLLER_ADD spawns run in backgrounded subshells, each doing jq-read → merge → write
    # of the WHOLE file over ~120s, overlapping the main loop's active:true reservation and
    # reap/teardown writes. Without locking, a later writer merging from a STALE snapshot
    # reverts another slot's just-written field → lost bwrap_pid (un-reapable zombie slot) or
    # lost active:true (slot handed out twice → double-spawn / controller on wrong player).
    # flock on a sidecar lock fd makes the jq-read + atomic-write one critical section.
    # #50: use-time derivation from the single-resolved state path (see orchestrator).
    local lock_file="${state_file}.lock"
    (
        # Fix #86: named timeout instead of a bare literal (#86 item a).
        flock -w "${MCSS_STATE_LOCK_TIMEOUT_S:-5}" 9 || {
            echo "[instance_lifecycle] WARNING: state-file lock" \
                 "timeout updating slot $slot" >&2
            exit 1
        }
        local updated
        updated=$(jq --arg slot "$slot" --argjson merge "$merge_json" \
            '.slots[$slot] = ((.slots[$slot] // {}) * $merge)' \
            "$state_file" 2>/dev/null) || {
            echo "[instance_lifecycle] ERROR: jq update failed for slot $slot" >&2
            exit 1
        }
        _atomic_write "$state_file" "$updated"
    ) 9>"$lock_file"
}

# _get_slot_field: Generic per-slot field getter — the ONE encoding of
# ".slots[$slot].<field>" (Fix #51, D11: watchdog and window_manager carried
# their own raw jq copies of the schema). Lock-free like every getter:
# read consistency comes from _atomic_write's atomic mv.
# Inputs:
#   $1 — slot (1-4)
#   $2 — field name (active | pid | bwrap_pid | wid | window_pid | event_node |
#        js_node)
#   $3 — jq default expression for absent/null (default: empty)
# Outputs:
#   stdout — field value, or "" when the state file is missing/invalid
_get_slot_field() {
    local slot="$1" field="$2" default="${3:-empty}"
    local state
    state=$(read_state)

    if [[ "$state" == "null" ]]; then
        echo ""
        return 0
    fi

    jq -r --arg s "$slot" --arg f "$field" \
        ".slots[\$s][\$f] // $default" <<< "$state" 2>/dev/null
}

# get_active_slots: Return active slot numbers as a space-separated string
# (ascending order).
get_active_slots() {
    local state
    state=$(read_state)

    if [[ "$state" == "null" ]]; then
        echo ""
        return 0
    fi

    jq -r '[.slots | to_entries[] | select(.value.active == true) | .key | tonumber] | sort | join(" ")' <<< "$state" 2>/dev/null
}

# get_bwrap_pid: Return the bwrap PID for a slot.
get_bwrap_pid() {
    _get_slot_field "$1" bwrap_pid
}

# get_java_pid: Return the Java PID for a slot. (Schema note: the Java PID is
# stored under the state key "pid".)
get_java_pid() {
    _get_slot_field "$1" pid
}

# get_window_id: Return the X11 window ID (WID) for a slot, or empty if not
# known. Used by apply_layout to find the Minecraft window without an
# xdotool name-search.
get_window_id() {
    _get_slot_field "$1" wid
}

# _strip_wayland_decorations: #277 — remove the title bar and border from a
# slot's NATIVE Wayland window (found via KWin, so no X11 WID and no
# _MOTIF_WM_HINTS for dex_set_decorations to set). Runs once per spawn, before
# the first placement. kwin_set_noborder bounds its own D-Bus calls: an
# unbounded run of it hung spawn_instance for X11 windows in June 2026
# (8431f30), which is why X11 windows never take this path.
# Inputs:
#   $1 — slot; $2 — the X11 WID found for it (empty for a Wayland window)
# Outputs:
#   return — always 0: a title bar left in place is cosmetic, never a reason
#     to fail the spawn (PRINCIPLES #5)
#   side effects — kwin_set_noborder on the slot's window_pid; stderr line
_strip_wayland_decorations() {
    local slot="$1" window_id="${2:-}" wl_pid=""
    [[ -z "$window_id" ]] || return 0
    wl_pid=$(get_window_pid "$slot" 2>/dev/null || true)
    [[ "$wl_pid" =~ ^[0-9]+$ ]] || return 0
    type kwin_set_noborder >/dev/null 2>&1 || return 0
    if kwin_set_noborder "$wl_pid" 2>/dev/null; then
        echo "[spawn_instance] Removed title bar/border via KWin for slot $slot (Wayland window, pid $wl_pid)" >&2
    else
        echo "[spawn_instance] WARNING: could not remove the title bar for slot $slot (Wayland window, pid $wl_pid); continuing" >&2
    fi
    return 0
}

# get_window_pid: Return the PID KWin matched this slot's window to when the
# window is a native Wayland client (no X11 WID exists), or empty. #277: the
# KWin placement path finds windows by PID, and the window can belong to a
# different process in the slot's java subtree than the stored java "pid"
# (the two-java case _collect_slot_pids exists for), which would leave the
# window unplaced (KWin script reports NOMATCH).
get_window_pid() {
    _get_slot_field "$1" window_pid
}

# setInstanceCfgValue: Set (or replace) a key=value line in a PolyMC
# instance.cfg.
# Was a "preserved function" of the pre-modular launcher that never made it into
# a module — spawn_instance has been calling it since the split, so on the Deck
# the call died with exit 127 under set -e. Values must not contain newlines;
# '&', '|' and '\' are escaped for the sed replacement (JVM flags contain none,
# but don't let a future value corrupt the cfg).
# Inputs:
#   $1 — cfg path, $2 — key, $3 — value
setInstanceCfgValue() {
    local cfg="$1" key="$2" value="$3"
    local escaped
    escaped=$(printf '%s' "$value" | sed -e 's/[\\&|]/\\&/g')
    if grep -q "^${key}=" "$cfg" 2>/dev/null; then
        sed -i "s|^${key}=.*|${key}=${escaped}|" "$cfg"
    else
        printf '%s=%s\n' "$key" "$value" >> "$cfg"
    fi
}

# _set_jvm_window_title: Merge the per-slot window-title property into an
# instance.cfg's JvmArgs, preserving whatever flags are already there — the
# installer writes the standard GC flag set (instance_creation.sh:
# MCSS_JVM_GC_FLAGS) and a plain overwrite would strip it on every spawn. Any
# previous title token is removed first so re-spawns don't accumulate stale
# titles.
# Inputs:
#   $1 — cfg path, $2 — slot
_set_jvm_window_title() {
    local cfg_path="$1" slot="$2"
    local existing_jvm_args
    existing_jvm_args=$(grep -m1 '^JvmArgs=' "$cfg_path" 2>/dev/null | cut -d= -f2- || true)
    existing_jvm_args=$(printf '%s' "$existing_jvm_args" \
        | sed -E 's/(^| )-Dorg\.lwjgl\.opengl\.Window\.title=[^ ]*//g' \
        | sed -E 's/^ +| +$//g; s/ +/ /g')
    setInstanceCfgValue "$cfg_path" "OverrideJavaArgs" "true"
    setInstanceCfgValue "$cfg_path" "JvmArgs" \
        "${existing_jvm_args:+${existing_jvm_args} }-Dorg.lwjgl.opengl.Window.title=${MCSS_WINDOW_TITLE_PREFIX}${slot}"
}

# --- Public API ---

# _polymc_account_present: 0 if PolyMC's accounts.json has an account whose
# profile name is $1. Returns 2 when it can't tell (no file, no jq, unreadable
# JSON): callers treat "don't know" as present (fail open).
# Inputs: $1 — account name; Globals: MCSS_LAUNCHER_ROOT (read)
_polymc_account_present() {
    local name="$1" f="${MCSS_LAUNCHER_ROOT:-}/accounts.json" hit
    [[ -f "$f" ]] && command -v jq >/dev/null 2>&1 || return 2
    hit=$(jq -r --arg n "$name" '[.accounts[]? | select(.profile.name == $n)] | length' "$f" 2>/dev/null) || return 2
    [[ "$hit" =~ ^[0-9]+$ ]] || return 2
    (( hit > 0 ))
}

# _slot_notice_area: The screen area for a slot's #281 panel, from the same
# layout rule apply_layout uses. Prints "x y w h"; returns 1 if unknown.
_slot_notice_area() {
    local slot="$1"
    type slot_screen_area >/dev/null 2>&1 || return 1
    mcss_resolve_screen 2>/dev/null || true
    slot_screen_area "$slot" "$(get_active_slots)" "${MCSS_SCREEN_W:-1280}" "${MCSS_SCREEN_H:-800}"
}

# _slot_notice: Show (or update) a slot's #281 panel. Fail-open wrapper: a
# missing module or an undrawable panel never affects the launch.
# Inputs: $1 slot, $2 mode (loading|error), $3 text
_slot_notice() {
    local slot="$1" mode="$2" text="$3" area
    type player_notice_show >/dev/null 2>&1 || return 0
    if player_notice_is_open "$slot"; then
        player_notice_set "$slot" "$mode" "$text" || true
        return 0
    fi
    area=$(_slot_notice_area "$slot") || return 0
    # shellcheck disable=SC2086  # area is "x y w h", split on purpose
    player_notice_show "$slot" "$mode" "$text" $area || true
}

# spawn_instance: Spawn a Minecraft instance in the given slot.
# Inputs:
#   $1 — slot (1-4)
#   $2 — event_node (e.g. /dev/input/event4), may be empty
#   $3 — js_node (e.g. /dev/input/js1), may be empty
#   $4+ — pairs of (mask_event, mask_js) for other controllers to mask
#   Globals: MCSS_LAUNCHER_ROOT, MCSS_INSTANCE_PREFIX, MCSS_WINDOW_TITLE_PREFIX,
#     MCSS_GEOM_DIR, LOG (read); SPLITSCREEN_MOCK_SPAWN (test override)
# Outputs:
#   return — 0 on launch (or successful mock/pre-reserved path), 1 on bwrap
#     missing/failure, 2 if the slot is already active with a running bwrap
#   side effects — updates state JSON (active/pid/bwrap_pid/wid), spawns
#     bwrap+JVM (or a direct launch in handheld mode), applies window layout,
#     stderr `[spawn_instance]` prefix
spawn_instance() {
    local slot="${1:-}"
    local event_node="${2:-}"
    local js_node="${3:-}"
    # Args 4+: pairs of (event_node, js_node) for other controllers to mask in bwrap
    local -a mask_controllers=()
    if [[ $# -gt 3 ]]; then
        mask_controllers=("${@:4}")
    fi

    if [[ -z "$slot" ]]; then
        echo "[spawn_instance] ERROR: slot is required" >&2
        return 1
    fi
    # event_node/js_node may be empty for a controller-LESS single instance — e.g.
    # P1 on the Deck's built-in controls (orchestrator single-player entry) or the
    # test-8 position sweep. In that case the bwrap sandbox simply doesn't bind/mask
    # a dedicated controller (no isolation), which is fine when only one instance runs.
    if [[ -z "$event_node" || -z "$js_node" ]]; then
        echo "[spawn_instance] slot $slot: no controller node(s) — launching without controller isolation" >&2
    fi

    local bwrap_cmd
    bwrap_cmd=$(_get_bwrap_cmd)

    # Check bwrap availability
    if ! command -v "$bwrap_cmd" >/dev/null 2>&1; then
        echo "[spawn_instance] ERROR: $bwrap_cmd (bubblewrap) is required but not found. Cannot sandbox instance." >&2
        return 1
    fi

    # Check if slot is already active with a running instance
    if slot_is_active "$slot"; then
        local existing_bwrap
        existing_bwrap=$(get_bwrap_pid "$slot")
        if [[ -n "$existing_bwrap" ]]; then
            echo "[spawn_instance] ERROR: slot $slot is already active (bwrap_pid=$existing_bwrap)" >&2
            return 2
        fi
        # Slot was pre-reserved (active but no bwrap_pid) — continue
        echo "[spawn_instance] Slot $slot pre-reserved, proceeding with launch" >&2
    fi

    echo "[spawn_instance] Launching instance for slot $slot ($event_node, $js_node)" >&2

    # ── Mock mode ─────────────────────────────────────────────────────────────
    # When SPLITSCREEN_MOCK_SPAWN=1, replace bwrap+PolyMC with a sleep stub.
    # Exercises the orchestrator's FIFO dispatch and state machine without any
    # hardware (no controllers, no real game).  teardown_instance works unchanged
    # because it just kills the stub PID.
    if [[ "${SPLITSCREEN_MOCK_SPAWN:-}" == "1" ]]; then
        sleep 86400 &
        local stub_pid=$!
        update_slot_state "$slot" \
            "{\"active\": true, \"event_node\": \"${event_node}\", \"js_node\": \"${js_node}\", \"pid\": ${stub_pid}, \"bwrap_pid\": ${stub_pid}, \"wid\": null}"
        echo "[spawn_instance] MOCK: slot $slot active (stub_pid=$stub_pid)" >&2
        return 0
    fi

    # (Removed splitscreen.properties writing 2026-06-23 — the Splitscreen mod that read
    # it is gone; KWin does the tiling now.)

    # 2. Clear selected_controllers.json
    local launcher_dir
    launcher_dir="$MCSS_LAUNCHER_ROOT"
    rm -f "${launcher_dir}/instances/${MCSS_INSTANCE_PREFIX}${slot}/.minecraft/config/controllable/selected_controllers.json"

    # 2.3 Controlify: accept controller input while this window is unfocused,
    # and skip the bypass notice an unfocused player can't dismiss (#95, #282).
    # Re-asserted on every spawn because Controlify rewrites its config on exit;
    # it reads the file at its own startup, which is after this write.
    if type controlify_enforce_input >/dev/null 2>&1; then
        controlify_enforce_input "${launcher_dir}/instances/${MCSS_INSTANCE_PREFIX}${slot}/.minecraft" \
            || echo "[spawn_instance] WARNING: Controlify settings not confirmed for slot $slot; continuing" >&2
    else
        echo "[spawn_instance] WARNING: controlify_config.sh not loaded; Controlify settings not checked" >&2
    fi

    # 2.5 Set window title via instance.cfg JvmArgs (merged with the installer's
    # GC flags — see _set_jvm_window_title)
    local cfg_path="${launcher_dir}/instances/${MCSS_INSTANCE_PREFIX}${slot}/instance.cfg"
    if [[ -f "$cfg_path" ]]; then
        _set_jvm_window_title "$cfg_path" "$slot"
        echo "[spawn_instance] Set window title ${MCSS_WINDOW_TITLE_PREFIX}${slot} via instance.cfg (GC flags preserved)" >&2
    fi

    # 2.6 Cap maxFps to the host display refresh (#70). MCSS_MAX_REFRESH_HZ was
    # sampled in the HOST context before nesting and carried across the re-exec
    # (mcss_exec_env_string) — do NOT re-probe here (the nested XWayland reports a
    # synthetic 60Hz). Idempotent every launch: rewrite the existing `maxFps:`
    # line, or append it if a preserved user options.txt lacks the key. The two
    # guards (switch on + numeric value) mean a failed/empty detection leaves the
    # file untouched. Keep `maxFps:` at column 0 — the benchmark RUNBOOK's
    # `s/^maxFps:.*/` sed anchor depends on it.
    if [[ "${MCSS_CAP_FPS_TO_REFRESH:-1}" != "0" && "${MCSS_MAX_REFRESH_HZ:-}" =~ ^[0-9]+$ ]]; then
        local options_txt="${launcher_dir}/instances/${MCSS_INSTANCE_PREFIX}${slot}/.minecraft/options.txt"
        if [[ -f "$options_txt" ]]; then
            if grep -q '^maxFps:' "$options_txt" 2>/dev/null; then
                sed -i "s/^maxFps:.*/maxFps:${MCSS_MAX_REFRESH_HZ}/" "$options_txt"
            else
                printf 'maxFps:%s\n' "$MCSS_MAX_REFRESH_HZ" >> "$options_txt"
            fi
            echo "[spawn_instance] Capped maxFps=${MCSS_MAX_REFRESH_HZ} for slot $slot (host display refresh)" >&2
        fi
    fi

    # 3. Build the launch command string.
    #    HANDHELD (no js bound — single player on the Deck's built-in): launch WITHOUT bwrap,
    #    full system access. Nothing to isolate (one player), and a sandbox gives the
    #    built-in's Steam virtual no /dev/input node to open → Controlify finds no controller.
    #    DOCKED (a real pad's js bound): keep the bwrap sandbox for per-instance isolation.
    # #38 PR-b: choose the BIND target. With the controller proxy enabled, bind
    # the slot's persistent virtual node (fed by evsieve from the physical pad)
    # so a reconnect that churns the physical node never breaks the bind; the
    # physical event_node/js_node still go to state below (CONTROLLER_REMOVE
    # matches them). Flag off → bind_event/bind_js ARE the physical nodes, so
    # this path is byte-identical to before. Handheld (no js) is untouched.
    local bind_event="$event_node" bind_js="$js_node"
    if [[ "${MCSS_CONTROLLER_PROXY:-0}" == "1" && -n "$js_node" ]]; then
        read -r bind_event bind_js <<< "$(_maybe_proxy_swap "$slot" "$event_node" "$js_node")"
    fi

    local bwrap_command
    if [[ -z "$js_node" ]]; then
        bwrap_command=$(_build_direct_command "$slot")
        echo "[spawn_instance] Slot $slot: handheld direct launch (no sandbox, full access)" >&2
    elif [[ ${#mask_controllers[@]} -gt 0 ]]; then
        bwrap_command=$(_build_bwrap_command "$slot" "$bind_event" "$bind_js" "${mask_controllers[@]}")
    else
        bwrap_command=$(_build_bwrap_command "$slot" "$bind_event" "$bind_js")
    fi

    # 4. Mark slot as active in state file (preliminary, bwrap_pid filled after launch)
    #    #219: wid/window_pid are nulled too, so a previous occupant's window is
    #    never evaluated (watchdog, layout) against this new incarnation.
    update_slot_state "$slot" "{\"active\": true, \"event_node\": \"${event_node}\", \"js_node\": \"${js_node}\", \"pid\": null, \"bwrap_pid\": null, \"wid\": null, \"window_pid\": null}"

    # 4.5 #281: put a panel in this player's screen area while the game starts,
    # or say why it can't. The account check catches the 2026-12-19 Deck case:
    # accounts named P1-P4 from an old install, so PolyMC sat at "launching"
    # forever with nothing on screen. Still launch either way (fail open: a wrong
    # check must never stop a player who would have started).
    local account_name="${MCSS_ACCOUNT_PREFIX}${slot}" account_rc=0 notice_failed=0
    _polymc_account_present "$account_name" || account_rc=$?
    local account_msg="Player ${slot} can't start"$'\n'"No PolyMC account named ${account_name}."$'\n'"Re-run the installer to fix the accounts."
    if (( account_rc == 1 )); then
        echo "[spawn_instance] WARNING: no PolyMC account named ${account_name}; PolyMC will not start this player" >&2
        _slot_notice "$slot" error "$account_msg"
        notice_failed=1
    else
        _slot_notice "$slot" loading "Player ${slot}"$'\n'"loading Minecraft…"
    fi

    # 5. Spawn the instance in its OWN process group via setsid.
    #    Previously `eval "$bwrap_command" &; bwrap_pid=$!` captured the PID of a
    #    transient subshell wrapper, NOT the real bwrap process (off by ~2). That
    #    made the watchdog fire spurious SLOT_DIED (it saw the wrapper exit) and
    #    made teardown SIGTERM the wrong PID, leaking the whole bwrap→PolyMC→java
    #    tree. setsid makes bwrap the session/group leader so $! is the real
    #    group-leader PID; teardown signals the negative PID to kill the group.
    #
    #    Remove any stale PolyMC SingleApplication socket left over from a prior
    #    SIGKILL — if the socket exists but nothing is listening, Qt's SingleApplication
    #    tries to forward to the dead peer, fails silently, and exits without launching.
    rm -f /tmp/qtsingleapp-* 2>/dev/null || true
    # Redirect bwrap stdout/stderr directly to the debug log (bypassing any pipe
    # the caller may have put around spawn_instance). Without this, bwrap and all
    # its Minecraft descendants inherit the pipe's write-end and keep it open until
    # the game exits — which blocks the orchestrator's sed pipe and prevents it from
    # reading FIFO events (e.g. SLOT_DIED) until after Minecraft is already dead.
    setsid bash -c "$bwrap_command" </dev/null >>"${LOG:-/tmp/splitscreen-bwrap-${slot}.log}" 2>&1 &
    local bwrap_pid=$!

    update_slot_state "$slot" "{\"bwrap_pid\": ${bwrap_pid}}"
    echo "[spawn_instance] bwrap PID: $bwrap_pid" >&2

    # N11: liveness check right after launch. Without this, a bwrap that fails/exits
    # instantly (bad bwrap args, missing binary, immediate sandbox rejection) still
    # burns the FULL INSTANCE_LIFECYCLE_POLL_TIMEOUT_S (60s) java poll below before
    # anything notices — a short grace then kill -0 fails fast instead.
    sleep 0.3
    if ! kill -0 "$bwrap_pid" 2>/dev/null; then
        echo "[spawn_instance] ERROR: bwrap PID $bwrap_pid died immediately after launch — aborting (skipping the ${INSTANCE_LIFECYCLE_POLL_TIMEOUT_S}s java poll)" >&2
        (( notice_failed == 1 )) || _slot_notice "$slot" error "Player ${slot} didn't start"$'\n'"The game process exited right away."$'\n'"See the log for details."
        return 1
    fi

    # 6. Poll for Java process
    local java_pid
    java_pid=$(_poll_for_java "$slot" || true)
    if [[ -n "$java_pid" ]]; then
        update_slot_state "$slot" "{\"pid\": ${java_pid}}"
        echo "[spawn_instance] Java PID: $java_pid" >&2
    elif (( account_rc == 1 )); then
        _slot_notice "$slot" error "$account_msg"
    else
        _slot_notice "$slot" error "Player ${slot} didn't start"$'\n'"Minecraft did not launch within ${INSTANCE_LIFECYCLE_POLL_TIMEOUT_S} s."$'\n'"See the log for details."
        notice_failed=1
    fi

    # 7. Wait for window to appear and store its WID in state
    # #277: clear any window_pid left from an earlier instance in this slot, so
    # only a match from THIS poll can steer the KWin placement path.
    update_slot_state "$slot" '{"window_pid": null}' || true
    local window_id window_found=0
    if window_id=$(_poll_for_window "$slot"); then window_found=1; else window_id=""; fi

    # 7.0 #281: the panel must be gone before this player's window is placed
    # (it is drawn above everything). If no window turned up but Minecraft is
    # still running, its window may well be on screen where we can't see it, so
    # close the panel rather than cover a live game with an error (fail open).
    if type player_notice_close >/dev/null 2>&1; then
        if (( window_found == 1 )) || { [[ -n "$java_pid" ]] && kill -0 "$java_pid" 2>/dev/null; }; then
            player_notice_close "$slot"
        elif (( notice_failed == 0 )); then
            _slot_notice "$slot" error "Player ${slot} didn't start"$'\n'"Minecraft closed while loading."$'\n'"See the log for details."
        fi
    fi

    if [[ -n "$window_id" ]]; then
        update_slot_state "$slot" "{\"wid\": ${window_id}}"
        echo "[spawn_instance] Stored WID $window_id for slot $slot" >&2

        # 7.1 Title-keeper (belt-and-suspenders): _poll_for_window already restored the
        # SplitscreenP<slot> name once on match, but the game can flash its own caption
        # ("Minecraft* <ver>") slightly later during title-screen init. Re-assert our
        # name a few times in the background so the label sticks. Backgrounded + bounded
        # so it never blocks spawn_instance and self-exits (no reaping needed).
        if type dex_set_name >/dev/null 2>&1; then
            (
                _k=0
                while (( _k < INSTANCE_LIFECYCLE_TITLE_REASSERT_COUNT )); do
                    dex_set_name "$window_id" "${MCSS_WINDOW_TITLE_PREFIX}${slot}" 2>/dev/null || true
                    sleep "$INSTANCE_LIFECYCLE_TITLE_REASSERT_INTERVAL_S"
                    _k=$(( _k + 1 ))
                done
            ) &
        fi
    fi

    # 7.5 Strip the title bar via _MOTIF_WM_HINTS (the standard X way, set on the WID by
    # dex). KWin honours the property change in its event loop — NO synchronous frame
    # recreate — so this does NOT hang spawn_instance the way the KWin-scripting noBorder
    # did. Done before layout so the (borderless) frame == client when we position it.
    if [[ -n "$window_id" ]] && type dex_set_decorations >/dev/null 2>&1; then
        dex_set_decorations "$window_id" 0 2>/dev/null || true
    fi
    # 7.6 #277: a native Wayland window has no _MOTIF_WM_HINTS; strip its title
    # bar through KWin instead, once, before the first placement.
    _strip_wayland_decorations "$slot" "$window_id"

    # 8. Apply layout with all currently active slots
    local updated_active
    updated_active=$(get_active_slots)

    # Apply the layout for all currently-active slots.
    sync_apply_layout "$updated_active" "" ""

    # 9. Map-keeper (Fix #57, UNTESTED 2026-07-05): apply_layout maps the window when it
    # positions it, but Minecraft/GLFW can unmap→(fail to remap) when it finalizes its
    # GL/fullscreen window much LATER — leaving a black screen with audio (the first
    # on-Deck handheld symptom; a manual `xdotool windowmap` late in load fixed it and
    # stuck). Re-show the window whenever the game leaves it unmapped, over its startup.
    # Backgrounded + bounded so it never blocks spawn_instance and self-exits; stops early
    # once the window is gone (teardown/crash). Runs AFTER positioning so it only guards
    # the post-placement life of the window, not the override_redirect cycle itself.
    if [[ -n "$window_id" ]] && type dex_is_viewable >/dev/null 2>&1 && type dex_map_raise >/dev/null 2>&1; then
        (
            _m=0
            while (( _m < INSTANCE_LIFECYCLE_MAP_KEEP_COUNT )); do
                _vis=$(dex_is_viewable "$window_id" 2>/dev/null || echo gone)
                [[ "$_vis" == "gone" ]] && break
                if [[ "$_vis" == "unmapped" ]]; then
                    dex_map_raise "$window_id" 2>/dev/null || true
                    echo "[spawn_instance] map-keeper: re-mapped unmapped window $window_id (slot $slot)" >&2
                fi
                sleep "$INSTANCE_LIFECYCLE_MAP_KEEP_INTERVAL_S"
                _m=$(( _m + 1 ))
            done
        ) &
    fi
}

# teardown_instance: Tear down the instance in the given slot.
# Inputs:
#   $1 — slot
#   Globals: MCSS_GEOM_DIR (read)
# Outputs:
#   return — 0 (no-op if the slot wasn't active, or after teardown completes)
#   side effects — SIGTERM then SIGKILL to the bwrap process group (and the
#     tracked java_pid as a fallback), marks the slot inactive in state JSON,
#     clears the slot's cached geom file, stderr `[teardown_instance]` prefix
teardown_instance() {
    local slot="$1"

    # Fix #172/#174: the IDEMPOTENT cleanups run BEFORE the active-slot guard.
    #
    # The guard below is correct about processes — an inactive slot has none to
    # kill — but it was also skipping two cleanups that must happen regardless,
    # because by the time a session ends the slot is USUALLY already inactive:
    # the SLOT_DIED handler marks it so before cleanup() calls this. Measured
    # on-Deck 2026-07-31, a normal quit logged only "Slot 1 is not active,
    # nothing to tear down" and left both behind.
    #
    #   - the per-slot geom cache: a stale entry mispositions the NEXT session
    #     (#172 — X11 recycles window ids, so the cache's WID key matches a
    #     different window instance and apply_layout skips repositioning,
    #     leaving Minecraft at its default 854x480)
    #   - the controller proxy: #174's stop belongs here too, or it only ever
    #     runs in the rarer still-active case
    #
    # Both are no-ops when there is nothing to clean, so running them
    # unconditionally is free (PRINCIPLES #5 — idempotent, degrade safely).
    if type proxy_stop_slot >/dev/null 2>&1; then
        proxy_stop_slot "$slot" 2>/dev/null || true
    fi
    rm -f "${MCSS_GEOM_DIR:-/tmp/mcss-geom}/slot${slot}" 2>/dev/null || true
    # #281: a slot's panel never outlives the slot.
    if type player_notice_close >/dev/null 2>&1; then
        player_notice_close "$slot" 2>/dev/null || true
    fi

    local bwrap_pid
    bwrap_pid=$(get_bwrap_pid "$slot")
    local java_pid
    java_pid=$(get_java_pid "$slot")
    local wid
    wid=$(get_window_id "$slot")

    # #219: the guard is about what the slot still TRACKS, not the `active`
    # flag. slot_free writes active:false and nulls identity only, so a freed
    # slot can still carry a live bwrap_pid/pid and a stale wid. Skip only when
    # nothing is tracked; otherwise kill and run the full reset write below
    # (PRINCIPLES #5).
    if ! slot_is_active "$slot" && [[ -z "$bwrap_pid" && -z "$java_pid" && -z "$wid" ]]; then
        echo "[teardown_instance] Slot $slot is not active and tracks no process or window, nothing to tear down" >&2
        return 0
    fi

    echo "[teardown_instance] Tearing down slot $slot (bwrap_pid=${bwrap_pid:-none} pid=${java_pid:-none} wid=${wid:-none})" >&2

    # bwrap_pid is the process-group leader (see spawn_instance / setsid), so the
    # whole bwrap→PolyMC→java tree shares PGID == bwrap_pid. Signalling the
    # NEGATIVE pid hits the entire group, which is the only reliable way to reap
    # the tree (PolyMC's AppImage extract-and-run forks intermediate processes
    # that a single-PID kill misses).
    # 1. Send SIGTERM to the whole group (fall back to single PID if group is gone)
    if [[ -n "$bwrap_pid" ]]; then
        kill -TERM "-${bwrap_pid}" 2>/dev/null || kill -TERM "$bwrap_pid" 2>/dev/null || true
    fi

    # 2. Wait up to TEARDOWN_GRACE_S for processes to exit
    local _i
    for (( _i = 0; _i < INSTANCE_LIFECYCLE_TEARDOWN_GRACE_S; _i++ )); do
        local still_alive=0
        if [[ -n "$bwrap_pid" ]] && kill -0 "$bwrap_pid" 2>/dev/null; then
            still_alive=1
        fi
        if [[ -n "$java_pid" ]] && kill -0 "$java_pid" 2>/dev/null; then
            still_alive=1
        fi
        if (( still_alive == 0 )); then
            break
        fi
        sleep 1
    done

    # 3. SIGKILL the whole group if anything is still alive, then mop up the
    #    individually-tracked PIDs as a belt-and-suspenders fallback.
    if [[ -n "$bwrap_pid" ]]; then
        if kill -0 "$bwrap_pid" 2>/dev/null || kill -0 "$java_pid" 2>/dev/null; then
            kill -KILL "-${bwrap_pid}" 2>/dev/null || kill -9 "$bwrap_pid" 2>/dev/null || true
        fi
    fi
    if [[ -n "$java_pid" ]] && kill -0 "$java_pid" 2>/dev/null; then
        kill -9 "$java_pid" 2>/dev/null || true
    fi

    # 4. Update state file: mark slot inactive (including WID so layout doesn't find a stale window)
    update_slot_state "$slot" "{\"active\": false, \"pid\": null, \"bwrap_pid\": null, \"event_node\": null, \"js_node\": null, \"wid\": null, \"window_pid\": null}"
    # (geom cache + proxy already cleared above, before the active-slot guard)

    # Layout reflow is the caller's responsibility (e.g. SLOT_DIED handler calls
    # _reflow_layout after teardown_instance returns). Calling sync_apply_layout
    # here would hang if the window is already dead (X11 BadWindow → no response).
}

# teardown_all_instances: Tear down every currently active slot.
teardown_all_instances() {
    echo "[teardown_all_instances] Tearing down all instances" >&2

    local active
    active=$(get_active_slots)

    local slot
    for slot in $active; do
        teardown_instance "$slot"
    done
}

# slot_is_active: Return 0 if the given slot has an active running instance,
# 1 otherwise.
# Inputs: $1 — slot
slot_is_active() {
    [[ "$(_get_slot_field "$1" active false)" == "true" ]]
}
