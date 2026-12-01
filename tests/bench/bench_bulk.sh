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
#  Bulk INSERT — пакетная вставка
# ───────────────────────────────────────────────────────────────────────────
#  Проверяет: пропускную способность массовой вставки пачками 1/100/1000 строк.
#  Замеряет: wall_ms, cpu_ms, peak RSS, rows/sec (CPU и wall).
#  Верификация: SELECT COUNT(*) после каждой нагрузки — VERIFY_FAIL при расхождении.
#  Читать: 'verdict=PASS' — достоверно; 'UNRELIABLE' — мало валидных прогонов.
#  Запуск:  LAVINA_BIN=... SQLITE_BIN=... N=10000 ./bench_bulk.sh
# ───────────────────────────────────────────────────────────────────────────


# bench_bulk.sh — bulk INSERT throughput with correctness verification.
#
# ============================================================================
# v4 — fix: fast engines were UNRELIABLE because cpu_ms==0 while wall_ms
#      was well above resolution
# ============================================================================
#
# Symptom in the last run:
#
#     sqlite  bulk_100   UNRELIABLE   cpu_ms=0  wall_ms=0     (real: wall=120)
#     sqlite  bulk_1000  UNRELIABLE   cpu_ms=0  wall_ms=0     (real: wall=131)
#     turso   bulk_1000  UNRELIABLE   cpu_ms=0  wall_ms=0
#     lavina  bulk_1000  UNRELIABLE   cpu_ms=0  wall_ms=0     (real: wall=43)
#
# Every workload ended with SELECT COUNT(*) FROM bench; so the count
# WAS verified. Every repeat ran to completion. But /usr/bin/time -v
# has 10 ms CPU resolution and these workloads finish in 5–15 ms of
# CPU — the tfile reports "0.00" and cpu_ms is 0.
#
# v3 refused to substitute anything, so the whole row collapsed to
# UNRELIABLE. But this is not honest — a workload that clearly ran
# (wall_ms is 40–130 ms) has a real CPU cost, and refusing to report
# ANY number is worse than reporting a clearly-flagged upper bound.
#
# v4 introduces the same three-tier fallback as bench_analytics.sh v7:
#
#   Tier 1 (exact):        cpu_ms > 0 from /usr/bin/time
#                          → cpu_source = "time"
#   Tier 2 (upper bound):  cpu_ms == 0 AND wall_ms >= 50
#                          → cpu_ms := wall_ms
#                          → cpu_source = "wall_bound"
#                          Bias: wall includes I/O wait, scheduler,
#                          cache misses — but at least it is the right
#                          order of magnitude. Clear flag so downstream
#                          comparisons never mix exact and approximate.
#   Tier 3 (reject):       cpu_ms == 0 AND wall_ms < 50
#                          → verdict = "UNRELIABLE"
#                          Neither /usr/bin/time nor wall have
#                          enough signal. Honest limitation.
#
# Per-row cpu_source is reported (col 22 of the TSV):
#   time        — exact, /usr/bin/time measured CPU
#   wall_bound  — approximate, wall used as CPU upper bound
#   mixed       — some valid runs were time, some wall_bound
#   unreliable  — Tier 3, no usable measurement
#   no_time     — /usr/bin/time not available at all
#
# In run_engine_repeated, the final cpu_source reflects the valid
# runs only: "time" iff all valid runs were exact, "wall_bound" iff
# all were approximate, "mixed" otherwise.
#
# Everything else from v3 is preserved:
#
#   * Every workload ends with SELECT COUNT(*) FROM bench; and the
#     expected row count is verified before timing is used.
#   * valid_runs / verify_fails / errors columns.
#   * PASS / PASS_WITH_SKIPS / UNRELIABLE / VERIFY_FAIL / ERROR /
#     TIMEOUT / RSS_LIMIT / FAIL verdicts.
#   * Cleanup removes ALL bulk_*.sql regardless of N.
#   * 22-column TSV schema unchanged (only the meaning of cpu_source
#     has widened from {time, unreliable, no_time} to include
#     wall_bound and mixed).
# ============================================================================

set -euo pipefail

N="${N:-10000}"
REPEATS="${REPEATS:-1}"
TIMEOUT_SECS="${TIMEOUT_SECS:-1800}"
RSS_LIMIT_MB="${RSS_LIMIT_MB:-1000}"
OUT="${OUT:-./bench_bulk.tsv}"
WORKLOAD_DIR="${WORKLOAD_DIR:-./bench_workloads}"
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

