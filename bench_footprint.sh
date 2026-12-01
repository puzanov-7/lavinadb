#!/usr/bin/env bash
# bench_footprint.sh — architectural footprint: cold start, binary size, idle RSS.
#
# What this script measures (facts, not claims):
#   * binary size    — stat on the executable
#   * cold start     — wall-clock ms to the first prompt on empty workload
#                      (measured by timing an empty stdin: startup + teardown)
#   * idle RSS       — max RSS reached when running `SELECT 1;`
#
# Strategic claim (target, not a guarantee):
#   "Async-first → fast start, small binary, low RSS."
#   This benchmark is the measurement against that target. Compare the
#   columns side-by-side with sqlite3 (and duckdb, when installed). The
#   MVP build may not yet beat every incumbent — that's what these numbers
#   are for: a factual baseline that roadmap work can be judged against.
#
# Repetition: cold start is repeated START_REPEATS times, median is used.
# Binary size and idle RSS are single-shot (RSS from /usr/bin/time -v).
set -euo pipefail

START_REPEATS="${START_REPEATS:-5}"
OUT="${OUT:-./bench_footprint.tsv}"
WORKLOAD_DIR="${WORKLOAD_DIR:-./bench_workloads}"
RSS_LIMIT_MB="${RSS_LIMIT_MB:-1000}"
KEEP_WORKLOADS="${KEEP_WORKLOADS:-0}"

mkdir -p "$WORKLOAD_DIR"

LAVINA_BIN="${LAVINA_BIN:-./target/release/lavina}"
SQLITE_BIN="${SQLITE_BIN:-sqlite3}"
DUCKDB_BIN="${DUCKDB_BIN:-duckdb}"

HAVE_TIME=0
if command -v /usr/bin/time >/dev/null 2>&1 && /usr/bin/time -v true >/dev/null 2>&1; then
    HAVE_TIME=1
fi

