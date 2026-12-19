#!/bin/bash
# =============================================================================
# VERSION MANAGEMENT MODULE
# =============================================================================
# Minecraft and Fabric version selection and detection. Intelligent version
# selection filters candidate MC versions down to those where every required
# splitscreen mod (and any optional extra-required custom mod) is available.
#
# Public API:
#   get_supported_minecraft_versions() — stdout: supported MC versions,
#                                         newest first, one per line;
#                                         exit 1 if none found
#   check_mod_version_compatibility(mod_id, platform, mc_version, [strict])
#                                       — exit 0 if compatible, 1 if not
#   fallback_dependencies(mod_id, platform)
#                                       — stdout: space-separated dependency
#                                         mod IDs (may be empty)
#   get_minecraft_version()            — interactive; sets MC_VERSION; no
#                                         stdout contract (prompts on stdin)
#   get_fabric_version()               — sets FABRIC_VERSION; no stdout
#                                         contract (print_* progress only)
#   get_lwjgl_version()                — sets LWJGL_VERSION from PolyMC's
#                                         metadata; return 1 (with an error
#                                         naming the URL) if PolyMC lacks it
#   (Internal: _polymc_meta_versions, _polymc_installable_filter.)
#
# Globals PROVIDED (set here, read elsewhere):
#   MC_VERSION                — set by get_minecraft_version
#   FABRIC_VERSION            — set by get_fabric_version
#   LWJGL_VERSION             — set by get_lwjgl_version (#91: folded in from
#                               lwjgl_management.sh; PAIRED with the installer
#                               entry's globals block, which also declares it)
#
# Globals CONSUMED (set elsewhere, read here):
#   MC_VERSION                 — installer globals; also read back here
#   REQUIRED_SPLITSCREEN_MODS/IDS/PLATFORMS[] — from mods.conf (installer)
#   EXTRA_REQUIRED_MOD_ID/PLATFORM/NAME       — set by mod_management.sh's
#                                                prompt_custom_mods when the
#                                                user picks "switch version
#                                                to support this mod too"
#   MODRINTH_API_BASE, CURSEFORGE_API_BASE    — API base URLs (installer)
#   FABRIC_META_BASE                          — Fabric Meta API base
#   POLYMC_META_BASE                          — PolyMC metadata server base
#                                                (#275: the launcher downloads
#                                                every component from here)
#
# Inputs:  Mojang version manifest (piston-meta.mojang.com), Modrinth API,
#          CurseForge API, Fabric Meta API, PolyMC metadata
# Outputs: print_* progress/status to stdout/stderr; version data to stdout
#          where noted above
#
# Version history (one line per version; details live in git; max 6 lines):
#   v1.5 2026-12-19  #275: offer only versions PolyMC's metadata has; LWJGL
#                    from PolyMC metadata, no mapping table or silent fallback
#   v1.4 2026-07-30  #91: lwjgl_management.sh folded in — all three "MC version
#                    -> pinned tool version" ladders now live here
#   v1.3 2026-07-17  Standard perf mod set; #47/#88 shared match policy
#   v1.2 2026-07-15  #51 D14: fetch_url/fetch_url_status transport adopted
#   v1.1 2026-07-10  #45 PR3: API base constants adopted
#   v1.0 2026-06-23  KWin does splitscreen tiling; mod no longer required
# =============================================================================