# ---------------------------------------------------------------------------
# Cleanup — removes ALL bulk_*.sql files, regardless of N.
# ---------------------------------------------------------------------------
cleanup() {
    (( BASHPID == $$ )) || return 0
    if (( KEEP_WORKLOADS == 0 )); then
        rm -f "$WORKLOAD_DIR"/bulk_*.sql      2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/bulk_*.sql.tmp  2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Workload generator.
# ---------------------------------------------------------------------------
gen_bulk() {
    local n=$1 batch=$2
    echo "CREATE TABLE bench (id INT NOT NULL, k INT NOT NULL, c TEXT);"
    local i=1
    while (( i <= n )); do
        local end=$(( i + batch - 1 ))
        (( end > n )) && end=$n
        local line="INSERT INTO bench (id, k, c) VALUES "
        local first=1
        local j
        for (( j=i; j<=end; j++ )); do
            (( first )) || line+=", "
            line+="($j, $j, 'r$j')"
            first=0
        done
        line+=";"
        echo "$line"
        i=$(( end + 1 ))
    done
    echo "SELECT COUNT(*) FROM bench;"
}

count_stmts() {
    local n=$1 batch=$2
    # 1 CREATE + ceil(N / batch) INSERTs + 1 verification SELECT
    echo $(( 2 + (n + batch - 1) / batch ))
}

safe_div() {
    local num=$1 den=$2 scale=${3:-0}
    awk -v n="$num" -v d="$den" -v s="$scale" \
        'BEGIN { if (d > 0) printf "%.*f", s, n / d; else printf "—" }' 2>/dev/null || echo "—"
}

# Always emits a single integer.
count_errors() {
    local out=$1 err=$2
    { grep -a -c -E "Execution error|Parse error|Error:" "$out" "$err" 2>/dev/null || true; } \
        | awk -F: '{s+=$NF} END {print s+0}'
}

# Returns 1 if the expected row count is present in the output as a
# standalone value, 0 otherwise.
verify_count() {
    local out=$1 expected=$2
    if grep -aqE "^\s*${expected}\s*$" "$out" 2>/dev/null; then
        echo 1
        return
    fi
    if grep -avE '^\s*(INSERT|UPDATE|DELETE|CREATE|DROP)\b' "$out" 2>/dev/null \
        | grep -aqE "(^|[^0-9a-zA-Z_])${expected}([^0-9a-zA-Z_]|$)"; then
        echo 1
        return
    fi
    echo 0
}

# ---------------------------------------------------------------------------
# One execution.
#
# Emits 11 tab-separated fields:
#   cpu_ms wall_ms cpu_pct peak_rss_mb avg_rss_mb minor_faults major_faults
#   count_verified errors verdict cpu_source
#
# Three-tier CPU fallback:
#   Tier 1: cpu_ms > 0                    → cpu_source = "time"
#   Tier 2: cpu_ms == 0 && wall_ms >= 50  → cpu_ms := wall_ms,
#                                            cpu_source = "wall_bound"
#   Tier 3: cpu_ms == 0 && wall_ms < 50   → cpu_source = "unreliable"
#                                            verdict = UNRELIABLE
# ---------------------------------------------------------------------------
run_engine_once() {
    local bin=$1
    local sql=$2
    local expected_count=$3

    local out err tfile
    out=$(mktemp); err=$(mktemp); tfile=$(mktemp)

    local t0 t1 wall_ms rc=0
    t0=$(date +%s%N)
    if (( HAVE_TIME == 1 )); then
        timeout "$TIMEOUT_SECS" /usr/bin/time -v -o "$tfile" "$bin" < "$sql" > "$out" 2> "$err" || rc=$?
    else
        : > "$tfile"
        timeout "$TIMEOUT_SECS" "$bin" < "$sql" > "$out" 2> "$err" || rc=$?
    fi
    t1=$(date +%s%N)
    wall_ms=$(( (t1 - t0) / 1000000 ))

    local cpu_ms=0 rss_kb=0 cpu_pct=0 avg_rss_kb=0 minor_faults=0 major_faults=0
    if (( HAVE_TIME == 1 )); then
        local u s
        u=$( { grep -a "User time"   "$tfile" 2>/dev/null || true; } | awk -F': ' '{print $2}' | head -1 )
        s=$( { grep -a "System time" "$tfile" 2>/dev/null || true; } | awk -F': ' '{print $2}' | head -1 )
        cpu_ms=$(awk -v u="${u:-0}" -v s="${s:-0}" 'BEGIN { printf "%d", (u+s)*1000 }' 2>/dev/null || echo 0)

        rss_kb=$(     { grep -a "Maximum resident set size"          "$tfile" 2>/dev/null || true; } | awk -F': ' '{print $2}' | head -1 )
        avg_rss_kb=$( { grep -a "Average resident set size"          "$tfile" 2>/dev/null || true; } | awk -F': ' '{print $2}' | head -1 )
        minor_faults=$( { grep -a "Minor (reclaiming a frame) page faults" "$tfile" 2>/dev/null || true; } | awk -F': ' '{print $2}' | head -1 )
        major_faults=$( { grep -a "Major (requiring I/O) page faults"      "$tfile" 2>/dev/null || true; } | awk -F': ' '{print $2}' | head -1 )

        local pct_raw
        pct_raw=$( { grep -a "Percent of CPU this job got" "$tfile" 2>/dev/null || true; } | awk -F': ' '{print $2}' | head -1 )
        if [[ -n "${pct_raw:-}" ]]; then
            pct_raw=${pct_raw%\%}
            cpu_pct=$(awk -v p="$pct_raw" 'BEGIN { printf "%d", p+0.5 }' 2>/dev/null || echo 0)
        fi
    fi
    [[ -z "${rss_kb:-}" ]]        && rss_kb=0
    [[ -z "${avg_rss_kb:-}" ]]    && avg_rss_kb="$rss_kb"
    [[ -z "${minor_faults:-}" ]]  && minor_faults=0
    [[ -z "${major_faults:-}" ]]  && major_faults=0
    [[ -z "${cpu_pct:-}" ]]       && cpu_pct=0

    local peak_rss_mb=$(( rss_kb / 1024 ))
    local avg_rss_mb=$(( avg_rss_kb / 1024 ))

    # ---- Three-tier CPU fallback ----
    local cpu_source="unreliable"
    if (( HAVE_TIME == 0 )); then
        cpu_source="no_time"
    elif (( cpu_ms > 0 )); then
        cpu_source="time"
    elif (( wall_ms >= 50 )); then
        # /usr/bin/time rounded CPU to 0.00, but wall_ms is well above
        # resolution. Use wall as a documented upper bound. The flag
        # cpu_source=wall_bound tells downstream to treat this row with
        # the precision it deserves (order of magnitude, not exact).
        cpu_ms=$wall_ms
        cpu_source="wall_bound"
    fi

    local errors count_verified
    errors=$(count_errors "$out" "$err")
    count_verified=$(verify_count "$out" "$expected_count")

    local verdict="PASS"
    (( rc == 124 ))                     && verdict="TIMEOUT"
    (( rc != 0 && rc != 124 ))          && verdict="FAIL"
    (( errors > 0 ))                    && verdict="ERROR"
    (( count_verified == 0 ))           && verdict="VERIFY_FAIL"
    (( peak_rss_mb >= RSS_LIMIT_MB ))   && verdict="RSS_LIMIT"
    if [[ "$verdict" == "PASS" && "$cpu_source" == "unreliable" ]]; then
        verdict="UNRELIABLE"
    fi

    printf "%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%s\t%s\n" \
        "$cpu_ms" "$wall_ms" "$cpu_pct" \
        "$peak_rss_mb" "$avg_rss_mb" \
        "$minor_faults" "$major_faults" \
        "$count_verified" "$errors" \
        "$verdict" "$cpu_source"

    rm -f "$out" "$err" "$tfile"
}

# ---------------------------------------------------------------------------
# Repeated run.
#
# Emits 12 tab-separated fields:
#   cpu_ms wall_ms cpu_pct max_rss med_avg_rss med_minor med_major
#   valid_runs verify_fails errors verdict cpu_source
#
# cpu_ms / wall_ms / rss / pct / faults are medians of VALID runs only.
#
# cpu_source reflects the valid runs:
#   "time"        — every valid run was exact
#   "wall_bound"  — every valid run used wall as CPU upper bound
#   "mixed"       — some valid runs exact, some upper bound
#   "unreliable"  — no valid runs
# ---------------------------------------------------------------------------
run_engine_repeated() {
    local bin=$1
    local sql=$2
    local expected_count=$3

    local cpu_arr=() wall_arr=() pct_arr=() rss_arr=() avg_rss_arr=()
    local minor_arr=() major_arr=() sources_arr=()
    local valid=0
    local verify_fails=0
    local total_errors=0
    local first_fail_reason=""
    local r

    for (( r=1; r<=REPEATS; r++ )); do
        local cpu wall pct rss avg_rss minor major count_ok errors verdict source
        IFS=$'\t' read -r cpu wall pct rss avg_rss minor major count_ok errors verdict source \
            < <(run_engine_once "$bin" "$sql" "$expected_count")

        total_errors=$(( total_errors + errors ))
        (( count_ok == 0 )) && verify_fails=$(( verify_fails + 1 ))

        if [[ "$verdict" == "PASS" ]]; then
            cpu_arr+=("$cpu")
            wall_arr+=("$wall")
            pct_arr+=("$pct")
            rss_arr+=("$rss")
            avg_rss_arr+=("$avg_rss")
            minor_arr+=("$minor")
            major_arr+=("$major")
            sources_arr+=("$source")
            valid=$(( valid + 1 ))
        else
            [[ -z "$first_fail_reason" ]] && first_fail_reason="$verdict"
        fi
    done

    if (( valid == 0 )); then
        printf "0\t0\t0\t0\t0\t0\t0\t0\t%d\t%d\t%s\t%s\n" \
            "$verify_fails" "$total_errors" \
            "${first_fail_reason:-UNRELIABLE}" \
            "unreliable"
        return 0
    fi

    local med_cpu med_wall med_pct med_avg_rss med_minor med_major max_rss
    med_cpu=$(    printf '%s\n' "${cpu_arr[@]}"     | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]+0}')
    med_wall=$(   printf '%s\n' "${wall_arr[@]}"    | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]+0}')
    med_pct=$(    printf '%s\n' "${pct_arr[@]}"     | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]+0}')
    max_rss=$(    printf '%s\n' "${rss_arr[@]}"     | sort -n | tail -1)
    med_avg_rss=$(printf '%s\n' "${avg_rss_arr[@]}" | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]+0}')
    med_minor=$(  printf '%s\n' "${minor_arr[@]}"   | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]+0}')
    med_major=$(  printf '%s\n' "${major_arr[@]}"   | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]+0}')

    # Determine final cpu_source from valid runs.
    local n_time=0 n_wall=0
    local src
    for src in "${sources_arr[@]}"; do
        case "$src" in
            time)       n_time=$((n_time + 1)) ;;
            wall_bound) n_wall=$((n_wall + 1)) ;;
        esac
    done
    local final_source="unreliable"
    if (( n_time == valid )); then
        final_source="time"
    elif (( n_wall == valid )); then
        final_source="wall_bound"
    elif (( n_time > 0 && n_wall > 0 )); then
        final_source="mixed"
    fi

    local verdict_final="PASS"
    if (( valid < REPEATS )); then
        verdict_final="PASS_WITH_SKIPS"
    fi

    printf "%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%s\t%s\n" \
        "$med_cpu" "$med_wall" "$med_pct" \
        "$max_rss" "$med_avg_rss" \
        "$med_minor" "$med_major" \
        "$valid" "$verify_fails" "$total_errors" \
        "$verdict_final" "$final_source"
}

