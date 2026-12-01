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
#  Time-to-first-query
# ───────────────────────────────────────────────────────────────────────────
#  Проверяет: время от запуска процесса до первого результата.
#  Замеряет: ttfq_p50/p95/max в миллисекундах.
#  Верификация: результат запроса == ожидаемый.
#  Читать: TTFQ критичен для CLI/embedded; 10-20 мс — хорошо.
#  Запуск:  LAVINA_BIN=... ./bench_ttfq.sh
# ───────────────────────────────────────────────────────────────────────────


# Copyright (c) 2026 KVANTT LLC (INN 5024262519, OGRN 1265000044748).
# Author: Puzanov Andrey Anatolyevich <cp@lavinadb.com>.
# Contact: cp@lavinadb.com · www.lavinadb.com
# Watermark: v0.0 @ 12.11.2026.
#
# ============================================================================
# bench_ttfq.sh — time-to-first-useful-query (TTFQ).
# ============================================================================
#
# v2 changes vs v1:
#
#   1. SECONDARY SIDECAR IN run_all.sh §10 SCHEMA.
#
#      v1 emitted a single 12-column TSV:
#          engine, metric, n, batch, samples_target, samples_valid,
#          ttfq_p50_ms, ttfq_p95_ms, ttfq_max_ms, verify_status,
#          errors, verdict
#
#      run_all.sh §10 emits a 4-column TSV for TTFQ:
#          engine, repeat, ttfq_ms, verdict
#
#      The dynamic report (§14 → compute_winners) reads column 3 of every
#      row in bench_ttfq.tsv matching the engine name and takes its
#      median. On a v1 standalone file, column 3 is `n` (workload size,
#      constant) — the report therefore gets a meaningless "TTFQ median"
#      equal to N, which is not the TTFQ at all.
#
#      v2 still emits the detailed 12-column file at $OUT, AND emits a
#      second sidecar at ${OUT%.tsv}.median.tsv that matches §10 exactly:
#
#          engine   repeat   ttfq_ms   verdict
#          lavina   1        14        PASS
#          lavina   2        12        PASS
#          ...
#
#      One row per VALID sample of the metric=trivial run (spawn +
#      SELECT 'TTFQ_TRIVIAL', 1 — the same workload §10 measures with
#      `SELECT 1;`). Workload samples are NOT written to the sidecar:
#      they answer a different question ("how fast is spawn+first useful
#      aggregate") and would silently skew the "time-to-first-query"
#      median if mixed in.
#
#   2. WORKFLOW NOTE (see "Notes" at the bottom of the script's output).
#
#      For use with run_all.sh's dynamic report:
#          cp bench_ttfq.median.tsv evidence/bench_ttfq.tsv
#      The detailed $OUT file is for human analysis and is NOT consumed
#      by compute_winners — it is deliberately NOT the file the report
#      reads, because §10 writes its own bench_ttfq.tsv and the two must
#      not collide.
#
#   3. PRESERVED FROM v1:
#
#      * coproc-driven single long-lived process per sample (no fork-
#        exec-exit per measurement; measures what the user actually
#        waits for — spawn + engine init + query + result round-trip).
#      * stdbuf -oL where available (line-buffered stdout so markers
#        appear as soon as the engine writes them).
#      * Verification: the marker line must contain the marker AND the
#        expected values (COUNT/N, SUM/N*(N+1)/2) on the SAME line, and
#        must NOT end in ';' (that would be a shell echo of the SQL, not
#        a result row).
#      * Two metrics per engine: trivial (spawn + trivial query) and
#        workload (spawn + N inserts + first aggregate).
#      * No wall-for-CPU substitution anywhere — TTFQ is inherently a
#        wall-time measurement, and the number of VALID samples is
#        reported explicitly so the reader knows the reliability of the
#        median.
#      * p50 / p95 / max aggregated over valid samples; verdict PASS /
#        PASS_WITH_SKIPS / UNRELIABLE / VERIFY_FAIL / TIMEOUT.
#      * cleanup trap, KEEP_WORKLOADS, WORKLOAD_DIR layout, engine
#        availability check.
#
# ============================================================================
# Output schema
# ============================================================================
#   $OUT (detailed, 12 columns, unchanged from v1):
#       engine, metric, n, batch, samples_target, samples_valid,
#       ttfq_p50_ms, ttfq_p95_ms, ttfq_max_ms, verify_status, errors,
#       verdict
#
#   ${OUT%.tsv}.median.tsv (sidecar, 4 columns, matches §10):
#       engine, repeat, ttfq_ms, verdict
#
#       Every VALID sample of the trivial metric becomes one row; the
#       `repeat` column is the 1-based index of that sample within the
#       metric's run. Only `trivial` samples are written — the workload
#       metric stays in the detailed file only.
#
# ============================================================================

