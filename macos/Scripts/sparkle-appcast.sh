#!/usr/bin/env bash
#
# sparkle-appcast.sh — generate a Sparkle 2 appcast.xml entry for a release
# archive (the DMG or zip produced by make-dmg.sh / sign-and-notarize.sh).
#
# Flow: validate the archive → compute the EdDSA signature with Sparkle's
# `sign_update` tool plus the archive byte length → emit a valid Sparkle 2
# RSS feed with <sparkle:version>, <sparkle:shortVersionString>, and the
# signed <enclosure>. In --dry-run the signature is a placeholder so the
# pipeline can be rehearsed without the EdDSA key material.
#
# Usage:
#   ./sparkle-appcast.sh [--dry-run] --archive <PATH> --version <VER>
#       --download-url <URL> [--output <APPCAST_XML>] [--sign-update <PATH>]
#
# Flags:
#   --dry-run            print the plan and the generated XML to stdout
#                        without writing any file (exit 0)
#   --archive <PATH>     release archive (.dmg or .zip)
#   --version <VER>      app version (sets sparkle:version and
#                        sparkle:shortVersionString)
#   --download-url <URL> where the archive will be hosted (the enclosure url)
#   --output <PATH>      appcast.xml destination (default: macos/dist/appcast.xml)
#   --sign-update <PATH> path to Sparkle's `sign_update` tool (shipped inside
#                        Sparkle.framework/Resources or the Sparkle repo)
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

# Escape a string for use inside an XML attribute value.
xml_escape() {
    local s=$1
    s=${s//&/&amp;}
    s=${s//</&lt;}
    s=${s//>/&gt;}
    s=${s//\"/&quot;}
    printf '%s' "$s"
}

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
MACOS_DIR=$(cd "$SCRIPT_DIR/.." && pwd)

ARCHIVE=
VERSION=
DOWNLOAD_URL=
OUTPUT_APPCAST=${MACOS_DIR}/dist/appcast.xml
SIGN_UPDATE=

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

while (( $# )); do
    case $1 in
        --dry-run)      DRY_RUN=1 ;;
        --archive)      shift; ARCHIVE=${1:?--archive requires a value} ;;
        --version)      shift; VERSION=${1:?--version requires a value} ;;
        --download-url) shift; DOWNLOAD_URL=${1:?--download-url requires a value} ;;
        --output)       shift; OUTPUT_APPCAST=${1:?--output requires a value} ;;
        --sign-update)  shift; SIGN_UPDATE=${1:?--sign-update requires a value} ;;
        -h|--help)      usage ;;
        *)              printf 'ERROR: unknown flag: %s\n\n' "$1" >&2; usage ;;
    esac
    shift
done

# ---------------------------------------------------------------------------
# Validation — every required input must be present. In --dry-run missing
# values become placeholders so the script still rehearses end-to-end.
# ---------------------------------------------------------------------------

if (( DRY_RUN )); then
    log "DRY RUN — generating with placeholders; nothing is signed or written."
    [[ -n "$ARCHIVE" ]]      || { ARCHIVE="<archive-path>";      warn "no --archive given — using placeholder"; }
    [[ -n "$VERSION" ]]      || { VERSION="0.0.0";              warn "no --version given — using placeholder"; }
    [[ -n "$DOWNLOAD_URL" ]] || { DOWNLOAD_URL="https://example.com/downloads/Argus.dmg"; warn "no --download-url given — using placeholder"; }
else
    step "Validating inputs"
    [[ -n "$ARCHIVE" ]]      || die "missing required --archive <PATH>"
    [[ -n "$VERSION" ]]      || die "missing required --version <VER>"
    [[ -n "$DOWNLOAD_URL" ]] || die "missing required --download-url <URL>"
    [[ -f "$ARCHIVE" ]]      || die "archive not found: ${ARCHIVE}"
    [[ -n "$SIGN_UPDATE" ]]  || die "missing required --sign-update <PATH> (Sparkle's sign_update tool)"
    [[ -f "$SIGN_UPDATE" ]]  || die "sign_update tool not found: ${SIGN_UPDATE}"
fi

# ---------------------------------------------------------------------------
# 1. EdDSA signature + 2. archive byte length.
#    sign_update prints: "<signature> <length>"
# ---------------------------------------------------------------------------

step "Computing EdDSA signature and archive length"
if (( DRY_RUN )); then
    EDSIGNATURE='DRYRUNEDDSAPLACEHOLDERSIGNATURE=='
    if [[ -f "$ARCHIVE" ]]; then
        ARCHIVE_LENGTH=$(wc -c < "$ARCHIVE" | tr -d ' ')
    else
        ARCHIVE_LENGTH=0
    fi
    printf '  [dry-run] signature: %s (placeholder)\n' "$EDSIGNATURE"
    printf '  [dry-run] length:    %s bytes\n' "$ARCHIVE_LENGTH"
else
    SIGN_UPDATE_OUTPUT=$("$SIGN_UPDATE" "$ARCHIVE")
    EDSIGNATURE=${SIGN_UPDATE_OUTPUT%% *}
    ARCHIVE_LENGTH=${SIGN_UPDATE_OUTPUT##* }
    [[ -n "$EDSIGNATURE" && "$EDSIGNATURE" != "$SIGN_UPDATE_OUTPUT" ]] ||
        die "could not parse sign_update output: ${SIGN_UPDATE_OUTPUT}"
    log "signature: ${EDSIGNATURE}"
    log "length:    ${ARCHIVE_LENGTH} bytes"
fi

# ---------------------------------------------------------------------------
# 3. Sparkle 2 appcast.xml (RSS 2.0 + sparkle namespace).
# ---------------------------------------------------------------------------

step "Generating Sparkle 2 appcast.xml"
PUB_DATE=$(date -u +"%a, %d %b %Y %H:%M:%S +0000")
ESCAPED_URL=$(xml_escape "$DOWNLOAD_URL")
# RSS 2.0 requires <link>; use the archive's directory as the feed's home.
FEED_LINK=${ESCAPED_URL%/*}

APPCAST_XML=$(cat <<XML
<?xml version="1.0" encoding="utf-8" standalone="no"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>Argus</title>
    <link>${FEED_LINK}</link>
    <description>Most recent Argus releases</description>
    <language>en</language>
    <item>
      <title>Version ${VERSION}</title>
      <pubDate>${PUB_DATE}</pubDate>
      <sparkle:version>${VERSION}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <enclosure url="${ESCAPED_URL}" sparkle:edSignature="${EDSIGNATURE}" length="${ARCHIVE_LENGTH}" type="application/octet-stream" />
    </item>
  </channel>
</rss>
XML
)

if (( DRY_RUN )); then
    printf '%s\n' "$APPCAST_XML"
    printf '  [dry-run] (would write: %s)\n' "$OUTPUT_APPCAST"
else
    run mkdir -p "$(dirname "$OUTPUT_APPCAST")"
    printf '%s\n' "$APPCAST_XML" > "$OUTPUT_APPCAST"
    log "wrote ${OUTPUT_APPCAST}"
fi

step "Done"
log "appcast:    ${OUTPUT_APPCAST}"
log "enclosure: ${DOWNLOAD_URL} (${ARCHIVE_LENGTH} bytes)"
if (( ! DRY_RUN )); then
    log "verify SUPublicEDKey in Info.plist matches the EdDSA public key, and SUFeedURL points at this appcast."
fi