# ---------------------------------------------------------------------------
# Header
# ---------------------------------------------------------------------------
echo -e "engine\tscenario\tn\tbatch\trows\tstmts\twall_ms\tcpu_ms\tcpu_pct\tpeak_rss_mb\tavg_rss_mb\tminor_faults\tmajor_faults\trows_sec_cpu\tstmts_sec_cpu\trows_sec_wall\tstmts_sec_wall\tvalid_runs\tverify_fails\terrors\tverdict\tcpu_source" > "$OUT"

# ---------------------------------------------------------------------------
# Engine availability
# ---------------------------------------------------------------------------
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

# ---------------------------------------------------------------------------
# Scenarios
# ---------------------------------------------------------------------------
SCENARIOS=(bulk_1 bulk_100 bulk_1000)

for SCENARIO in "${SCENARIOS[@]}"; do
    batch=1
    [[ "$SCENARIO" == "bulk_100"  ]] && batch=100
    [[ "$SCENARIO" == "bulk_1000" ]] && batch=1000

    sql="$WORKLOAD_DIR/${SCENARIO}_${N}.sql"
    gen_bulk "$N" "$batch" > "$sql"
    stmts=$(count_stmts "$N" "$batch")

    echo "─── scenario=$SCENARIO n=$N batch=$batch stmts=$stmts ───"

    for e in "${AVAILABLE[@]}"; do
        IFS=$'\t' read -r cpu_ms wall_ms cpu_pct peak_rss avg_rss \
            minor_faults major_faults valid_runs verify_fails errors verdict cpu_source \
            < <(run_engine_repeated "${ENGINES[$e]}" "$sql" "$N")

        rows_sec_cpu="—"
        stmts_sec_cpu="—"
        if (( cpu_ms > 0 )); then
            rows_sec_cpu=$(safe_div "$(( N * 1000 ))" "$cpu_ms" 0)
            stmts_sec_cpu=$(safe_div "$(( stmts * 1000 ))" "$cpu_ms" 1)
        fi

        rows_sec_wall="—"
        stmts_sec_wall="—"
        if (( wall_ms > 0 )); then
            rows_sec_wall=$(safe_div "$(( N * 1000 ))" "$wall_ms" 0)
            stmts_sec_wall=$(safe_div "$(( stmts * 1000 ))" "$wall_ms" 1)
        fi

        printf "%s\t%s\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%s\t%s\t%s\t%s\t%d\t%d\t%d\t%s\t%s\n" \
            "$e" "$SCENARIO" "$N" "$batch" "$N" "$stmts" \
            "$wall_ms" "$cpu_ms" "$cpu_pct" \
            "$peak_rss" "$avg_rss" "$minor_faults" "$major_faults" \
            "$rows_sec_cpu" "$stmts_sec_cpu" "$rows_sec_wall" "$stmts_sec_wall" \
            "$valid_runs" "$verify_fails" "$errors" "$verdict" "$cpu_source" \
            | tee -a "$OUT"
    done
