#!/usr/bin/env bash
#
# ═══════════════════════════════════════════════════════════════════════════
#  LAVINA — embedded SQL engine in safe Rust
#  Copyright (c) 2026 KVANTT LLC (ООО «КВАНТТ»)
#    INN 5024262519 · OGRN 1265000044748
#    Author: Puzanov Andrey Anatolyevich (Пузанов Андрей Анатольевич)
#    Contact: cp@lavinadb.com · www.lavinadb.com · квантъ.рф
#  Watermark: v0.0 @ 12.11.2026
#  License: Proprietary — evaluation only. Not for redistribution.
# ═══════════════════════════════════════════════════════════════════════════
#
# ───────────────────────────────────────────────────────────────────────────
#  Размер и cold start
# ───────────────────────────────────────────────────────────────────────────
#  Проверяет: размер бинарника и холодный старт.
#  Замеряет: bin_bytes, cold_start_ms (медиана), idle RSS.
#  Читать: важно для embedded/IoT; < 1 МБ и < 20 мс — отлично.
#  Запуск:  LAVINA_BIN=... ./bench_footprint.sh
# ───────────────────────────────────────────────────────────────────────────


set -euo pipefail

START_REPEATS="${START_REPEATS:-5}"
OUT="${OUT:-./bench_footprint.tsv}"
WORKLOAD_DIR="${WORKLOAD_DIR:-./bench_workloads}"
RSS_LIMIT_MB="${RSS_LIMIT_MB:-1000}"
KEEP_WORKLOADS="${KEEP_WORKLOADS:-0}"

mkdir -p "$WORKLOAD_DIR"

LAVINA_BIN="${LAVINA_BIN:-./target/release/lavina}"
SQLITE_BIN="${SQLITE_BIN:-sqlite3}"
DUCKDB_BIN="${DUCKDB_BIN:-/nonexistent}"
TURSO_BIN="${TURSO_BIN:-turso}"

HAVE_TIME=0
if command -v /usr/bin/time >/dev/null 2>&1 && /usr/bin/time -v true >/dev/null 2>&1; then
    HAVE_TIME=1
fi

cleanup() {
    (( BASHPID == $$ )) || return 0
    if (( KEEP_WORKLOADS == 0 )); then
        rm -f "$WORKLOAD_DIR"/empty.sql 2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/footprint_idle.sql 2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

file_size_bytes() {
    local p=$1
    if SIZE=$(stat -Lc %s "$p" 2>/dev/null); then
        echo "$SIZE"
    elif SIZE=$(stat -Lf %z "$p" 2>/dev/null); then
        echo "$SIZE"
    else
        echo 0
    fi
}

resolve_bin() {
    local b=$1
    if [[ -x "$b" ]]; then echo "$b"; return; fi
    command -v "$b" 2>/dev/null || true
}

median_of() {
    sort -n | awk '{a[NR]=$1} END{ if(NR==0) print 0; else print a[int((NR+1)/2)] }'
}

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

bin_responds() {
    local bin=$1
    local probe="$WORKLOAD_DIR/footprint_idle.sql"
    echo "SELECT 1;" > "$probe"
    echo "SELECT 1;" | timeout 5 "$bin" >/dev/null 2>&1
}

echo -e "engine\tbin_path\tbin_bytes\tbin_mb\tcold_start_ms_median\tidle_rss_mb\tverdict" > "$OUT"

declare -A ENGINES=(
    ["lavina"]="$LAVINA_BIN"
    ["sqlite"]="$SQLITE_BIN"
    ["duckdb"]="$DUCKDB_BIN"
    ["turso"]="$TURSO_BIN"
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
    if (( median_start == 0 )); then
        if ! bin_responds "$bin"; then
            verdict="FAIL"
        fi
    fi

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
echo "  * bin_bytes = on-disk size of the resolved target (symlinks followed via stat -Lc)."
echo "    The release profile in Cargo.toml sets strip = \"symbols\"; a differently"
echo "    stripped build would show a different size."
echo "  * Engines invoked via their PATH name (symlinks not resolved at exec time)."
echo "  * Workload SQL files removed on exit; set KEEP_WORKLOADS=1 to keep."
echo ""
echo "Interpretation:"
echo "  * This script reports facts only. Compare columns side-by-side:"
echo "      - cold_start_ms_median : lower is better"
echo "      - bin_mb               : lower is better"
echo "      - idle_rss_mb          : lower is better (-1 = unknown)"
echo "  * The strategic claim ('async-first → faster start, smaller binary,"
echo "    lower RSS') is a target. On the current public reference build, the numbers may"
echo "    not yet beat every incumbent — that's what these measurements are"
echo "    for: a factual baseline that roadmap work is judged against."
echo "  * Roadmap items that would move these numbers:"
echo "      - current_thread tokio runtime + lazy tracing/dotenvy init"
echo "        (fewer syscalls and worker threads at startup)"
echo "      - strip = \"debuginfo\" in [profile.release] (smaller binary)"