set -euo pipefail

if [[ -f "$HOME/.cargo/env" ]]; then source "$HOME/.cargo/env"; fi
export PATH="$HOME/.local/bin:$HOME/.turso:$PATH"

N="${N:-10000}"
BATCH="${BATCH:-1000}"
TTFQ_REPEATS="${TTFQ_REPEATS:-5}"
TTFQ_TIMEOUT="${TTFQ_TIMEOUT:-60}"
OUT="${OUT:-./bench_ttfq.tsv}"
WORKLOAD_DIR="${WORKLOAD_DIR:-./bench_workloads}"
KEEP_WORKLOADS="${KEEP_WORKLOADS:-0}"

# Sidecar path: same directory and basename as $OUT, `.median.tsv` suffix.
# If OUT does not end in `.tsv`, append `.median.tsv` to the whole name.
if [[ "$OUT" == *.tsv ]]; then
    SIDECAR="${OUT%.tsv}.median.tsv"
else
    SIDECAR="${OUT}.median.tsv"
fi

mkdir -p "$WORKLOAD_DIR"

LAVINA_BIN="${LAVINA_BIN:-./target/release/lavina}"
SQLITE_BIN="${SQLITE_BIN:-sqlite3}"
DUCKDB_BIN="${DUCKDB_BIN:-/nonexistent}"
TURSO_BIN="${TURSO_BIN:-turso}"

HAVE_STDBUF=0
command -v stdbuf >/dev/null 2>&1 && HAVE_STDBUF=1