# get_supported_minecraft_versions: Check what Minecraft versions support
# required mods. Queries APIs for every mod in
# REQUIRED_SPLITSCREEN_MODS/IDS/PLATFORMS (loaded from mods.conf's "required"
# entries — Controlify plus the standard performance set) to find compatible
# versions. Splitscreen tiling is done by KWin, not a mod, as of 2026-06-23 —
# Splitscreen Support is no longer installed/required.
# Inputs:
#   Globals: REQUIRED_SPLITSCREEN_MODS/IDS/PLATFORMS[] (read),
#            EXTRA_REQUIRED_MOD_ID/PLATFORM/NAME (read, optional)
# Outputs:
#   stdout — supported Minecraft versions, newest first, one per line
#   return — 0 on success, 1 if the Mojang manifest fetch failed or no
#            version satisfies every required mod
get_supported_minecraft_versions() {
    if [[ -n "${EXTRA_REQUIRED_MOD_ID:-}" && -n "${EXTRA_REQUIRED_MOD_PLATFORM:-}" ]]; then
        print_progress "Checking supported Minecraft versions for core mods + ${EXTRA_REQUIRED_MOD_NAME:-custom mod}..." >&2
    else
        print_progress "Checking supported Minecraft versions for essential splitscreen mods..." >&2
    fi
    
    local -a supported_versions=()
    local -a all_versions=()
    
    # Get all Minecraft versions from Mojang API
    # Fix #51 (D14): fetch_url replaces the bare curl call.
    local mojang_versions
    mojang_versions=$(fetch_url \
        "https://piston-meta.mojang.com/mc/game/version_manifest_v2.json" - \
        2>/dev/null \
        | jq -r '.versions[] | select(.type=="release") | .id' 2>/dev/null)
    
    if [[ -z "$mojang_versions" ]]; then
        print_error "Could not fetch Minecraft versions from Mojang API" >&2
        print_error "Please check your internet connection and try again" >&2
        return 1
    else
        # Take the 20 most-recent release versions. Mojang returns newest-first.
        # 20 covers the current year's releases (26.0, 26.1, 26.1.1 …) plus several
        # prior-year versions so older mod support is still visible.
        readarray -t all_versions <<< "$mojang_versions"
        all_versions=("${all_versions[@]:0:20}")
    fi

    # #275: PolyMC downloads Minecraft and the Fabric intermediary mappings
    # from its own metadata server, which can lag Mojang by days (26.4 was
    # offered and picked on 2026-12-16 while PolyMC's meta returned 404, so
    # the game never started). Offer only versions PolyMC can serve. No
    # fallback: if the lists cannot be read, the installer cannot know.
    local polymc_mc polymc_intermediary
    if ! polymc_mc=$(_polymc_meta_versions "net.minecraft") \
        || ! polymc_intermediary=$(_polymc_meta_versions "net.fabricmc.intermediary"); then
        print_error "Could not read PolyMC's version lists:" >&2
        print_error "  ${POLYMC_META_BASE}/net.minecraft/index.json" >&2
        print_error "  ${POLYMC_META_BASE}/net.fabricmc.intermediary/index.json" >&2
        print_error "The launcher downloads Minecraft from there, so no version can be chosen without them." >&2
        return 1
    fi
    local installable
    installable=$(_polymc_installable_filter "$polymc_mc" "$polymc_intermediary" \
        "${all_versions[@]}")
    local v
    for v in "${all_versions[@]}"; do
        if ! grep -qxF -- "$v" <<< "$installable"; then
            print_info "    ❌ $v - not in PolyMC's metadata yet (the launcher cannot download it)" >&2
        fi
    done
    if [[ -z "$installable" ]]; then
        print_error "None of the recent Minecraft releases are in PolyMC's metadata (${POLYMC_META_BASE}/net.minecraft/index.json)." >&2
        return 1
    fi
    readarray -t all_versions <<< "$installable"
    
    print_info "Checking compatibility for required splitscreen mods..." >&2
    
    # Optional extra required mod constraint (used when user asks to switch versions
    # to support a specific custom mod in addition to the two required core mods).
    local extra_mod_id="${EXTRA_REQUIRED_MOD_ID:-}"
    local extra_mod_platform="${EXTRA_REQUIRED_MOD_PLATFORM:-}"
    local extra_mod_name="${EXTRA_REQUIRED_MOD_NAME:-Custom mod}"

    # Check each Minecraft version for compatibility with core required mods,
    # and optionally with an extra custom mod requirement.
    for mc_version in "${all_versions[@]}"; do
        print_progress "  Testing $mc_version..." >&2

        # Every required mod (Controlify + the standard performance set from
        # mods.conf) must be available for this MC version, or the version is
        # dropped — required mods that silently fail to install defeat the
        # point of calling them "required".
        local required_mods_compatible=true
        local missing_required=""
        for i in "${!REQUIRED_SPLITSCREEN_IDS[@]}"; do
            if ! check_mod_version_compatibility "${REQUIRED_SPLITSCREEN_IDS[$i]}" "${REQUIRED_SPLITSCREEN_PLATFORMS[$i]}" "$mc_version"; then
                required_mods_compatible=false
                missing_required="${missing_required}${missing_required:+, }${REQUIRED_SPLITSCREEN_MODS[$i]:-${REQUIRED_SPLITSCREEN_IDS[$i]}}"
            fi
        done

        local extra_mod_compatible=true
        if [[ -n "$extra_mod_id" && -n "$extra_mod_platform" ]]; then
            if ! check_mod_version_compatibility "$extra_mod_id" "$extra_mod_platform" "$mc_version" "true"; then
                extra_mod_compatible=false
            fi
        fi

        # Only include versions where all required mods are available,
        # and custom required mod too when specified.
        if [[ "$required_mods_compatible" == true && "$extra_mod_compatible" == true ]]; then
            supported_versions+=("$mc_version")
            if [[ -n "$extra_mod_id" && -n "$extra_mod_platform" ]]; then
                print_success "    ✅ $mc_version - Required mods + $extra_mod_name compatible" >&2
            else
                print_success "    ✅ $mc_version - All required mods compatible" >&2
            fi
        else
            if [[ "$required_mods_compatible" != true ]]; then
                print_info "    ❌ $mc_version - Missing required mod support: $missing_required" >&2
            elif [[ -n "$extra_mod_id" && -n "$extra_mod_platform" ]]; then
                print_info "    ❌ $mc_version - Missing support for $extra_mod_name" >&2
            fi
        fi
    done
    
    if [[ ${#supported_versions[@]} -eq 0 ]]; then
        if [[ -n "$extra_mod_id" && -n "$extra_mod_platform" ]]; then
            print_error "No Minecraft versions found that support both required core mods and $extra_mod_name." >&2
            print_error "This may be due to exact-version compatibility limits in the selected custom mod." >&2
        else
            print_error "No Minecraft versions found with both required mods available!" >&2
            print_error "This may be due to API issues. Please try again later or check your internet connection." >&2
        fi
        return 1
    fi
    
    # Return the supported versions array (to stdout only)
    printf '%s\n' "${supported_versions[@]}"
}

# _polymc_meta_versions: List the versions PolyMC's metadata server has for
# one component (#275).
# Inputs:
#   $1 — component uid (e.g. "net.minecraft", "net.fabricmc.intermediary")
#   Globals: POLYMC_META_BASE (read)
# Outputs:
#   stdout — one version per line, in the server's order
#   return — 1 if the index could not be fetched or listed no versions
_polymc_meta_versions() {
    local uid="$1" body versions
    body=$(fetch_url "${POLYMC_META_BASE}/${uid}/index.json" - 2>/dev/null) || body=""
    versions=$(jq -r '.versions[]?.version // empty' <<< "$body" 2>/dev/null) || versions=""
    [[ -n "$versions" ]] || return 1
    printf '%s\n' "$versions"
}

# _polymc_installable_filter: Keep the candidate Minecraft versions that
# PolyMC can install with Fabric: listed in both its net.minecraft and
# net.fabricmc.intermediary indexes. Pure; order of the candidates is kept.
# Inputs:
#   $1 — newline-separated net.minecraft versions
#   $2 — newline-separated net.fabricmc.intermediary versions
#   $3... — candidate versions, newest first
# Outputs:
#   stdout — installable candidates, one per line (may be empty)
_polymc_installable_filter() {
    local mc_list="$1" intermediary_list="$2"
    shift 2
    local v
    for v in "$@"; do
        [[ -n "$v" ]] || continue
        grep -qxF -- "$v" <<< "$mc_list" || continue
        grep -qxF -- "$v" <<< "$intermediary_list" || continue
        printf '%s\n' "$v"
    done
}

# check_mod_version_compatibility: Check if a specific mod supports a
# specific MC version. Lightweight — unlike check_modrinth_mod/
# check_curseforge_mod in mod_management.sh, this doesn't append to the
# SUPPORTED_MODS/MOD_* tracking arrays.
# Inputs:
#   $1 — mod_id: Modrinth project ID or CurseForge project ID
#   $2 — platform: "modrinth" or "curseforge"
#   $3 — mc_version: Minecraft version to check. Supports both legacy format
#        (e.g. "1.21.3") and the 2026 yearly format (e.g. "26.0", "26.1",
#        "26.1.1" = year.release[.patch])
#   $4 — strict_mode: "true" = exact mc_version match only, no ladder
#        fallback (default "false")
# Outputs:
#   return — 0 if compatible, 1 if not compatible
check_mod_version_compatibility() {
    local mod_id="$1"
    local platform="$2"
    local mc_version="$3"
    local strict_mode="${4:-false}"  # true = exact MC version only
    
    if [[ "$platform" == "modrinth" ]]; then
        # Check Modrinth mod for version compatibility using same logic as check_modrinth_mod
        local api_url="${MODRINTH_API_BASE}/project/$mod_id/version"
        local tmp_body
        tmp_body=$(mktemp)
        if [[ -z "$tmp_body" ]]; then
            return 1
        fi
        
        # Fetch version data from Modrinth API
        # Fix #51 (D14): fetch_url_status replaces the bare curl -w call.
        local http_code
        http_code=$(fetch_url_status "$api_url" "$tmp_body")
        local version_json
        version_json=$(cat "$tmp_body")
        rm "$tmp_body"
        
        # Validate API response
        if [[ "$http_code" != "200" ]] || ! printf "%s" "$version_json" | jq -e . > /dev/null 2>&1; then
            return 1
        fi
        
        # Fix #88: canonical Modrinth ladder from mod_management.sh (which
        # owns the version-match policy — ARCHITECTURE.md §2) instead of
        # reimplementing it. check_standalone=0: this call site computed a
        # has_standalone_major_minor value in the pre-dedup copy but never
        # actually used it to block fallback (a dead variable) — passing 0
        # reproduces that exact (weaker) guard rather than silently
        # tightening it as part of this cleanup. strict_mode still means
        # "exact match only, no ladder", same as before.
        local file_url=""
        if [[ "$strict_mode" == "true" ]]; then
            file_url=$(_modrinth_tier_match "$version_json" "$mc_version")
            file_url="${file_url%%$'\t'*}"
        else
            local match
            if match=$(match_modrinth_version "$version_json" \
                "$mc_version" 0); then
                file_url="${match%%$'\t'*}"
            fi
        fi

        # Return success if we found a compatible version
        if [[ -n "$file_url" && "$file_url" != "null" ]]; then
            return 0  # Compatible
        fi

    elif [[ "$platform" == "curseforge" ]]; then
        # Fix #47: single canonical token fetch+decrypt (was a 7x-copied
        # download+openssl-decrypt block).
        local cf_api_key
        if ! cf_api_key=$(get_curseforge_api_token 2>/dev/null) \
            || [[ -z "$cf_api_key" ]]; then
            return 1  # Can't get API key
        fi

        # Query CurseForge API with Fabric loader filter
        local cf_api_url="${CURSEFORGE_API_BASE:-https://api.curseforge.com/v1}"
        cf_api_url="${cf_api_url}/mods/$mod_id/files?modLoaderType=4"
        local tmp_body
        tmp_body=$(mktemp)
        if [[ -z "$tmp_body" ]]; then
            return 1
        fi

        # Make authenticated API request
        local http_code
        http_code=$(curl -s -L -w "%{http_code}" -o "$tmp_body" -H "x-api-key: $cf_api_key" "$cf_api_url")
        local version_json
        version_json=$(cat "$tmp_body")
        rm "$tmp_body"

        # Validate API response
        if [[ "$http_code" != "200" ]] || ! printf "%s" "$version_json" | jq -e . > /dev/null 2>&1; then
            return 1
        fi

        # Fix #88: canonical CurseForge ladder from mod_management.sh
        # (which owns the version-match policy — ARCHITECTURE.md §2).
        # allow_fallback mirrors strict_mode exactly: with allow_fallback
        # "0" the shared jq filter degrades to the same exact-only match
        # the pre-dedup copy's separate strict jq_filter performed. NOTE
        # this call site's non-strict guard never gated the fallback on
        # patch-safety at all (unlike check_curseforge_mod's guard, which
        # DOES) — a pre-existing divergence, preserved here by always
        # passing "1" when not strict rather than silently tightening it
        # as part of this cleanup.
        local allow_fallback="1"
        [[ "$strict_mode" == "true" ]] && allow_fallback="0"
        local match
        if match=$(match_curseforge_version "$version_json" "$mc_version" \
            "$allow_fallback") && [[ -n "$match" ]]; then
            return 0  # Compatible
        fi
    fi
    
    return 1  # Not compatible
}

# fallback_dependencies: Hardcoded dependency list for critical mods, used
# when an API-based dependency lookup fails.
# Inputs:
#   $1 — mod_id
#   $2 — platform ("modrinth" or "curseforge")
# Outputs:
#   stdout — space-separated dependency mod IDs, or empty string
fallback_dependencies() {
    local mod_id="$1"
    local platform="$2"
    
    case "$platform:$mod_id" in
        "modrinth:P7dR8mSH")  # Fabric API
            echo ""
            ;;
        "modrinth:DOUdJVEm")  # Controlify
            echo "P7dR8mSH"  # Fabric API
            ;;
        *)
            echo ""
            ;;
    esac
}

