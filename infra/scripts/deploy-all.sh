#!/usr/bin/env bash
#
# deploy-all.sh — deploy the Argus Cloudflare Workers (all three, or a subset).
#
# Flow: verify wrangler availability + CLOUDFLARE_API_TOKEN (CI) → optionally
# apply the analytics D1 migration remotely → `wrangler deploy` each worker
# from its own directory (analytics-ping, webrtc-signaling, pro-relay) →
# print the required secrets as commands (never any secret VALUES).
#
# Idempotent: `wrangler deploy` overwrites the previous deployment and D1
# migrations apply only unapplied migration files, so re-running is safe.
#
# Usage:
#   ./deploy-all.sh [--dry-run] [--only <analytics-ping|webrtc-signaling|pro-relay>]
#                   [--migrate-db]
#
# Flags:
#   --dry-run     print every command without executing anything and skip
#                 tool/token checks (exit 0)
#   --only <NAME> deploy a single worker (repeatable flag not needed —
#                 choose one of: analytics-ping, webrtc-signaling, pro-relay)
#   --migrate-db  apply infra/workers/analytics-ping/migrations against the
#                 remote `argus-analytics` D1 database before deploying
#
# Secrets (set once per worker, values are NOT read or echoed by this script):
#   analytics-ping: STATS_TOKEN    → wrangler secret put STATS_TOKEN
#   pro-relay:      PRO_RELAY_TOKEN → wrangler secret put PRO_RELAY_TOKEN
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

run_in_dir() {
    local dir=$1
    shift
    if (( DRY_RUN )); then
        printf '  [dry-run] (cd %s && %s)\n' "$dir" "$*"
    else
        (cd "$dir" && "$@")
    fi
}

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
INFRA_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
REPO_DIR=$(cd "$INFRA_DIR/.." && pwd)
WORKERS_DIR="${INFRA_DIR}/workers"

WORKERS=(analytics-ping webrtc-signaling pro-relay)
ONLY=
MIGRATE_DB=0

ANALYTICS_DB_NAME=argus-analytics
ANALYTICS_WORKER=analytics-ping

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

while (( $# )); do
    case $1 in
        --dry-run)    DRY_RUN=1 ;;
        --only)       shift; ONLY=${1:?--only requires a value} ;;
        --migrate-db) MIGRATE_DB=1 ;;
        -h|--help)    usage ;;
        *)            printf 'ERROR: unknown flag: %s\n\n' "$1" >&2; usage ;;
    esac
    shift
done

if [[ -n "$ONLY" ]]; then
    case $ONLY in
        analytics-ping|webrtc-signaling|pro-relay) ;;
        *) die "--only must be one of: analytics-ping, webrtc-signaling, pro-relay (got: ${ONLY})" ;;
    esac
fi

# ---------------------------------------------------------------------------
# Prerequisites — wrangler (npx fallback) and a CI-safe API token check.
# ---------------------------------------------------------------------------

WRAP=()

if (( DRY_RUN )); then
    log "DRY RUN — printing the deployment plan; nothing executes, nothing is validated."
    WRAP=(wrangler)
else
    step "Validating prerequisites"
    if command -v wrangler >/dev/null 2>&1; then
        WRAP=(wrangler)
    elif command -v npx >/dev/null 2>&1; then
        WRAP=(npx --yes wrangler)
    else
        die "wrangler not found — install with 'npm install -g wrangler' (or install Node for 'npx wrangler')"
    fi
    log "using: ${WRAP[*]}"

    if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
        if [[ "${CI:-false}" != "false" || -n "${GITHUB_ACTIONS:-}" ]]; then
            die "CLOUDFLARE_API_TOKEN is not set — non-interactive CI cannot log in; add it as a repository secret"
        fi
        warn "CLOUDFLARE_API_TOKEN is not set — falling back to interactive 'wrangler login' credentials"
    fi

    for worker in "${WORKERS[@]}"; do
        [[ -f "${WORKERS_DIR}/${worker}/wrangler.toml" ]] ||
            die "missing ${WORKERS_DIR}/${worker}/wrangler.toml"
    done
    log "wrangler config check OK (${WORKERS_DIR})"
fi

# ---------------------------------------------------------------------------
# 1. Optional remote D1 migration (analytics).
# ---------------------------------------------------------------------------

if (( MIGRATE_DB )); then
    step "Applying D1 migrations to '${ANALYTICS_DB_NAME}' (remote)"
    run_in_dir "${WORKERS_DIR}/${ANALYTICS_WORKER}" \
        "${WRAP[@]}" d1 migrations apply "$ANALYTICS_DB_NAME" --remote
fi

# ---------------------------------------------------------------------------
# 2. Deploy the selected workers, each from its own directory.
# ---------------------------------------------------------------------------

step "Deploying workers${ONLY:+ (only: ${ONLY})}"
for worker in "${WORKERS[@]}"; do
    if [[ -n "$ONLY" && "$worker" != "$ONLY" ]]; then
        continue
    fi
    run_in_dir "${WORKERS_DIR}/${worker}" "${WRAP[@]}" deploy
done

# ---------------------------------------------------------------------------
# 3. Secrets reminder — commands only; this script never touches the values.
# ---------------------------------------------------------------------------

step "Required secrets (set once per worker; values are never echoed here)"
log "analytics-ping: ${WRAP[*]} secret put STATS_TOKEN    # run from infra/workers/analytics-ping"
log "pro-relay:      ${WRAP[*]} secret put PRO_RELAY_TOKEN # run from infra/workers/pro-relay"
if (( ! DRY_RUN )); then
    log "(cd infra/workers/analytics-ping && ${WRAP[*]} secret put STATS_TOKEN)"
    log "(cd infra/workers/pro-relay && ${WRAP[*]} secret put PRO_RELAY_TOKEN)"
fi

step "Done"
if (( DRY_RUN )); then
    log "dry run complete — no workers were deployed."
else
    log "deployed: ${ONLY:-${WORKERS[*]}} (${MIGRATE_DB:+D1 migrated, }secrets untouched)"
fi