cleanup() {
    (( BASHPID == $$ )) || return 0
    if (( KEEP_WORKLOADS == 0 )); then
        rm -f "$WORKLOAD_DIR"/ttfq_*.sql 2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# ===========================================================================
# Workload SQL
# ===========================================================================

gen_trivial_sql() {
    echo "SELECT 'TTFQ_TRIVIAL', 1;"
}

gen_workload_sql() {
    local n=$1 batch=$2
    echo "CREATE TABLE bench (id INT NOT NULL, k INT NOT NULL, c TEXT);"
    local i=1
    while (( i <= n )); do
        local end=$(( i + batch - 1 ))
        (( end > n )) && end=$n
        local line="INSERT INTO bench (id, k, c) VALUES "
        local first=1 j
        for (( j=i; j<=end; j++ )); do
            (( first )) || line+=", "
            line+="($j, $j, 'r$j')"
            first=0
        done
        line+=";"
        echo "$line"
        i=$(( end + 1 ))
    done
    echo "SELECT 'TTFQ_WORKLOAD', COUNT(*), SUM(k) FROM bench;"
}

# ===========================================================================
# Percentile / median helpers (ceil p*N, same convention as bench_analytics)
# ===========================================================================
median_of() {
    printf '%s\n' "$@" | sort -n | awk '{a[NR]=$1} END{ if(NR==0) print 0; else print a[int((NR+1)/2)]+0 }'
}

pct_of() {
    local p=$1
    shift
    printf '%s\n' "$@" | sort -n | awk -v p="$p" '
        { a[NR]=$1 }
        END {
            if (NR == 0) { print 0; exit }
            idx = int(p * NR + 0.999999)
            if (idx < 1)  idx = 1
            if (idx > NR) idx = NR
            print a[idx]+0
        }'
}

max_of() { printf '%s\n' "$@" | sort -n | tail -1; }

# ===========================================================================
# Globals populated by run_ttfq_sample / run_ttfq_metric
# ===========================================================================
TTFQ_MS="—"
TTFQ_VERIFIED=0
TTFQ_REASON="spawn_fail"

# Valid sample times (ms) from the most recent run_ttfq_metric call.
# Populated in loop order, so index 0 is the first valid sample, index 1
# the second, and so on. Callers that want to emit per-sample sidecar rows
# read this array after the function returns.
TTFQ_VALID_SAMPLES=()

# ===========================================================================
# One TTFQ sample.
#
# Spawns the engine via coproc, writes $sql to stdin, blocks until the
# marker appears on stdout (or timeout / process death), measures the
# wall time, verifies the marker line, kills the process.
#
# Result written to global TTFQ_* variables:
#   TTFQ_MS       — measured wall time in ms, or "—" on failure
#   TTFQ_VERIFIED — 1 if the marker line contained the expected values
#   TTFQ_REASON   — "ok" / "timeout" / "died" / "verify_fail" / "spawn_fail"
# ===========================================================================
run_ttfq_sample() {
    local bin=$1
    local sql_file=$2
    local marker=$3
    local expected_first=$4    # e.g. "1" for trivial, "10000" for workload
    local expected_second=$5   # e.g. "" for trivial, "50005000" for workload

    TTFQ_MS="—"
    TTFQ_VERIFIED=0
    TTFQ_REASON="spawn_fail"

    if (( HAVE_STDBUF == 1 )); then
        coproc ENGINE { exec stdbuf -oL "$bin"; } 2>/dev/null
    else
        coproc ENGINE { exec "$bin"; } 2>/dev/null
    fi
    local pid=$ENGINE_PID
    if [[ -z "$pid" ]] || ! kill -0 "$pid" 2>/dev/null; then
        return 1
    fi

    local t0 t1
    t0=$(date +%s%N)

    # Write the workload SQL. For large workloads this may block until the
    # engine consumes input; that blocking time IS part of the measurement
    # and is exactly what we want to capture.
    if ! cat "$sql_file" >&"${ENGINE[1]}" 2>/dev/null; then
        TTFQ_REASON="died"
        exec {ENGINE[1]}>&- 2>/dev/null || true
        kill -TERM "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        return 1
    fi

    # Wait for the marker.
    local found=0
    local marker_line=""
    local start_ts=$(date +%s)
    local line

    while true; do
        if ! kill -0 "$pid" 2>/dev/null; then
            TTFQ_REASON="died"
            break
        fi
        if IFS= read -r -t 1 line <&"${ENGINE[0]}" 2>/dev/null; then
            if [[ "$line" == *"$marker"* && "$line" != *";" ]]; then
                marker_line="$line"
                found=1
                break
            fi
        fi
        if (( $(date +%s) - start_ts >= TTFQ_TIMEOUT )); then
            TTFQ_REASON="timeout"
            break
        fi
    done

    t1=$(date +%s%N)

    # Close stdin, let engine exit (or kill after 2s), reap.
    exec {ENGINE[1]}>&- 2>/dev/null || true
    local wait_start=$(date +%s)
    while kill -0 "$pid" 2>/dev/null && (( $(date +%s) - wait_start < 2 )); do
        sleep 0.05
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null || true
        sleep 0.2
        kill -KILL "$pid" 2>/dev/null || true
    fi
    wait "$pid" 2>/dev/null || true

    if (( found == 0 )); then
        return 1
    fi

    # Verify marker line contains the expected values.
    local verified=1
    if [[ -n "$expected_first" ]]; then
        if ! grep -qE "(^|[^0-9])${expected_first}([^0-9]|$)" <<<"$marker_line"; then
            verified=0
        fi
    fi
    if [[ -n "$expected_second" ]]; then
        if ! grep -qE "(^|[^0-9])${expected_second}([^0-9]|$)" <<<"$marker_line"; then
            verified=0
        fi
    fi

    TTFQ_MS=$(( (t1 - t0) / 1000000 ))
    TTFQ_VERIFIED=$verified
    if (( verified == 1 )); then
        TTFQ_REASON="ok"
    else
        TTFQ_REASON="verify_fail"
    fi
    return 0
}

# ===========================================================================
# Repeated sample driver. Emits one TSV row.
#
# Also populates the global TTFQ_VALID_SAMPLES array with the individual
# valid per-sample measurements (in order), so callers can emit a per-
# sample sidecar file without re-measuring.
# ===========================================================================
run_ttfq_metric() {
    local engine=$1
    local bin=$2
    local metric=$3
    local n=$4
    local batch=$5
    local sql_file=$6
    local marker=$7
    local expected_first=$8
    local expected_second=$9

    TTFQ_VALID_SAMPLES=()

    local valid=0
    local vfail=0
    local timeout_hits=0
    local died_hits=0
    local spawn_hits=0
    local r

    for (( r=1; r<=TTFQ_REPEATS; r++ )); do
        run_ttfq_sample "$bin" "$sql_file" "$marker" "$expected_first" "$expected_second" || true

        case "$TTFQ_REASON" in
            ok)
                TTFQ_VALID_SAMPLES+=("$TTFQ_MS")
                valid=$(( valid + 1 ))
                ;;
            verify_fail) vfail=$(( vfail + 1 )) ;;
            timeout)     timeout_hits=$(( timeout_hits + 1 )) ;;
            died)        died_hits=$(( died_hits + 1 )) ;;
            *)           spawn_hits=$(( spawn_hits + 1 )) ;;
        esac
    done

    local p50="—" p95="—" pmax="—"
    if (( valid > 0 )); then
        p50=$(median_of "${TTFQ_VALID_SAMPLES[@]}")
        p95=$(pct_of 0.95 "${TTFQ_VALID_SAMPLES[@]}")
        pmax=$(max_of "${TTFQ_VALID_SAMPLES[@]}")
    fi

    local verify_status="verified"
    if (( valid == 0 )); then
        if (( timeout_hits > 0 )); then
            verify_status="timeout"
        elif (( died_hits > 0 )); then
            verify_status="process_died"
        elif (( vfail > 0 )); then
            verify_status="verify_fail"
        elif (( spawn_hits > 0 )); then
            verify_status="spawn_fail"
        else
            verify_status="unknown"
        fi
    elif (( vfail > 0 )); then
        verify_status="partial_verify_fail"
    fi

    local verdict="PASS"
    if (( valid == 0 )); then
        verdict="UNRELIABLE"
        if (( timeout_hits > 0 )); then
            verdict="TIMEOUT"
        elif (( vfail > 0 )); then
            verdict="VERIFY_FAIL"
        fi
    elif (( valid < TTFQ_REPEATS )); then
        verdict="PASS_WITH_SKIPS"
    fi

    local errors=$(( vfail + timeout_hits + died_hits + spawn_hits ))

    printf "%s\t%s\t%d\t%d\t%d\t%d\t%s\t%s\t%s\t%s\t%d\t%s\n" \
        "$engine" "$metric" "$n" "$batch" \
        "$TTFQ_REPEATS" "$valid" \
        "$p50" "$p95" "$pmax" \
        "$verify_status" "$errors" "$verdict"
}

