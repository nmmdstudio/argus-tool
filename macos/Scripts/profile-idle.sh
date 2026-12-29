#!/usr/bin/env bash
#
# profile-idle.sh — idle CPU/RAM profiler for the Argus macOS app.
#
# Samples `%cpu` and `rss` of one process via `ps -o %cpu=,rss= -p <pid>`,
# aggregates with awk (no jq/bc), and evaluates against the idle budgets
# from ARCHITECTURE.md §1: avg CPU ≤ 1.5 % and peak RSS ≤ 50 MB.
#
# Exit codes: 0 = within budget, 1 = budget exceeded (or sampling failed),
#             2 = usage error.
#
# Usage:
#   ./profile-idle.sh [--process <name>] [--pid <pid>] [--samples <N>]
#       [--interval <sec>] [--max-cpu <pct>] [--max-ram-mb <mb>]
#       [--json] [--dry-run] [--help]
#
# Flags:
#   --process <name>   process name to profile (default: Argus)
#   --pid <pid>        profile this PID instead of resolving by name
#   --samples <N>      number of samples (default: 30)
#   --interval <sec>   seconds between samples (default: 1)
#   --max-cpu <pct>    budget: average CPU % (default: 1.5)
#   --max-ram-mb <mb>  budget: peak RSS in MB (default: 50)
#   --json             machine-readable JSON output instead of the summary
#   --dry-run          validate arguments and run the sample math on
#                      synthetic data — no live process required
#   --help             this help
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Helpers (set -e discipline: never `[[ ... ]] && cmd`; always if/then)
# ---------------------------------------------------------------------------

DRY_RUN=0
JSON=0

log()       { printf '==> %s\n' "$*"; }
die()       { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
die_usage() { printf 'ERROR: %s\n\n' "$*" >&2; usage; exit 2; }

usage() {
    grep '^#' "$0" | sed 's/^# \{0,1\}//' | tail -n +2
}

is_uint() {
    if [[ $1 =~ ^[0-9]+$ ]]; then return 0; else return 1; fi
}

is_num() {
    if [[ $1 =~ ^[0-9]+([.][0-9]+)?$ ]]; then return 0; else return 1; fi
}

# ---------------------------------------------------------------------------
# Defaults (idle budgets: ARCHITECTURE.md §1 — < 1.5% CPU, < 50 MB RAM)
# ---------------------------------------------------------------------------

PROCESS=Argus
PID=
SAMPLES=30
INTERVAL=1
MAX_CPU=1.5
MAX_RAM_MB=50

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

while (( $# )); do
    case $1 in
        --process)    shift; PROCESS=${1:?--process requires a value} ;;
        --pid)        shift; PID=${1:?--pid requires a value} ;;
        --samples)    shift; SAMPLES=${1:?--samples requires a value} ;;
        --interval)   shift; INTERVAL=${1:?--interval requires a value} ;;
        --max-cpu)    shift; MAX_CPU=${1:?--max-cpu requires a value} ;;
        --max-ram-mb) shift; MAX_RAM_MB=${1:?--max-ram-mb requires a value} ;;
        --json)       JSON=1 ;;
        --dry-run)    DRY_RUN=1 ;;
        -h|--help)    usage; exit 0 ;;
        *)            die_usage "unknown flag: $1" ;;
    esac
    shift
done

# ---------------------------------------------------------------------------
# Validation (runs in --dry-run too)
# ---------------------------------------------------------------------------

if ! is_uint "$SAMPLES"; then die_usage "--samples must be a positive integer (got: ${SAMPLES})"; fi
if [ "$SAMPLES" -lt 1 ]; then die_usage "--samples must be at least 1 (got: ${SAMPLES})"; fi
if ! is_num "$INTERVAL"; then die_usage "--interval must be a number (got: ${INTERVAL})"; fi
if ! is_num "$MAX_CPU"; then die_usage "--max-cpu must be a number (got: ${MAX_CPU})"; fi
if ! is_num "$MAX_RAM_MB"; then die_usage "--max-ram-mb must be a number (got: ${MAX_RAM_MB})"; fi
if [ -n "$PID" ]; then
    if ! is_uint "$PID"; then die_usage "--pid must be a positive integer (got: ${PID})"; fi
fi

# ---------------------------------------------------------------------------
# Target resolution (skipped in --dry-run — no live process needed)
# ---------------------------------------------------------------------------

if (( DRY_RUN )); then
    : # synthetic path below
elif [ -n "$PID" ]; then
    if ! ps -p "$PID" >/dev/null 2>&1; then
        die "no process with pid ${PID}"
    fi
