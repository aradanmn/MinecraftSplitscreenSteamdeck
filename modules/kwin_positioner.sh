#!/bin/bash
set -euo pipefail
# =============================================================================
# kwin_positioner.sh — position windows by working WITH KWin (Plasma 6)
# =============================================================================
# Replaces the override_redirect "wrestle the window away from KWin" approach,
# which only ever won for the first window (test 4, 2026-06-22: slots 2/3/4 kept
# KWin's ±1 decoration frame and were re-grabbed/re-placed by KWin every time —
# slot 2 never moved a single pixel). See [[windowing-solution-confirmed]] /
# TODO Issue A.
#
# Instead we drive KWin's OWN scripting API over D-Bus: load a one-shot JS that
# finds each target window by PID, clears any tile/maximize/fullscreen state (only
# when set), and sets frameGeometry to the exact cell. KWin is the one moving the
# window, so there is no race and nothing to re-grab. We deliberately do NOT toggle
# noBorder in the PER-REFLOW place path (it makes KWin recreate the frame → unmaps the
# client + clobbers geometry). Decoration is handled separately by kwin_set_noborder,
# called ONCE per window at spawn (before positioning).
#
# ONE-SHOT by design: we load → run → unload each call. We do NOT install a
# persistent windowAdded hook — the old persistent "Border Enforcer" KWin script
# caused the Game Mode memory-leak race (see MEMORY). Re-assert on each reflow.
#
# Requires: KWin 6.x (Plasma 6) reachable as org.kde.KWin on the session bus, and
# qdbus6 (or qdbus). In production the orchestrator runs INSIDE the nested Plasma
# session, so org.kde.KWin is already on its ambient bus. For external testing
# (SSH), _kwin_import_session_env pulls the nested session's bus from the running
# kwin_wayland's /proc/environ.
#
# Public API:
#   kwin_positioner_available            -> 0 if KWin scripting is reachable
#   kwin_place_windows "PID X Y W H" ... -> place each (pid -> cell) via frameGeometry
#   kwin_set_noborder <pid>              -> strip title bar/border once (at spawn)
#   kwin_window_owner_pids <pid>...      -> print which pids own a KWin-managed
#                                           window (Wayland or X11); 1 if none/unknown
#
# Globals CONSUMED: MCSS_HELPER_DIR (from runtime_context.sh's
#   mcss_resolve_paths — the 0700 dir generated placement/noborder scripts are
#   written to); DBUS_SESSION_BUS_ADDRESS, XDG_RUNTIME_DIR (imported from a
#   nested-session process by _kwin_import_session_env when the ambient bus
#   doesn't already reach org.kde.KWin).
#
# Inputs:  org.kde.KWin over D-Bus (via qdbus6/qdbus), /proc/<pid>/environ of
#          candidate kwin_wayland/plasma_session processes.
# Outputs: repositioned/re-decorated KWin-managed windows, generated one-shot
#          .js files under MCSS_HELPER_DIR (loaded, run, then deleted), stderr
#          `[kwin_positioner]` prefix.
#
# Version history (one line per version; details live in git; max 6 lines):
#   v1.6 2026-12-19  #277: kwin_set_noborder bounded + pid-checked (Wayland)
#   v1.5 2026-12-16  kwin_window_owner_pids: KWin-side window query (Wayland)
#   v1.4 2026-08-01  #98 item 1: set -euo pipefail (last runtime module without it)
#   v1.3 2026-07-09  #45: generated scripts move to $MCSS_HELPER_DIR (N6/N7)
#   v1.2 2026-07-01  v1.1 batch: env guard, nested-session teardown, audits
#   v1.0 2026-06-22  Initial extraction: KWin-scripting one-shot placement
# =============================================================================

# #45: generated-script dir (MCSS_HELPER_DIR) is runtime_context-owned; sourcing
# it here is idempotent and makes standalone sourcing (kwin-place-test) behave
# like the launcher prologue.
source "$(dirname "${BASH_SOURCE[0]}")/runtime_context.sh"

