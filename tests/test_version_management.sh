#!/bin/bash
set -euo pipefail

# =============================================================================
# Test Suite: installer version selection against PolyMC metadata (#275)
# =============================================================================
# #275: the installer offered (and defaulted to) Minecraft 26.4 while PolyMC's
# metadata had no 26.4, and pinned LWJGL 3.4.1 from a static table while 26.3
# needs 3.4.3. These tests pin the fix: versions are filtered by PolyMC's
# net.minecraft + net.fabricmc.intermediary indexes, LWJGL comes from PolyMC's
# net.minecraft/<ver>.json, and every gap is an error naming the URL, never a
# silent fallback. Network is stubbed: fetch_url / fetch_url_status serve
# files from a fixture tree keyed by URL path.
# Run: bash tests/test_version_management.sh
# =============================================================================

readonly TEST_TOTAL=10

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$REPO_ROOT/modules/utilities.sh"
source "$REPO_ROOT/modules/version_management.sh"

TESTS_PASSED=0
TESTS_FAILED=0
_pass() { echo "[PASS] $1"; TESTS_PASSED=$((TESTS_PASSED + 1)); }
_fail() { echo "[FAIL] $1 — $2"; TESTS_FAILED=$((TESTS_FAILED + 1)); }

# Each test gets a fresh fixture tree under one temp root (removed on exit).
FIXTURE_ROOT=$(mktemp -d)
trap 'rm -rf -- "$FIXTURE_ROOT"' EXIT
FIXTURES=""

POLYMC_META_BASE="https://polymc.test/v1"
FABRIC_META_BASE="https://fabric.test/v2"
MOJANG_MANIFEST="https://piston-meta.mojang.com/mc/game/version_manifest_v2.json"