# ---------------------------------------------------------------------------
# Workload cleanup — remove only this script's files, then try rmdir.
# Never `rm -rf "$WORKLOAD_DIR"`: WORKLOAD_DIR may point at a user path.
# Set KEEP_WORKLOADS=1 to preserve files for debugging.
# ---------------------------------------------------------------------------
cleanup() {
    if (( KEEP_WORKLOADS == 0 )); then
        rm -f "$WORKLOAD_DIR"/empty.sql 2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/footprint_idle.sql 2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# File size in bytes; prints 0 if stat unavailable.
file_size_bytes() {
    local p=$1
    if SIZE=$(stat -c %s "$p" 2>/dev/null); then
        echo "$SIZE"
    elif SIZE=$(stat -f %z "$p" 2>/dev/null); then
        echo "$SIZE"
    else
        echo 0
    fi
}

# Resolve path of an engine (handles PATH lookup for `sqlite3` etc).
resolve_bin() {
    local b=$1
    if [[ -x "$b" ]]; then echo "$b"; return; fi
    command -v "$b" 2>/dev/null || true
}

# Median of a stream of integers on stdin.
median_of() {
    sort -n | awk '{a[NR]=$1} END{ if(NR==0) print 0; else print a[int((NR+1)/2)] }'
}

# Cold-start timing: measure wall-clock of an empty run. That covers
# process spawn + library init + (for REPL engines) prompt + EOF teardown.
# It is NOT a query latency — we don't want SQL work here.
cold_start_ms() {
    local bin=$1
    local empty="$WORKLOAD_DIR/empty.sql"
    : > "$empty"
    local t0 t1
    t0=$(date +%s%N)
    timeout 60 "$bin" < "$empty" > /dev/null 2> /dev/null || true
    t1=$(date +%s%N)
    echo $(( (t1 - t0) / 1000000 ))
}

# Idle RSS after `SELECT 1;`. Uses /usr/bin/time -v when available,
# otherwise returns -1 (unknown).
idle_rss_mb() {
    local bin=$1
    local probe="$WORKLOAD_DIR/footprint_idle.sql"
    echo "SELECT 1;" > "$probe"
    if (( HAVE_TIME == 1 )); then
        local tfile out err rc=0
        tfile=$(mktemp); out=$(mktemp); err=$(mktemp)
        timeout 60 /usr/bin/time -v -o "$tfile" "$bin" < "$probe" > "$out" 2> "$err" || rc=$?
        local rss_kb
        rss_kb=$(grep -a "Maximum resident set size" "$tfile" | awk -F': ' '{print $2}' | head -1 || echo 0)
        rm -f "$tfile" "$out" "$err"
        [[ -z "$rss_kb" ]] && rss_kb=0
        echo $(( rss_kb / 1024 ))
    else
        echo -1
    fi
}

echo -e "engine\tbin_path\tbin_bytes\tbin_mb\tcold_start_ms_median\tidle_rss_mb\tverdict" > "$OUT"

declare -A ENGINES=(
    ["lavina"]="$LAVINA_BIN"
    ["sqlite"]="$SQLITE_BIN"
    ["duckdb"]="$DUCKDB_BIN"
)

AVAILABLE=()
for e in "${!ENGINES[@]}"; do
    resolved=$(resolve_bin "${ENGINES[$e]}")
    if [[ -n "$resolved" ]]; then
        ENGINES[$e]="$resolved"
        AVAILABLE+=("$e")
    else
        echo "skip: $e not found (${ENGINES[$e]})" >&2
    fi
done

if (( ${#AVAILABLE[@]} == 0 )); then
    echo "ERROR: no engines available" >&2
    exit 1
fi

for e in "${AVAILABLE[@]}"; do
    bin="${ENGINES[$e]}"
    bytes=$(file_size_bytes "$bin")
    mb=$(awk -v b="$bytes" 'BEGIN{ printf "%.2f", b/1048576 }')

    samples=()
    for (( r=1; r<=START_REPEATS; r++ )); do
        samples+=("$(cold_start_ms "$bin")")
    done
    median_start=$(printf '%s\n' "${samples[@]}" | median_of)

    rss=$(idle_rss_mb "$bin")

    verdict="PASS"
    (( rss >= RSS_LIMIT_MB )) && verdict="RSS_LIMIT"
    (( median_start == 0 )) && verdict="FAIL"

    printf "%s\t%s\t%d\t%s\t%d\t%d\t%s\n" \
        "$e" "$bin" "$bytes" "$mb" "$median_start" "$rss" "$verdict" \
        | tee -a "$OUT"
done

echo ""
echo "→ $OUT"
echo ""
echo "Notes:"
echo "  * cold_start_ms_median = median of $START_REPEATS empty-stdin runs."
echo "  * idle_rss_mb = -1 means /usr/bin/time -v unavailable (verdict still PASS)."
echo "  * bin_bytes = on-disk size, as built. The release profile in Cargo.toml"
echo "    currently sets strip = \"none\" (symbol-rich builds); a stripped"
echo "    build (strip = \"debuginfo\" or \"symbols\") would be smaller on disk."
echo "  * Workload SQL files removed on exit; set KEEP_WORKLOADS=1 to keep."
echo ""
echo "Interpretation:"
echo "  * This script reports facts only. Compare columns side-by-side:"
echo "      - cold_start_ms_median : lower is better"
echo "      - bin_mb               : lower is better"
echo "      - idle_rss_mb          : lower is better (-1 = unknown)"
echo "  * The strategic claim ('async-first → faster start, smaller binary,"
echo "    lower RSS') is a target. On the current MVP build, the numbers may"
echo "    not yet beat every incumbent — that's what these measurements are"
echo "    for: a factual baseline that roadmap work can be judged against."
echo "  * Roadmap items that would move these numbers:"
echo "      - current_thread tokio runtime + lazy tracing/dotenvy init"
echo "        (fewer syscalls and worker threads at startup)"
echo "      - strip = \"debuginfo\" in [profile.release] (smaller binary)"