# kwin_window_owner_pids readback bound: 10 x 0.1 s = 1 s at most per query.
# Guarded like the other modules' constants (modules are re-sourceable).
if [[ -z "${_KWIN_POSITIONER_CONSTANTS_LOCKED:-}" ]]; then
    readonly KWIN_QUERY_READBACK_TRIES=10
    readonly KWIN_QUERY_READBACK_INTERVAL_S=0.1
    # #277: bound on each qdbus call kwin_set_noborder makes. An unbounded
    # noborder call hung spawn_instance in June 2026 (8431f30).
    readonly KWIN_NOBORDER_QDBUS_TIMEOUT_S=3
    _KWIN_POSITIONER_CONSTANTS_LOCKED=1   # process-local — NOT exported
fi

# kwin_qdbus: qdbus wrapper — prefer the Qt6 build (Plasma 6).
# Inputs: $@ — forwarded verbatim to qdbus6/qdbus
# Outputs:
#   stdout — whatever the underlying qdbus call prints
#   return — 127 if neither qdbus6 nor qdbus is on PATH
kwin_qdbus() {
    if command -v qdbus6 >/dev/null 2>&1; then qdbus6 "$@"
    elif command -v qdbus >/dev/null 2>&1; then qdbus "$@"
    else return 127; fi
}

# _kwin_qdbus_bounded: kwin_qdbus with a time limit (PRINCIPLES #6). timeout(1)
# signals only the qdbus child it started itself (PRINCIPLES #7).
# Inputs: $1 — seconds; $2... — forwarded to qdbus6/qdbus
# Outputs: as kwin_qdbus; return 124 when the limit was hit
_kwin_qdbus_bounded() {
    local limit_s="$1"; shift
    if command -v qdbus6 >/dev/null 2>&1; then timeout "$limit_s" qdbus6 "$@"
    elif command -v qdbus >/dev/null 2>&1; then timeout "$limit_s" qdbus "$@"
    else return 127; fi
}

# _kwin_import_session_env: Ensure org.kde.KWin is reachable. In-session this
# is a no-op (the ambient bus IS the nested Plasma session bus). Externally
# (test harness over SSH) we import DBUS_SESSION_BUS_ADDRESS + XDG_RUNTIME_DIR
# from a nested-session process so qdbus talks to the SAME bus KWin is on. We
# try every candidate process and VERIFY each address actually reaches
# org.kde.KWin before committing — the process tree is kwin_wayland_wrapper ->
# kwin_wayland and `pgrep -x` on the bare comm is flaky, so match cmdlines and
# probe.
# Outputs:
#   return — 0 once a working bus is confirmed (already reachable, or a
#     candidate's env verified and exported), 1 if none worked
#   side effects — exports DBUS_SESSION_BUS_ADDRESS (and XDG_RUNTIME_DIR when
#     found) on success
_kwin_import_session_env() {
    if kwin_qdbus org.kde.KWin >/dev/null 2>&1; then return 0; fi

    local p addr rtd
    for p in $(pgrep -af 'kwin_wayland|startplasma-wayland|plasma_session' 2>/dev/null | awk '{print $1}'); do
        [[ -r "/proc/$p/environ" ]] || continue
        addr=$(tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | sed -n 's/^DBUS_SESSION_BUS_ADDRESS=//p' | head -1)
        [[ -z "$addr" ]] && continue
        rtd=$(tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | sed -n 's/^XDG_RUNTIME_DIR=//p' | head -1)
        if DBUS_SESSION_BUS_ADDRESS="$addr" XDG_RUNTIME_DIR="${rtd:-${XDG_RUNTIME_DIR:-}}" \
               kwin_qdbus org.kde.KWin >/dev/null 2>&1; then
            export DBUS_SESSION_BUS_ADDRESS="$addr"
            [[ -n "$rtd" ]] && export XDG_RUNTIME_DIR="$rtd"
            return 0
        fi
    done
    return 1
}

# kwin_positioner_available: Check that a qdbus binary exists AND that KWin
# scripting is actually reachable on the (possibly imported) session bus.
# Outputs: return — 0 if reachable, 1 otherwise
kwin_positioner_available() {
    command -v qdbus6 >/dev/null 2>&1 || command -v qdbus >/dev/null 2>&1 || return 1
    _kwin_import_session_env
}