# URL -> fixture path. Only the test hosts are served; anything else is a miss.
_fixture_for() {
    local url="$1"
    case "$url" in
        "$POLYMC_META_BASE"/*) echo "$FIXTURES/polymc/${url#"$POLYMC_META_BASE"/}" ;;
        "$FABRIC_META_BASE"/*) echo "$FIXTURES/fabric/${url#"$FABRIC_META_BASE"/}" ;;
        "$MOJANG_MANIFEST")    echo "$FIXTURES/mojang/manifest.json" ;;
        *)                     echo "$FIXTURES/none" ;;
    esac
}

# Stubs with the same contracts as utilities.sh: stdout mode returns 0 with
# an empty body on a miss (no -f), file mode fails; fetch_url_status echoes
# the code and always returns 0.
fetch_url() {
    local f; f=$(_fixture_for "$1")
    if [[ "$2" == "-" ]]; then
        [[ -f "$f" ]] && cat "$f"
        return 0
    fi
    [[ -f "$f" ]] || return 22
    cp "$f" "$2"
}
fetch_url_status() {
    local f; f=$(_fixture_for "$1")
    if [[ -f "$f" ]]; then echo 200; else echo 404; fi
    return 0
}
# Mod availability is not under test here: every mod supports every version.
check_mod_version_compatibility() { return 0; }
REQUIRED_SPLITSCREEN_MODS=("Controlify")
REQUIRED_SPLITSCREEN_IDS=("DOUdJVEm")
REQUIRED_SPLITSCREEN_PLATFORMS=("modrinth")

_put() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"; }

# Live state on 2026-12-19: Mojang has 26.4.1 and 26.4, PolyMC stops at 26.3,
# intermediary lists 26.4 snapshots but no 26.4 release.
_reset_fixtures() {
    FIXTURES=$(mktemp -d "$FIXTURE_ROOT/t.XXXXXX")
    _put "$FIXTURES/mojang/manifest.json" '{"versions":[
        {"id":"26.4.1","type":"release"},{"id":"26.4","type":"release"},
        {"id":"26.4-pre-1","type":"snapshot"},{"id":"26.3","type":"release"},
        {"id":"26.2","type":"release"}]}'
    _put "$FIXTURES/polymc/net.minecraft/index.json" '{"versions":[
        {"version":"26.4-pre-1"},{"version":"26.3"},{"version":"26.2"}]}'
    _put "$FIXTURES/polymc/net.fabricmc.intermediary/index.json" '{"versions":[
        {"version":"26.4-pre-1"},{"version":"26.3"},{"version":"26.2"}]}'
    _put "$FIXTURES/polymc/net.minecraft/26.3.json" \
        '{"requires":[{"suggests":"3.4.3","uid":"org.lwjgl3"}]}'
    _put "$FIXTURES/polymc/org.lwjgl3/3.4.3.json" '{}'
    _put "$FIXTURES/fabric/versions/loader" '[{"version":"0.20.1"},{"version":"0.20.0"}]'
    _put "$FIXTURES/polymc/net.fabricmc.fabric-loader/0.20.1.json" '{}'
}

# T275.1 — pure filter: keeps candidates in BOTH indexes, in candidate order.
test_t275_1() {
    local out
    out=$(_polymc_installable_filter $'26.3\n26.2\n26.1' $'26.4-pre-1\n26.3\n26.1' \
        26.4.1 26.4 26.3 26.2 26.1)
    if [[ "$out" == $'26.3\n26.1' ]]; then
        _pass "T275.1 filter keeps only versions in both PolyMC indexes, order kept"
    else
        _fail "T275.1 filter" "got: $(tr '\n' ' ' <<< "$out")"
    fi
}

# T275.2 — the 12-16 failure: 26.4.1/26.4 are not offered; default is 26.3.
test_t275_2() {
    _reset_fixtures
    local out rc=0
    out=$(get_supported_minecraft_versions 2>/dev/null) || rc=$?
    if (( rc == 0 )) && [[ "$out" == $'26.3\n26.2' ]]; then
        _pass "T275.2 versions missing from PolyMC are not offered; newest installable first"
    else
        _fail "T275.2 offered versions" "rc=$rc got: $(tr '\n' ' ' <<< "$out")"
    fi
}

# T275.3 — a PolyMC index unreachable: error naming that URL, no versions.
test_t275_3() {
    _reset_fixtures
    rm -f "$FIXTURES/polymc/net.fabricmc.intermediary/index.json"
    local out err rc=0
    err=$(mktemp)
    out=$(get_supported_minecraft_versions 2>"$err") || rc=$?
    if (( rc == 1 )) && [[ -z "$out" ]] \
        && grep -qF "$POLYMC_META_BASE/net.fabricmc.intermediary/index.json" "$err"; then
        _pass "T275.3 unreadable PolyMC index stops with the URL, offers nothing"
    else
        _fail "T275.3 unreadable index" "rc=$rc out=$out err=$(cat "$err")"
    fi
    rm -f "$err"
}

# T275.4 — no candidate is installable: error, not an empty success.
test_t275_4() {
    _reset_fixtures
    _put "$FIXTURES/polymc/net.minecraft/index.json" '{"versions":[{"version":"1.20.1"}]}'
    local out rc=0
    out=$(get_supported_minecraft_versions 2>/dev/null) || rc=$?
    if (( rc == 1 )) && [[ -z "$out" ]]; then
        _pass "T275.4 no installable version is an error"
    else
        _fail "T275.4 none installable" "rc=$rc out=$out"
    fi
}

# T275.5 — LWJGL comes from PolyMC's net.minecraft/<ver>.json (3.4.3 for 26.3).
test_t275_5() {
    _reset_fixtures
    MC_VERSION="26.3"; LWJGL_VERSION="stale"
    local rc=0
    get_lwjgl_version >/dev/null 2>&1 || rc=$?
    if (( rc == 0 )) && [[ "$LWJGL_VERSION" == "3.4.3" ]]; then
        _pass "T275.5 LWJGL read from PolyMC metadata (26.3 -> 3.4.3)"
    else
        _fail "T275.5 LWJGL lookup" "rc=$rc LWJGL_VERSION=$LWJGL_VERSION"
    fi
}

# T275.6 — an "equals" pin is honoured as well as "suggests".
test_t275_6() {
    _reset_fixtures
    _put "$FIXTURES/polymc/net.minecraft/26.3.json" \
        '{"requires":[{"uid":"net.other"},{"equals":"3.4.2","uid":"org.lwjgl3"}]}'
    _put "$FIXTURES/polymc/org.lwjgl3/3.4.2.json" '{}'
    MC_VERSION="26.3"; LWJGL_VERSION=""
    local rc=0
    get_lwjgl_version >/dev/null 2>&1 || rc=$?
    if (( rc == 0 )) && [[ "$LWJGL_VERSION" == "3.4.2" ]]; then
        _pass "T275.6 LWJGL 'equals' pin honoured"
    else
        _fail "T275.6 equals pin" "rc=$rc LWJGL_VERSION=$LWJGL_VERSION"
    fi
}

# T275.7 — Minecraft version missing from PolyMC: error naming the URL, no value.
test_t275_7() {
    _reset_fixtures
    MC_VERSION="26.4"; LWJGL_VERSION="stale"
    local out rc=0
    out=$(get_lwjgl_version 2>&1; echo "LWJGL=[$LWJGL_VERSION]") || rc=$?
    if grep -qF "$POLYMC_META_BASE/net.minecraft/26.4.json" <<< "$out" \
        && grep -qF "LWJGL=[]" <<< "$out" \
        && ! get_lwjgl_version >/dev/null 2>&1; then
        _pass "T275.7 missing Minecraft metadata is an error naming the URL"
    else
        _fail "T275.7 missing MC metadata" "$out"
    fi
}

# T275.8 — LWJGL named but not on PolyMC: error naming the LWJGL URL.
test_t275_8() {
    _reset_fixtures
    rm -f "$FIXTURES/polymc/org.lwjgl3/3.4.3.json"
    MC_VERSION="26.3"; LWJGL_VERSION=""
    local out rc=0
    out=$(get_lwjgl_version 2>&1) || rc=$?
    if (( rc == 1 )) && grep -qF "$POLYMC_META_BASE/org.lwjgl3/3.4.3.json" <<< "$out"; then
        _pass "T275.8 LWJGL missing from PolyMC is an error naming the URL"
    else
        _fail "T275.8 missing LWJGL" "rc=$rc $out"
    fi
}

# T275.9 — a value that is not a version string is refused (it goes into
# mmc-pack.json verbatim).
test_t275_9() {
    _reset_fixtures
    _put "$FIXTURES/polymc/net.minecraft/26.3.json" \
        '{"requires":[{"suggests":"3.4.3\",\"x\":\"y","uid":"org.lwjgl3"}]}'
    # Serve the bogus LWJGL path too, so only the format check can refuse it.
    _put "$FIXTURES/polymc/org.lwjgl3/3.4.3\",\"x\":\"y.json" '{}'
    MC_VERSION="26.3"; LWJGL_VERSION=""
    local rc=0
    get_lwjgl_version >/dev/null 2>&1 || rc=$?
    if (( rc == 1 )) && [[ -z "$LWJGL_VERSION" ]]; then
        _pass "T275.9 malformed LWJGL value refused"
    else
        _fail "T275.9 malformed value" "rc=$rc LWJGL_VERSION=$LWJGL_VERSION"
    fi
}

# T275.10 — Fabric loader: used when PolyMC has it; error (no 0.16.9) when not.
test_t275_10() {
    _reset_fixtures
    local rc1=0 v1 rc2=0 out2
    FABRIC_VERSION=""
    get_fabric_version >/dev/null 2>&1 || rc1=$?
    v1="$FABRIC_VERSION"
    rm -f "$FIXTURES/polymc/net.fabricmc.fabric-loader/0.20.1.json"
    out2=$(get_fabric_version 2>&1; echo "FABRIC=[$FABRIC_VERSION]") || rc2=$?
    if (( rc1 == 0 )) && [[ "$v1" == "0.20.1" ]] \
        && grep -qF "$POLYMC_META_BASE/net.fabricmc.fabric-loader/0.20.1.json" <<< "$out2" \
        && grep -qF "FABRIC=[]" <<< "$out2"; then
        _pass "T275.10 Fabric loader checked against PolyMC; no silent fallback"
    else
        _fail "T275.10 fabric loader" "rc1=$rc1 v1=$v1 out2=$out2"
    fi
}

echo "=== Version selection vs PolyMC metadata (#275) test suite ==="
echo ""
test_t275_1
test_t275_2
test_t275_3
test_t275_4
test_t275_5
test_t275_6
test_t275_7
test_t275_8
test_t275_9
test_t275_10
echo ""
echo "$TESTS_PASSED/$TEST_TOTAL tests passed."
(( TESTS_FAILED == 0 && TESTS_PASSED == TEST_TOTAL ))
