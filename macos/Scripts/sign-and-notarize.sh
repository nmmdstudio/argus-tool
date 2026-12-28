#!/usr/bin/env bash
#
# sign-and-notarize.sh — build, sign, and notarize the Argus macOS app.
#
# Flow: xcodegen → Release build (ArgusApp + ArgusHelper, Hardened Runtime +
# timestamped signing) → embed the helper in Contents/Library/LaunchServices →
# sign helper first, then the outer .app → zip (ditto) → notarytool submit
# --wait → stapler staple → Gatekeeper verify (spctl -a -vv).
#
# Idempotent: every step is safe to re-run (xcodegen regenerates, codesign
# uses --force, ditto overwrites the zip, stapler re-staples).
#
# Usage:
#   ./sign-and-notarize.sh [--dry-run] [--skip-notarize]
#       [--team-id <ID>] [--identity <NAME>] [--profile <KEYCHAIN_PROFILE>]
#       [--output-dir <DIR>]
#
# Flags:
#   --dry-run              print every command without executing anything and
#                          skip prerequisite validation (exit 0)
#   --skip-notarize        sign + verify only (no notarytool/stapler/spctl)
#   --team-id <ID>         Apple Developer Team ID (env: APPLE_TEAM_ID)
#   --identity <NAME>      codesign identity (env: DEVELOPER_ID_IDENTITY,
#                          default: "Developer ID Application")
#   --profile <NAME>       notarytool keychain profile (env: NOTARY_PROFILE,
#                          default: argus-notary)
#   --output-dir <DIR>     where the zip lands (default: <repo>/macos/dist)
#
# One-time setup (see Scripts/README.md):
#   xcrun notarytool store-credentials argus-notary \
#       --apple-id <APPLE_ID> --team-id <TEAM_ID> --password <APP_SPECIFIC_PW>
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

DRY_RUN=0

log()  { printf '==> %s\n' "$*"; }
step()  { printf '\n==> %s\n' "$*"; }
warn()  { printf 'WARN: %s\n' "$*" >&2; }
die()   { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    grep '^#' "$0" | sed 's/^# \{0,1\}//' | tail -n +2
    exit 2
}

# run <cmd...>          — execute, or echo in --dry-run.
run() {
    if (( DRY_RUN )); then
        printf '  [dry-run] %s\n' "$*"
    else
        "$@"
    fi
}

# run_in_dir <dir> <cmd...> — same, but in a subshell cd'd into <dir>.
run_in_dir() {
    local dir=$1
    shift
    if (( DRY_RUN )); then
        printf '  [dry-run] (cd %s && %s)\n' "$dir" "$*"
    else
        (cd "$dir" && "$@")
    fi
}

require_tool() {
    command -v "$1" >/dev/null 2>&1 || die "required tool '$1' not found in PATH"
}

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
MACOS_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
REPO_DIR=$(cd "$MACOS_DIR/.." && pwd)

TEAM_ID=${APPLE_TEAM_ID:-}
IDENTITY=${DEVELOPER_ID_IDENTITY:-Developer ID Application}
NOTARY_PROFILE_NAME=${NOTARY_PROFILE:-argus-notary}
OUTPUT_DIR=${MACOS_DIR}/dist
SKIP_NOTARIZE=0

BUILD_ROOT="${MACOS_DIR}/build"
PRODUCTS_DIR="${BUILD_ROOT}/Build/Products/Release"
APP_PATH="${PRODUCTS_DIR}/Argus.app"
HELPER_BIN="${PRODUCTS_DIR}/ArgusHelper"
EMBED_DIR="${APP_PATH}/Contents/Library/LaunchServices"
EMBEDDED_HELPER="${EMBED_DIR}/ArgusHelper"

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

while (( $# )); do
    case $1 in
        --dry-run)        DRY_RUN=1 ;;
        --skip-notarize)  SKIP_NOTARIZE=1 ;;
        --team-id)        shift; TEAM_ID=${1:?--team-id requires a value} ;;
        --identity)       shift; IDENTITY=${1:?--identity requires a value} ;;
        --profile)        shift; NOTARY_PROFILE_NAME=${1:?--profile requires a value} ;;
        --output-dir)     shift; OUTPUT_DIR=${1:?--output-dir requires a value} ;;
        -h|--help)        usage ;;
        *)                printf 'ERROR: unknown flag: %s\n\n' "$1" >&2; usage ;;
    esac
    shift
done

ZIP_PATH="${OUTPUT_DIR}/Argus.app.zip"

# ---------------------------------------------------------------------------
# Prerequisites (loud validation — skipped in --dry-run so the whole pipeline
# can be rehearsed without certificates or keychain profiles).
# ---------------------------------------------------------------------------

if (( DRY_RUN )); then
    log "DRY RUN — printing the pipeline; nothing executes, nothing is validated."