# get_minecraft_version: Interactively select the target Minecraft version.
# Only offers versions that support every required mod (window tiling is
# done by KWin, not a mod). Prompts on stdin/stdout; not called via command
# substitution.
# Inputs:
#   Globals: EXTRA_REQUIRED_MOD_ID/PLATFORM/NAME (read, optional)
# Outputs:
#   side effect — sets global MC_VERSION
#   return — 0 on success, 1 if no supported versions were found
get_minecraft_version() {
    print_header "🎯 MINECRAFT VERSION SELECTION"
    
    # Get list of supported Minecraft versions
    local -a supported_versions
    readarray -t supported_versions <<< "$(get_supported_minecraft_versions)"
    
    # Filter out any empty entries
    local -a clean_versions=()
    for version in "${supported_versions[@]}"; do
        if [[ -n "$version" && "$version" != "null" ]]; then
            clean_versions+=("$version")
        fi
    done
    supported_versions=("${clean_versions[@]}")
    
    if [[ ${#supported_versions[@]} -eq 0 ]]; then
        print_error "Could not determine supported Minecraft versions. Please check your internet connection and try again."
        return 1
    fi
    
    # Display supported versions to user
    if [[ -n "${EXTRA_REQUIRED_MOD_ID:-}" && -n "${EXTRA_REQUIRED_MOD_PLATFORM:-}" ]]; then
        echo "🎮 Available Minecraft versions (core mods + ${EXTRA_REQUIRED_MOD_NAME:-custom mod} support):"
    else
        echo "🎮 Available Minecraft versions (with full splitscreen mod support):"
    fi
    
    local counter=1
    for version in "${supported_versions[@]}"; do
        if [[ $counter -le 10 ]]; then  # Show top 10 most recent supported versions
            echo "  $counter. Minecraft $version"
            counter=$((counter + 1))
        fi
    done
    
    echo "These versions have been verified to support the required mod:"
    echo "  ✅ Controlify (controller support)"
    if [[ -n "${EXTRA_REQUIRED_MOD_ID:-}" && -n "${EXTRA_REQUIRED_MOD_PLATFORM:-}" ]]; then
        echo "  ✅ ${EXTRA_REQUIRED_MOD_NAME:-Requested custom mod}"
    fi
    
    # Get user choice
    local latest_supported="${supported_versions[0]}"
    echo "Enter your choice:"
    echo "  1-${#supported_versions[@]} = Select a specific version from the list above"
    echo "  [Enter] = Use latest supported version ($latest_supported) [RECOMMENDED]"
    
    # #185: was a bare read under set -e — a real EOF (no terminal, or --yes
    # with no non-interactive handling) killed the whole install with no
    # error message. mcss_prompt closes both: --yes and EOF land here on the
    # same empty-string default, which the check below already treats as
    # "use latest".
    local user_choice=""
    mcss_prompt "Your choice [latest]: " "" "" user_choice
    
    if [[ -z "$user_choice" || "$user_choice" == "latest" ]]; then
        # Use latest supported version
        MC_VERSION="$latest_supported"
        print_success "Using latest supported version: $MC_VERSION"
        
    elif [[ "$user_choice" =~ ^[0-9]+$ ]] && [[ $user_choice -ge 1 && $user_choice -le ${#supported_versions[@]} ]]; then
        # User selected a number from the list
        local selected_index=$((user_choice - 1))
        MC_VERSION="${supported_versions[$selected_index]}"
        print_success "Using selected version: $MC_VERSION"
        
    else
        # Invalid input, use latest supported
        print_warning "Invalid choice, using latest supported version: $latest_supported"
        MC_VERSION="$latest_supported"
    fi
    print_info "Selected Minecraft version: $MC_VERSION"
}

# get_fabric_version: Fetch the latest Fabric loader version from the
# official Fabric Meta API and check that PolyMC's metadata has it (#275:
# PolyMC downloads the loader from its own server, not from Fabric).
# Outputs:
#   side effect — sets global FABRIC_VERSION
#   return — 1 (with an error naming the URL) if Fabric Meta cannot be read
#            or PolyMC's metadata lacks that loader. The old silent fallback
#            to a fixed 0.16.9 is gone: that loader is too old for current
#            mods, so the install "succeeded" with a game that could not start.
get_fabric_version() {
    print_progress "Detecting latest Fabric loader version..."
    FABRIC_VERSION=""

    local loader_url="${FABRIC_META_BASE}/versions/loader" loader
    # Fix #51 (D14): fetch_url replaces the bare curl call.
    loader=$(fetch_url "$loader_url" - 2>/dev/null \
        | jq -r '.[0].version // empty' 2>/dev/null) || loader=""
    if ! [[ "$loader" =~ ^[0-9][0-9A-Za-z.+-]*$ ]]; then
        print_error "Could not read the latest Fabric loader version from $loader_url"
        return 1
    fi

    local polymc_url="${POLYMC_META_BASE}/net.fabricmc.fabric-loader/${loader}.json" code
    code=$(fetch_url_status "$polymc_url" /dev/null)
    if [[ "$code" != "200" ]]; then
        print_error "PolyMC's metadata does not have Fabric loader $loader yet (HTTP $code): $polymc_url"
        print_error "Try the installer again later."
        return 1
    fi

    FABRIC_VERSION="$loader"
    print_success "Using Fabric loader version: $FABRIC_VERSION"
}

# =============================================================================
# LWJGL resolution (#91: folded in from lwjgl_management.sh)
# =============================================================================
# #275: the LWJGL version comes from PolyMC's metadata for the chosen Minecraft
# version, the same file the launcher reads at start. The old sources are gone:
# Fabric Meta's /versions/game has no .lwjgl field (the lookup was always
# empty), and the static MC -> LWJGL table pinned every 26.x to 3.4.1, which
# Sodium for 26.3 rejects ("Required version: 3.4.3").
# =============================================================================

# Global variable to store detected LWJGL version (PROVIDED — see header).
LWJGL_VERSION=""

# get_lwjgl_version: Read the LWJGL 3 version for MC_VERSION from PolyMC's
# metadata (net.minecraft/<ver>.json: requires[] uid org.lwjgl3, suggests or
# equals) and check that org.lwjgl3/<that>.json exists.
# Inputs:
#   Globals: MC_VERSION (read), POLYMC_META_BASE (read)
# Outputs:
#   side effect — sets global LWJGL_VERSION (empty on failure)
#   return — 1 (with an error naming the URL) if PolyMC's metadata lacks the
#            Minecraft version, names no LWJGL 3, or lacks that LWJGL
get_lwjgl_version() {
    print_progress "Reading the LWJGL version for Minecraft $MC_VERSION from PolyMC's metadata..."
    LWJGL_VERSION=""

    local mc_url="${POLYMC_META_BASE}/net.minecraft/${MC_VERSION}.json" body lwjgl
    body=$(fetch_url "$mc_url" - 2>/dev/null) || body=""
    lwjgl=$(jq -r '[.requires[]? | select(.uid == "org.lwjgl3")
                    | (.suggests // .equals // empty)][0] // empty' \
        <<< "$body" 2>/dev/null) || lwjgl=""
    # Parse at the boundary: the value is written into mmc-pack.json as-is.
    if ! [[ "$lwjgl" =~ ^[0-9][0-9A-Za-z.+-]*$ ]]; then
        print_error "PolyMC's metadata names no LWJGL 3 version for Minecraft $MC_VERSION: $mc_url"
        return 1
    fi

    local lwjgl_url="${POLYMC_META_BASE}/org.lwjgl3/${lwjgl}.json" code
    code=$(fetch_url_status "$lwjgl_url" /dev/null)
    if [[ "$code" != "200" ]]; then
        print_error "PolyMC's metadata does not have LWJGL $lwjgl (HTTP $code): $lwjgl_url"
        return 1
    fi

    LWJGL_VERSION="$lwjgl"
    print_success "Using LWJGL version: $LWJGL_VERSION (from PolyMC's metadata for Minecraft $MC_VERSION)"
}