# kwin_place_windows: Generate a one-shot KWin script that places each
# matched window and prints a per-target report (placed / NOMATCH) to the
# KWin journal. Geometry is verified separately (by the caller, e.g.
# window_manager.sh's _verify_window_geometry).
# Inputs:
#   $@ — one or more "PID X Y W H" strings (space-separated integers; a
#     malformed spec is skipped with a stderr WARNING, not fatal)
#   Globals: MCSS_HELPER_DIR (read, via mcss_resolve_paths)
# Outputs:
#   return — 0 if the script loaded+ran (or there was nothing to place), 1 if
#     KWin is unreachable or loadScript failed
#   side effects — writes+deletes a generated .js file under MCSS_HELPER_DIR,
#     stderr `[kwin_positioner]` prefix
kwin_place_windows() {
    if ! _kwin_import_session_env; then
        echo "[kwin_positioner] ERROR: org.kde.KWin not reachable (Plasma 6 session up?)" >&2
        return 1
    fi
    if [[ $# -eq 0 ]]; then return 0; fi

    # Build the targets JS array literal: [{pid:N,x:..,y:..,w:..,h:..}, ...]
    local targets_js="[" spec pid x y w h
    for spec in "$@"; do
        read -r pid x y w h <<< "$spec"
        # H7: validate every field is an integer before interpolating into the JS
        # literal. A blank/garbage field would otherwise emit e.g. `pid:abc` — a bare
        # identifier that throws or silently matches nothing inside the KWin script.
        if ! [[ "$pid" =~ ^[0-9]+$ && "$x" =~ ^-?[0-9]+$ && "$y" =~ ^-?[0-9]+$ \
                && "$w" =~ ^[0-9]+$ && "$h" =~ ^[0-9]+$ ]]; then
            echo "[kwin_positioner] WARNING: skipping malformed target spec '$spec'" >&2
            continue
        fi
        targets_js+="{pid:${pid},x:${x},y:${y},w:${w},h:${h}},"
    done
    targets_js="${targets_js%,}]"
    [[ "$targets_js" == "[]" ]] && return 0

    # Unique plugin name + temp file per invocation (loadScript won't reload a
    # name that's already loaded; unique avoids that and accumulation).
    # L5/#27: mktemp instead of a predictable `mcss_place_$$_$RANDOM.js` name — a
    # predictable path in a world-writable /tmp + a plain `cat >` (which follows
    # symlinks, no O_EXCL) is a local symlink/TOCTOU footgun, and whatever ends up at
    # that path gets EXECUTED as KWin JS. mktemp creates the file atomically (0600),
    # closing that window; low severity on a single-user Deck but cheap to fix.
    local name jsfile
    # #45/N7: KWin EXECUTES this generated script — it must live in the 0700
    # helper dir, not world-writable /tmp. Resolve idempotently: this module is
    # exercised standalone (tests/kwin-place-test.sh) without the prologue.
    mcss_resolve_paths
    jsfile=$(mktemp "$MCSS_HELPER_DIR/mcss_place_XXXXXX.js") || { echo "[kwin_positioner] ERROR: mktemp failed for placement script" >&2; return 1; }
    name="$(basename "$jsfile" .js)"

    cat > "$jsfile" <<KWINJS
(function () {
    var targets = ${targets_js};
    var wins = (typeof workspace.windowList === "function")
             ? workspace.windowList() : workspace.clientList();
    var report = [];
    for (var t = 0; t < targets.length; t++) {
        var tgt = targets[t];
        var placed = 0;
        // N10: PID alone can match more than one top-level window for the same process
        // (a splash/launcher window sharing the game's PID) — collect ALL pid-matching
        // candidates first, then prefer the one whose resourceClass/resourceName looks
        // like the actual Minecraft window over a launcher/splash window, instead of
        // blindly acting on whichever the pid loop finds first.
        var candidates = [];
        for (var i = 0; i < wins.length; i++) {
            var cw = wins[i];
            if (!cw || cw.pid !== tgt.pid) continue;
            if (cw.specialWindow || cw.desktopWindow || cw.dock) continue;
            candidates.push(cw);
        }
        if (candidates.length > 1) {
            var mcMatch = candidates.filter(function (cw) {
                var rc = ((cw.resourceClass || "") + " " + (cw.resourceName || "")).toLowerCase();
                return rc.indexOf("minecraft") !== -1;
            });
            if (mcMatch.length === 1) {
                candidates = mcMatch;
            } else {
                print("[kwin_positioner] WARNING: pid=" + tgt.pid + " matched " + candidates.length +
                      " windows and resourceClass did not disambiguate (" + mcMatch.length +
                      " candidates) — using the first: [" + candidates[0].caption + "]");
                candidates = [candidates[0]];
            }
        }
        for (var ci = 0; ci < candidates.length; ci++) {
            var w = candidates[ci];
            // Clear any state that would override geometry — but ONLY when actually
            // set, so we never trigger a no-op state change. Crucially we do NOT
            // toggle w.noBorder: setting it makes KWin destroy+recreate the window
            // frame, which unmaps the client and clobbers the geometry we set in the
            // same pass (the unmap / not-sticking bug). Decoration is handled once via
            // a window rule if needed; the inherent ~1px border is tolerated.
            try { if (w.tile) w.tile = null; } catch (e) {}
            try { if (typeof w.setMaximize === "function" && w.maximizeMode !== 0) w.setMaximize(false, false); } catch (e) {}
            try { if (w.fullScreen) w.fullScreen = false; } catch (e) {}
            var g = Object.assign({}, w.frameGeometry);
            g.x = tgt.x; g.y = tgt.y; g.width = tgt.w; g.height = tgt.h;
            w.frameGeometry = g;
            // NO in-script repaint trigger here (2026-06-27). We tried three and all failed:
            //   - raise: racy (helped at 3 windows, not 4),
            //   - resize-jiggle: coalesces to the final size, no real resize,
            //   - minimize-toggle: BACKFIRED — black-screened even a NON-occluded window and
            //     contributed to a gamescope reset (same-pass minimize→restore leaves the
            //     window restored-but-unpainted).
            // The managed frameGeometry path does not repaint an occluded surface. The proven
            // repaint is the override_redirect unmap/remap cycle (Path A), or preventing the
            // 0,0 occlusion in the first place — to be done deliberately, not as an in-pass
            // hack. See docs/RESEARCH-WINDOWING-GAMESCOPE-2026-06-27.md.
            placed++;
            report.push("placed pid=" + tgt.pid + " -> " + tgt.x + "," + tgt.y +
                        " " + tgt.w + "x" + tgt.h + " [" + w.caption + "]");
        }
        if (placed === 0) report.push("NOMATCH pid=" + tgt.pid);
    }
    print("[kwin_positioner] " + report.join(" | "));
})();
KWINJS

    local id
    # H8: do NOT strip non-digits with `tr -dc '0-9'` — that turns an error reply like
    # "ERROR: 123" into the bogus script id "123". Capture raw, then require the whole
    # trimmed string to be a plain integer.
    id=$(kwin_qdbus org.kde.KWin /Scripting org.kde.kwin.Scripting.loadScript "$jsfile" "$name" 2>/dev/null)
    id="${id//[$'\t\r\n ']/}"
    if ! [[ "$id" =~ ^[0-9]+$ ]]; then
        echo "[kwin_positioner] ERROR: loadScript returned no valid id (got '${id}')" >&2
        rm -f "$jsfile"
        return 1
    fi

    # Plasma 6 script object path is /Scripting/Script<id>; fall back to /<id>.
    if ! kwin_qdbus org.kde.KWin "/Scripting/Script${id}" org.kde.kwin.Script.run >/dev/null 2>&1; then
        kwin_qdbus org.kde.KWin "/${id}" org.kde.kwin.Script.run >/dev/null 2>&1
    fi
    # Let run() apply the geometry before we unload (unload can abort a live run).
    sleep 0.2
    kwin_qdbus org.kde.KWin /Scripting org.kde.kwin.Scripting.unloadScript "$name" >/dev/null 2>&1
    rm -f "$jsfile"
    return 0
}

# kwin_set_noborder: strip the title bar/border from window(s) owned by <pid>
# via KWin scripting (w.noBorder = true), ONCE. #277: used ONLY for native
# Wayland windows (no X11 WID, so no _MOTIF_WM_HINTS); X11 windows keep
# dex_set_decorations. Every qdbus call is bounded (KWIN_NOBORDER_QDBUS_TIMEOUT_S). Setting noBorder makes KWin recreate the
# decoration (a brief reparent), so call this exactly once when the window first appears —
# NOT per reflow (repeated recreates unmap/clobber geometry). Replaces the at-map "No
# titlebar and frame" window rule, which is unreliable because Minecraft sets its caption/
# WM_CLASS only AFTER mapping, so the rule has nothing to match at evaluation time.
# Inputs:
#   $1 — pid
#   Globals: MCSS_HELPER_DIR (read, via mcss_resolve_paths)
# Outputs:
#   return — 0 on success, 1 if pid is not an integer, KWin is unreachable,
#     loadScript failed or timed out
#   side effects — writes+deletes a generated .js file under MCSS_HELPER_DIR
kwin_set_noborder() {
    local pid="${1:-}"
    # E5 (2026-09-28 review): pid is interpolated into KWin JS — integers only.
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    if ! _kwin_import_session_env; then
        echo "[kwin_positioner] ERROR: org.kde.KWin not reachable (noborder)" >&2
        return 1
    fi
    # L5/#27: mktemp instead of a predictable name — see kwin_place_windows for why.
    local name jsfile
    mcss_resolve_paths   # #45/N7: same rationale as kwin_place_windows
    jsfile=$(mktemp "$MCSS_HELPER_DIR/mcss_noborder_XXXXXX.js") || { echo "[kwin_positioner] ERROR: mktemp failed for noborder script" >&2; return 1; }
    name="$(basename "$jsfile" .js)"
    cat > "$jsfile" <<KWINJS
(function () {
    var wins = (typeof workspace.windowList === "function") ? workspace.windowList() : workspace.clientList();
    var n = 0;
    for (var i = 0; i < wins.length; i++) {
        var w = wins[i];
        if (!w || w.pid !== ${pid}) continue;
        if (w.specialWindow || w.desktopWindow || w.dock) continue;
        try { w.noBorder = true; n++; } catch (e) {}
    }
    print("[kwin_noborder] pid=${pid} set noBorder on " + n + " window(s)");
})();
KWINJS
    local id
    # H8: do NOT strip non-digits with `tr -dc '0-9'` — that turns an error reply like
    # "ERROR: 123" into the bogus script id "123". Capture raw, then require the whole
    # trimmed string to be a plain integer.
    id=$(_kwin_qdbus_bounded "$KWIN_NOBORDER_QDBUS_TIMEOUT_S" org.kde.KWin /Scripting org.kde.kwin.Scripting.loadScript "$jsfile" "$name" 2>/dev/null) || id=""
    id="${id//[$'\t\r\n ']/}"
    if ! [[ "$id" =~ ^[0-9]+$ ]]; then
        echo "[kwin_positioner] ERROR: loadScript returned no valid id (got '${id}')" >&2
        # A timed-out load may still land in KWin later: unload by name too.
        _kwin_qdbus_bounded "$KWIN_NOBORDER_QDBUS_TIMEOUT_S" org.kde.KWin /Scripting org.kde.kwin.Scripting.unloadScript "$name" >/dev/null 2>&1 || true
        rm -f "$jsfile"
        return 1
    fi

    local rc=0
    _kwin_qdbus_bounded "$KWIN_NOBORDER_QDBUS_TIMEOUT_S" org.kde.KWin "/Scripting/Script${id}" org.kde.kwin.Script.run >/dev/null 2>&1 \
        || _kwin_qdbus_bounded "$KWIN_NOBORDER_QDBUS_TIMEOUT_S" org.kde.KWin "/${id}" org.kde.kwin.Script.run >/dev/null 2>&1 \
        || rc=1
    sleep 0.2
    _kwin_qdbus_bounded "$KWIN_NOBORDER_QDBUS_TIMEOUT_S" org.kde.KWin /Scripting org.kde.kwin.Scripting.unloadScript "$name" >/dev/null 2>&1 || true
    rm -f "$jsfile"
    (( rc == 0 ))
}

# kwin_window_owner_pids: Ask KWin which of the given PIDs own a normal managed
# window. A Query (no side effect on any window): it is how the launcher sees a
# NATIVE Wayland game window, which dex/X11 cannot (GLFW 3.4, shipped with LWJGL
# 3.4.x, opens Wayland windows whenever WAYLAND_DISPLAY is set). KWin manages
# X11 and Wayland windows alike, so a match says "the window exists", not which
# protocol it speaks.
# KWin scripts cannot return a value over D-Bus, so the one-shot script print()s
# one line tagged with its unique plugin name and we read that line back from
# the journal (KWin's print() lands there as SYSLOG_IDENTIFIER=kwin_wayland).
# Fail open (PRINCIPLES #5): KWin unreachable, loadScript failure or no
# readback line → return 1 ("don't know"), never a guess.
# Inputs:
#   $@ — candidate PIDs (non-integers are skipped)
#   Globals: MCSS_HELPER_DIR (read, via mcss_resolve_paths)
# Outputs:
#   stdout — the subset of the given PIDs that own a window, one per line
#   return — 0 if at least one matched, 1 otherwise (including "unknown")
#   side effects — writes+deletes a generated .js file under MCSS_HELPER_DIR
kwin_window_owner_pids() {
    local pids_js="" p
    for p in "$@"; do
        [[ "$p" =~ ^[0-9]+$ ]] && pids_js+="${p},"
    done
    [[ -z "$pids_js" ]] && return 1
    pids_js="[${pids_js%,}]"
    _kwin_import_session_env || return 1

    local name jsfile
    mcss_resolve_paths   # #45/N7: same rationale as kwin_place_windows
    jsfile=$(mktemp "$MCSS_HELPER_DIR/mcss_query_XXXXXX.js") || return 1
    name="$(basename "$jsfile" .js)"
    cat > "$jsfile" <<KWINJS
(function () {
    var want = ${pids_js};
    var wins = (typeof workspace.windowList === "function") ? workspace.windowList() : workspace.clientList();
    var found = [];
    for (var i = 0; i < wins.length; i++) {
        var w = wins[i];
        if (!w || want.indexOf(w.pid) === -1) continue;
        if (w.specialWindow || w.desktopWindow || w.dock) continue;
        if (found.indexOf(w.pid) === -1) found.push(w.pid);
    }
    print("[kwin_query] ${name} pids=" + found.join(","));
})();
KWINJS
    local since id
    since=$(( $(date +%s) - 1 ))
    id=$(kwin_qdbus org.kde.KWin /Scripting org.kde.kwin.Scripting.loadScript "$jsfile" "$name" 2>/dev/null)
    id="${id//[$'\t\r\n ']/}"
    if ! [[ "$id" =~ ^[0-9]+$ ]]; then
        rm -f "$jsfile"
        return 1
    fi
    kwin_qdbus org.kde.KWin "/Scripting/Script${id}" org.kde.kwin.Script.run >/dev/null 2>&1 \
        || kwin_qdbus org.kde.KWin "/${id}" org.kde.kwin.Script.run >/dev/null 2>&1
    sleep 0.2
    kwin_qdbus org.kde.KWin /Scripting org.kde.kwin.Scripting.unloadScript "$name" >/dev/null 2>&1
    rm -f "$jsfile"

    # Bounded readback (PRINCIPLES #6): the journal can lag the print by a moment.
    local line="" tries
    for (( tries = 0; tries < KWIN_QUERY_READBACK_TRIES; tries++ )); do
        line=$(journalctl -q -o cat --since "@${since}" SYSLOG_IDENTIFIER=kwin_wayland 2>/dev/null \
                   | grep -F "[kwin_query] ${name} pids=" | tail -1 || true)
        [[ -n "$line" ]] && break
        sleep "$KWIN_QUERY_READBACK_INTERVAL_S"
    done
    [[ -z "$line" ]] && return 1
    local list="${line##*pids=}" out=0
    local -a matched=()
    IFS=',' read -r -a matched <<< "$list"
    for p in "${matched[@]}"; do
        [[ "$p" =~ ^[0-9]+$ ]] || continue
        echo "$p"
        out=1
    done
    (( out == 1 ))
}
