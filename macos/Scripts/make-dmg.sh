#!/usr/bin/env bash
#
# make-dmg.sh — package the signed Argus.app into a compressed DMG.
#
# Flow: stage the .app + an /Applications symlink in a temp folder →
# hdiutil create a UDZO image → optionally sign/notarize/staple the DMG
# (only when --identity/--profile are provided) → print the SHA-256 checksum.
#
# Idempotent: staging is always freshly built in a mktemp dir (cleaned via
# trap), and hdiutil runs with -ov so re-running simply overwrites the DMG.
#
# Usage:
#   ./make-dmg.sh [--dry-run] [--app <PATH>] [--output <DMG_PATH>]
#       [--volume-name <NAME>] [--identity <NAME>] [--profile <PROFILE>]
#
# Flags:
#   --dry-run            print every command without executing anything and
#                        skip validation (exit 0)
#   --app <PATH>         the .app to package (default: the Release build
#                        product at macos/build/Build/Products/Release)
#   --output <DMG_PATH>  resulting DMG path (default: macos/dist/Argus.dmg)
#   --volume-name <NAME> mounted volume name (default: Argus)
#   --identity <NAME>    codesign identity — when set, the DMG is signed
#                        (env: DEVELOPER_ID_IDENTITY)
#   --profile <PROFILE>  notarytool keychain profile — when set, the DMG is
#                        notarized and stapled (env: NOTARY_PROFILE)
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

DRY_RUN=0

log()  { printf '==> %s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    grep '^#' "$0" | sed 's/^# \{0,1\}//' | tail -n +2
    exit 2
}

run() {
    if (( DRY_RUN )); then
        printf '  [dry-run] %s\n' "$*"
    else
        "$@"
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

APP_PATH=${MACOS_DIR}/build/Build/Products/Release/Argus.app
OUTPUT_DMG=${MACOS_DIR}/dist/Argus.dmg
VOLUME_NAME=Argus
IDENTITY=${DEVELOPER_ID_IDENTITY:-}
NOTARY_PROFILE_NAME=${NOTARY_PROFILE:-}

STAGING_DIR=

cleanup() {
    if [[ -n "$STAGING_DIR" && -d "$STAGING_DIR" && $DRY_RUN -eq 0 ]]; then
        rm -rf "$STAGING_DIR"
    fi
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

while (( $# )); do
    case $1 in
        --dry-run)      DRY_RUN=1 ;;
        --app)          shift; APP_PATH=${1:?--app requires a value} ;;
        --output)       shift; OUTPUT_DMG=${1:?--output requires a value} ;;
        --volume-name)  shift; VOLUME_NAME=${1:?--volume-name requires a value} ;;
        --identity)     shift; IDENTITY=${1:?--identity requires a value} ;;
        --profile)      shift; NOTARY_PROFILE_NAME=${1:?--profile requires a value} ;;
        -h|--help)      usage ;;
        *)              printf 'ERROR: unknown flag: %s\n\n' "$1" >&2; usage ;;
    esac
    shift
done

# ---------------------------------------------------------------------------
# Prerequisites (loud validation — skipped in --dry-run)
# ---------------------------------------------------------------------------

if (( DRY_RUN )); then
    log "DRY RUN — printing the pipeline; nothing executes, nothing is validated."
else
    step "Validating prerequisites"
    require_tool hdiutil
    require_tool shasum
    [[ -d "$APP_PATH" ]] ||
        die "app bundle not found: ${APP_PATH} — pass --app <path> (or run sign-and-notarize.sh first)"
    if [[ -n "$NOTARY_PROFILE_NAME" && -z "$IDENTITY" ]]; then
        die "--profile requires --identity (notarization needs a signed DMG)"
    fi
fi

# ---------------------------------------------------------------------------
# 1. Stage the drag-to-Install layout: .app + /Applications symlink.
# ---------------------------------------------------------------------------

step "Staging ${APP_PATH} + /Applications symlink"
if (( DRY_RUN )); then
    printf '  [dry-run] STAGING=$(mktemp -d)\n'
    printf '  [dry-run] cp -R %s "$STAGING"/Argus.app\n' "$APP_PATH"
    printf '  [dry-run] ln -s /Applications "$STAGING"/Applications\n'
else
    STAGING_DIR=$(mktemp -d "${TMPDIR:-/tmp}/argus-dmg.XXXXXX")
    cp -R "$APP_PATH" "$STAGING_DIR/Argus.app"
    ln -s /Applications "$STAGING_DIR/Applications"
fi

# ---------------------------------------------------------------------------
# 2. Compressed UDZO image.
# ---------------------------------------------------------------------------

step "Creating UDZO disk image: ${OUTPUT_DMG}"
run mkdir -p "$(dirname "$OUTPUT_DMG")"
if (( DRY_RUN )); then
    printf '  [dry-run] hdiutil create -volname %s -srcfolder STAGING -ov -format UDZO %s\n' \
        "$VOLUME_NAME" "$OUTPUT_DMG"
else
    hdiutil create -volname "$VOLUME_NAME" \
        -srcfolder "$STAGING_DIR" -ov -format UDZO "$OUTPUT_DMG" >/dev/null
fi

# ---------------------------------------------------------------------------
# 3. Optional sign / notarize / staple (only when the caller provides them).
# ---------------------------------------------------------------------------

if [[ -n "$IDENTITY" ]]; then
    step "Signing the DMG (${IDENTITY})"
    run codesign --force --timestamp --sign "$IDENTITY" "$OUTPUT_DMG"

    if [[ -n "$NOTARY_PROFILE_NAME" ]]; then
        step "Notarizing + stapling the DMG (profile: ${NOTARY_PROFILE_NAME})"
        run xcrun notarytool submit "$OUTPUT_DMG" --keychain-profile "$NOTARY_PROFILE_NAME" --wait
        run xcrun stapler staple "$OUTPUT_DMG"
        run xcrun stapler validate "$OUTPUT_DMG"
    fi
elif [[ -n "$NOTARY_PROFILE_NAME" ]]; then
    warn "--profile ignored: notarization requires --identity"
fi

# ---------------------------------------------------------------------------
# 4. Checksum — release notes / GitHub Releases / appcast bookkeeping.
# ---------------------------------------------------------------------------

step "SHA-256 checksum"
run shasum -a 256 "$OUTPUT_DMG"

step "Done"
log "disk image: ${OUTPUT_DMG}"
if (( ! DRY_RUN )); then
    log "app version: $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${APP_PATH}/Contents/Info.plist" 2>/dev/null || echo unknown)"
fi