else
    pids=$(pgrep -x "$PROCESS" || true)
    # The Xcode app target is named ArgusApp while the product family is Argus;
    # resolve the suffixed binary when the bare name finds nothing.
    if [ -z "$pids" ]; then
        pids=$(pgrep -x "${PROCESS}App" || true)
        if [ -n "$pids" ]; then
            log "note: no process named '${PROCESS}'; profiling '${PROCESS}App'"
            PROCESS="${PROCESS}App"
        fi
    fi
    if [ -z "$pids" ]; then
        die "no running process named '${PROCESS}' (or '${PROCESS}App') — start the app or pass --pid"
    fi
    PID=$(printf '%s\n' "$pids" | head -n 1)
    if [ "$(printf '%s\n' "$pids" | grep -c .)" -gt 1 ]; then
        log "note: multiple '${PROCESS}' processes; profiling the lowest pid (${PID})"
    fi
fi

# ---------------------------------------------------------------------------
# Sampling: one "<%cpu> <rss_kb>" line per sample.
# ---------------------------------------------------------------------------

SAMPLE_LINES=

if (( DRY_RUN )); then
    # Synthetic series (plausible idle numbers) so the aggregation, budget
    # math, and JSON paths all execute without a live process.
    i=0
    while [ "$i" -lt "$SAMPLES" ]; do
        pair=$(awk -v i="$i" 'BEGIN { printf "%.2f %d", 0.2 + (i % 5) * 0.15, 30000 + (i % 7) * 64 }')
        SAMPLE_LINES="${SAMPLE_LINES}${pair}
"
        i=$((i + 1))
    done
else
    log "sampling pid ${PID} (${PROCESS}): ${SAMPLES} samples × ${INTERVAL}s"
    n=0
    while [ "$n" -lt "$SAMPLES" ]; do
        line=$(ps -o %cpu=,rss= -p "$PID" 2>/dev/null || true)
        if [ -z "$line" ]; then
            die "process ${PID} exited during sampling (after ${n} samples)"
        fi
        SAMPLE_LINES="${SAMPLE_LINES}${line}
"
        n=$((n + 1))
        if [ "$n" -lt "$SAMPLES" ]; then
            sleep "$INTERVAL"
        fi
    done
fi

# ---------------------------------------------------------------------------
# Aggregation (awk only) + budget evaluation:
#   pass = avg_cpu_pct <= max_cpu AND peak_ram_mb <= max_ram_mb
# ---------------------------------------------------------------------------

AGGREGATE=$(printf '%s\n' "$SAMPLE_LINES" | awk \
    -v budgetCpu="$MAX_CPU" -v budgetRam="$MAX_RAM_MB" '
    NF < 2 { next }
    {
        n++
        cpu = $1 + 0
        rssMB = $2 / 1024.0
        sumCpu += cpu
        sumRam += rssMB
        if (n == 1 || cpu > peakCpu) { peakCpu = cpu }
        if (n == 1 || rssMB > peakRam) { peakRam = rssMB }
    }
    END {
        if (n == 0) { print "NO_SAMPLES"; exit 0 }
        avgCpu = sumCpu / n
        avgRam = sumRam / n
        pass = (avgCpu <= budgetCpu && peakRam <= budgetRam) ? "1" : "0"
        printf "%.2f %.2f %.2f %.2f %s\n", avgCpu, peakCpu, avgRam, peakRam, pass
    }')

if [ "$AGGREGATE" = "NO_SAMPLES" ]; then
    die "no samples collected"
fi
read -r AVG_CPU MAX_CPU_SEEN AVG_RAM PEAK_RAM PASS <<<"$AGGREGATE"

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------

if (( JSON )); then
    printf '{"process":"%s","pid":%s,"samples":%s,"interval_sec":%s' \
        "$PROCESS" "${PID:-0}" "$SAMPLES" "$INTERVAL"
    printf ',"avg_cpu_pct":%s,"max_cpu_pct":%s,"avg_ram_mb":%s,"peak_ram_mb":%s' \
        "$AVG_CPU" "$MAX_CPU_SEEN" "$AVG_RAM" "$PEAK_RAM"
    printf ',"max_cpu_pct_budget":%s,"max_ram_mb_budget":%s,"dry_run":%s' \
        "$MAX_CPU" "$MAX_RAM_MB" "$DRY_RUN"
    if [ "$PASS" = "1" ]; then
        printf ',"pass":true}\n'
    else
        printf ',"pass":false}\n'
    fi
else
    log "${PROCESS} (pid ${PID:-synthetic}) — ${SAMPLES} samples × ${INTERVAL}s"
    printf '    CPU  avg %s%% · peak %s%%   (budget: avg ≤ %s%%)\n' "$AVG_CPU" "$MAX_CPU_SEEN" "$MAX_CPU"
    printf '    RAM  avg %s MB · peak %s MB   (budget: peak ≤ %s MB)\n' "$AVG_RAM" "$PEAK_RAM" "$MAX_RAM_MB"
fi

if [ "$PASS" = "1" ]; then
    if (( ! JSON )); then log "PASS — within idle budgets"; fi
    exit 0
fi

if (( ! JSON )); then log "FAIL — idle budget exceeded"; fi
exit 1