# ===========================================================================
# Main
# ===========================================================================
echo -e "engine\tmetric\tn\tbatch\tsamples_target\tsamples_valid\tttfq_p50_ms\tttfq_p95_ms\tttfq_max_ms\tverify_status\terrors\tverdict" > "$OUT"
echo -e "engine\trepeat\tttfq_ms\tverdict" > "$SIDECAR"

declare -A ENGINES=(
    ["lavina"]="$LAVINA_BIN"
    ["sqlite"]="$SQLITE_BIN"
    ["duckdb"]="$DUCKDB_BIN"
    ["turso"]="$TURSO_BIN"
)

AVAILABLE=()
for e in "${!ENGINES[@]}"; do
    if command -v "${ENGINES[$e]}" >/dev/null 2>&1 || [[ -x "${ENGINES[$e]}" ]]; then
        AVAILABLE+=("$e")
    else
        echo "skip: $e not found (${ENGINES[$e]})" >&2
    fi
done

if (( ${#AVAILABLE[@]} == 0 )); then
    echo "ERROR: no engines available" >&2
    exit 1
fi

TRIVIAL_SQL="$WORKLOAD_DIR/ttfq_trivial.sql"
WORKLOAD_SQL="$WORKLOAD_DIR/ttfq_workload_${N}.sql"

gen_trivial_sql > "$TRIVIAL_SQL"
gen_workload_sql "$N" "$BATCH" > "$WORKLOAD_SQL"

EXPECTED_COUNT=$N
EXPECTED_SUM=$(( N * (N + 1) / 2 ))

for e in "${AVAILABLE[@]}"; do
    # ---- trivial ---------------------------------------------------------
    echo "─── engine=$e metric=trivial repeats=$TTFQ_REPEATS ───"
    run_ttfq_metric "$e" "${ENGINES[$e]}" "trivial" 0 0 \
        "$TRIVIAL_SQL" "TTFQ_TRIVIAL" "1" "" | tee -a "$OUT"

    # Emit per-sample rows to the §10-compatible sidecar. Only the trivial
    # metric goes into the sidecar — the workload metric answers a different
    # question (spawn + first useful aggregate) and would skew the "time to
    # first query" median if mixed in.
    local_idx=0
    for sample_ms in "${TTFQ_VALID_SAMPLES[@]}"; do
        local_idx=$(( local_idx + 1 ))
        printf "%s\t%d\t%s\tPASS\n" "$e" "$local_idx" "$sample_ms" >> "$SIDECAR"
    done
    unset local_idx sample_ms

    # ---- workload --------------------------------------------------------
    echo "─── engine=$e metric=workload n=$N batch=$BATCH repeats=$TTFQ_REPEATS ───"
    run_ttfq_metric "$e" "${ENGINES[$e]}" "workload" "$N" "$BATCH" \
        "$WORKLOAD_SQL" "TTFQ_WORKLOAD" "$EXPECTED_COUNT" "$EXPECTED_SUM" | tee -a "$OUT"
done

echo ""
echo "→ $OUT          (detailed, 12 columns — for human analysis)"
echo "→ $SIDECAR      (4 columns, matches run_all.sh §10 — for compute_winners)"
echo ""
echo "Notes:"
echo "  * ttfq = time from immediately before the engine is spawned to the"
echo "    moment the marker appears on stdout. Exit cost is NOT included —"
echo "    the user does not wait for it. Engine is killed after the marker."
echo "  * metric=trivial  : spawn + SELECT 'TTFQ_TRIVIAL', 1;"
echo "  * metric=workload : spawn + CREATE + N inserts (batch=$BATCH) +"
echo "                      SELECT 'TTFQ_WORKLOAD', COUNT(*), SUM(k);"
echo "    This is the production story: startup PLUS the first useful result."
echo "  * Verification: the marker line must contain the marker AND"
echo "    COUNT/N AND SUM/N*(N+1)/2 on the SAME line, and must not end"
echo "    in ';' (which would be a shell echo of SQL, not a result)."
echo "  * samples_valid counts samples that produced a verified marker."
echo "    Medians are over valid samples only."
echo "  * A row is trustworthy when samples_valid == samples_target and"
echo "    verdict == PASS."
echo ""
echo "  * WORKFLOW: run_all.sh's dynamic report (§14 compute_winners) reads"
echo "    evidence/bench_ttfq.tsv expecting the 4-column schema"
echo "    (engine, repeat, ttfq_ms, verdict). The detailed $OUT file is"
echo "    NOT that schema, so do not copy it into evidence/ directly."
echo "    Use the sidecar instead:"
echo ""
echo "        cp $SIDECAR evidence/bench_ttfq.tsv"
echo ""
echo "    Or just run ./run_all.sh — its §10 inline measurement already"
echo "    produces evidence/bench_ttfq.tsv in the correct format, and this"
echo "    standalone script is only needed for cross-checking a specific"
echo "    build or comparing engines outside the standard suite."
echo ""
echo "  * The sidecar contains only the 'trivial' metric's valid samples,"
echo "    one row per sample. Repeat index is 1-based. Workload samples"
echo "    stay in $OUT only — they are not mixed into the TTFQ median"
echo "    that the report publishes."
echo ""
echo "  * To see the crossover between engines, compare ttfq_workload_ms"
echo "    at small N and large N. At small N, low-startup engines win."
echo "    At large N, high-throughput engines win."
echo "  * stdbuf -oL is used where available so markers appear as soon as"
echo "    the engine writes them (no block-buffering of the pipe)."