else
    step "Validating prerequisites"
    require_tool xcodegen
    require_tool xcodebuild
    require_tool codesign
    require_tool ditto
    require_tool xcrun
    require_tool spctl

    [[ -n "$TEAM_ID" ]] ||
        die "Apple Team ID missing — pass --team-id or set APPLE_TEAM_ID"
    [[ -n "$IDENTITY" ]] ||
        die "signing identity missing — pass --identity or set DEVELOPER_ID_IDENTITY"
    if (( ! SKIP_NOTARIZE )); then
        [[ -n "$NOTARY_PROFILE_NAME" ]] ||
            die "notary profile missing — pass --profile or set NOTARY_PROFILE"
        security find-identity -v -p codesigning >/dev/null 2>&1 ||
            die "no codesigning identities in the keychain (run in Keychain Access / 'security find-identity -v -p codesigning')"
    fi
    log "prerequisites OK (team: ${TEAM_ID}, identity: ${IDENTITY})"
fi

# ---------------------------------------------------------------------------
# 1. Regenerate the Xcode project from project.yml (never edit the pbxproj)
# ---------------------------------------------------------------------------

step "Generating Argus.xcodeproj via XcodeGen"
run_in_dir "$MACOS_DIR" xcodegen generate

# ---------------------------------------------------------------------------
# 2. Release build — Hardened Runtime ON, secure timestamp ON.
#    The scheme builds ArgusApp; the helper is a bare tool target.
# ---------------------------------------------------------------------------

XCODEBUILD_SIGNING=(CODE_SIGN_IDENTITY="${IDENTITY}" DEVELOPMENT_TEAM="${TEAM_ID}" ENABLE_HARDENED_RUNTIME=YES OTHER_CODE_SIGN_FLAGS=--timestamp)

step "Building ArgusApp (Release)"
run_in_dir "$MACOS_DIR" xcodebuild -project Argus.xcodeproj -scheme Argus \
    -configuration Release -derivedDataPath build \
    "${XCODEBUILD_SIGNING[@]}" build

step "Building ArgusHelper (Release)"
run_in_dir "$MACOS_DIR" xcodebuild -project Argus.xcodeproj -target ArgusHelper \
    -configuration Release -derivedDataPath build \
    "${XCODEBUILD_SIGNING[@]}" build

if (( ! DRY_RUN )); then
    [[ -d "$APP_PATH" ]]    || die "expected ${APP_PATH} after the build — not found"
    [[ -x "$HELPER_BIN" ]]  || die "expected ${HELPER_BIN} after the build — not found"
fi

# ---------------------------------------------------------------------------
# 3. Embed the privileged helper where SMAppService looks for launch items.
#    (Contents/Library/LaunchServices — see ADR-002 / project.yml TODO(M4).)
# ---------------------------------------------------------------------------

step "Embedding ArgusHelper into ${APP_PATH}/Contents/Library/LaunchServices"
run rm -rf "$EMBED_DIR"
run mkdir -p "$EMBED_DIR"
run cp "$HELPER_BIN" "$EMBEDDED_HELPER"

# ---------------------------------------------------------------------------
# 4. Sign inside-out: helper first, then the outer .app (never --deep-sign).
# ---------------------------------------------------------------------------

step "Code signing (Hardened Runtime + secure timestamp)"
run codesign --force --options runtime --timestamp --sign "$IDENTITY" "$EMBEDDED_HELPER"
run codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP_PATH"
run codesign --verify --deep --strict --verbose=2 "$APP_PATH"

if (( SKIP_NOTARIZE )); then
    step "Verification only (--skip-notarize)"
    run codesign --verify --strict --verbose=2 "$EMBEDDED_HELPER"
    run mkdir -p "$OUTPUT_DIR"
    run ditto -c -k --keepParent "$APP_PATH" "$ZIP_PATH"
    log "signed bundle: ${APP_PATH}"
    log "zip:           ${ZIP_PATH} (notarization skipped)"
    log "done (signature verified; Gatekeeper assessment skipped)."
    exit 0
fi

# ---------------------------------------------------------------------------
# 5. Zip with ditto (the archive notarytool expects), submit, wait, staple.
# ---------------------------------------------------------------------------

step "Creating submission archive"
run mkdir -p "$OUTPUT_DIR"
run ditto -c -k --keepParent "$APP_PATH" "$ZIP_PATH"

step "Submitting to Apple notary service (profile: ${NOTARY_PROFILE_NAME})"
run xcrun notarytool submit "$ZIP_PATH" --keychain-profile "$NOTARY_PROFILE_NAME" --wait

step "Stapling the notarization ticket"
run xcrun stapler staple "$APP_PATH"
run xcrun stapler validate "$APP_PATH"

# ---------------------------------------------------------------------------
# 6. Gatekeeper acceptance — the release gate.
# ---------------------------------------------------------------------------

step "Verifying Gatekeeper acceptance (spctl -a -vv)"
if (( DRY_RUN )); then
    run spctl -a -vv "$APP_PATH"
else
    if ! spctl_output=$(spctl -a -vv "$APP_PATH" 2>&1); then
        die "spctl rejected ${APP_PATH}: ${spctl_output}"
    fi
    printf '%s\n' "$spctl_output"
    printf '%s\n' "$spctl_output" | grep -q 'accepted' ||
        die "spctl did not report 'accepted' for ${APP_PATH}: ${spctl_output}"
fi

step "Done"
log "signed + notarized + stapled: ${APP_PATH}"
log "notarization archive:         ${ZIP_PATH}"
if (( ! DRY_RUN )); then
    log "app version:                 $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${APP_PATH}/Contents/Info.plist" 2>/dev/null || echo unknown)"
fi