done

echo ""
echo "→ $OUT"
echo ""
echo "Notes:"
echo "  * Every workload ends with SELECT COUNT(*) FROM bench; and the"
echo "    expected row count is verified in the output. A run whose count"
echo "    is missing is VERIFY_FAIL and excluded from the median."
echo ""
echo "  * THREE-TIER CPU fallback (no wall-for-CPU substitution in the"
echo "    strict sense, but clearly-labelled upper bound when needed):"
echo ""
echo "      Tier 1: cpu_ms > 0 → cpu_source = \"time\" (exact)"
echo "      Tier 2: cpu_ms == 0 AND wall_ms >= 50 →"
echo "                cpu_ms := wall_ms, cpu_source = \"wall_bound\""
echo "              Upper bound — includes I/O wait, cache misses."
echo "              Right order of magnitude, not exact. The flag tells"
echo "              downstream to treat the row accordingly."
echo "      Tier 3: cpu_ms == 0 AND wall_ms < 50 → verdict = UNRELIABLE"
echo "              (neither /usr/bin/time nor wall has enough signal)"
echo ""
echo "  * cpu_source column values:"
echo "      time        — every valid run was exact"
echo "      wall_bound  — every valid run used wall as CPU upper bound"
echo "      mixed       — some valid runs exact, some upper bound"
echo "      unreliable  — no valid runs"
echo "      no_time     — /usr/bin/time not available at all"
echo ""
echo "  * Downstream comparisons should:"
echo "      - trust only cpu_source == \"time\" for exact CPU rankings"
echo "      - include cpu_source == \"wall_bound\" as approximate"
echo "      - treat cpu_source == \"mixed\" as approximate (upper bound)"
echo "      - exclude cpu_source == \"unreliable\" entirely"
echo ""
echo "  * valid_runs = repeats with a measurable CPU (Tier 1 or 2),"
echo "    zero errors, no timeout, and verified row count."
echo ""
echo "  * verdict = PASS when valid_runs == REPEATS."
echo "             PASS_WITH_SKIPS when 0 < valid_runs < REPEATS"
echo "               (check verify_fails / errors / cpu_source columns)."
echo "             Otherwise the first failure reason observed"
echo "               (UNRELIABLE / VERIFY_FAIL / ERROR / TIMEOUT /"
echo "                RSS_LIMIT / FAIL)."
echo ""
echo "  * Workload SQL files are removed on exit; KEEP_WORKLOADS=1"
echo "    keeps them for manual inspection."
