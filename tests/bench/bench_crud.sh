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
#  CRUD — базовые операции
# ───────────────────────────────────────────────────────────────────────────
#  Проверяет: INSERT/UPDATE/DELETE по первичному ключу и точечный SELECT.
#  Замеряет: CPU и wall на 10 000 строк, RSS, ops/sec.
#  Верификация: итоговый COUNT(*) должен совпасть с ожидаемым.
#  Читать: сравнивайте ops_sec_cpu между движками; VERIFY_FAIL — баг в движке.
#  Запуск:  LAVINA_BIN=... SQLITE_BIN=... N=10000 ./bench_crud.sh
# ───────────────────────────────────────────────────────────────────────────


# bench_crud.sh — CRUD throughput with correctness verification.
#
# ============================================================================
# v6 — two fixes:
#   (a) BASHPID guard in cleanup() — EXIT trap was inherited by pipe
#       subshells and deleted workload files mid-run
#   (b) turso added to ENGINES — it was never included here
# ============================================================================

set -Eeuo pipefail
trap 'echo "ERROR at line $LINENO: $BASH_COMMAND" >&2' ERR

N="${N:-10000}"
REPEATS="${REPEATS:-1}"
TIMEOUT_SECS="${TIMEOUT_SECS:-1800}"
RSS_LIMIT_MB="${RSS_LIMIT_MB:-1000}"
OUT="${OUT:-./bench_crud.tsv}"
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

cleanup() {
    (( BASHPID == $$ )) || return 0
    if (( KEEP_WORKLOADS == 0 )); then
        rm -f "$WORKLOAD_DIR"/crud_*.sql           2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/crud_*.sql.tmp       2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/insert_seq_*.sql     2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/point_select_*.sql   2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/update_point_*.sql   2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/delete_point_*.sql   2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# ===========================================================================
# Workload generation
# ===========================================================================

gen_create() {
    echo "CREATE TABLE bench (id INT NOT NULL, k INT NOT NULL, c TEXT);"
}

gen_insert_batch() {
    local start=$1 end=$2
    local line="INSERT INTO bench (id, k, c) VALUES "
    local first=1 i
    for (( i=start; i<=end; i++ )); do
        (( first )) || line+=", "
        line+="($i, $i, 'r$i')"
        first=0
    done
    line+=";"
    echo "$line"
}

gen_seed() {
    local n=$1
    local i=1
    while (( i <= n )); do
        local end=$(( i + 999 ))
        (( end > n )) && end=$n
        gen_insert_batch "$i" "$end"
        i=$(( end + 1 ))
    done
}

gen_setup_sql() {
    local scenario=$1 n=$2
    gen_create
    case "$scenario" in
        insert_seq)   : ;;
        *)            gen_seed "$n" ;;
    esac
}

gen_scenario_ops_sql() {
    local scenario=$1 n=$2
    local i
    case "$scenario" in
        insert_seq)
            for (( i=1; i<=n; i++ )); do
                echo "INSERT INTO bench (id, k, c) VALUES ($i, $i, 'r$i');"
            done
            ;;
        point_select)
            for (( i=1; i<=n; i++ )); do
                echo "SELECT c FROM bench WHERE id = $i;"
            done
            ;;
        update_point)
            for (( i=1; i<=n; i++ )); do
                echo "UPDATE bench SET c = 'u$i' WHERE id = $i;"
            done
            ;;
        delete_point)
            for (( i=1; i<=n; i++ )); do
                echo "DELETE FROM bench WHERE id = $i;"
            done
            ;;
    esac
}

gen_verify_sql() {
    local scenario=$1
    case "$scenario" in
        insert_seq|point_select)
            echo "SELECT 'VCHECK', COUNT(*) FROM bench;"
            ;;
        update_point)
            echo "SELECT 'VCHECK', c FROM bench WHERE id = 1;"
            ;;
        delete_point)
            echo "SELECT 'VCHECK', COUNT(*) FROM bench;"
            ;;
    esac
}

expected_for() {
    local scenario=$1 n=$2
    case "$scenario" in
        insert_seq)   echo "$n" ;;
        point_select) echo "$n|r1" ;;
        update_point) echo "u1" ;;
        delete_point) echo "0" ;;
    esac
}

# ===========================================================================
# Helpers
# ===========================================================================

count_errors() {
    local out=$1 err=$2
    { grep -a -c -E "Execution error|Parse error|Error:" "$out" "$err" 2>/dev/null || true; } \
        | awk -F: '{s+=$NF} END {print s+0}'
}

extract_cpu_rss() {
    local tfile=$1
    local cpu_ms=0 rss_kb=0
    if (( HAVE_TIME == 1 )) && [[ -s "$tfile" ]]; then
        local u s
        u=$( { grep -a "User time"   "$tfile" 2>/dev/null || true; } | awk -F': ' '{print $2}' | head -1 )
        s=$( { grep -a "System time" "$tfile" 2>/dev/null || true; } | awk -F': ' '{print $2}' | head -1 )
        rss_kb=$( { grep -a "Maximum resident set size" "$tfile" 2>/dev/null || true; } | awk -F': ' '{print $2}' | head -1 )
        cpu_ms=$(awk -v u="${u:-0}" -v s="${s:-0}" 'BEGIN { printf "%d", (u+s)*1000 }' 2>/dev/null || echo 0)
    fi
    rss_kb=${rss_kb:-0}
    cpu_ms=${cpu_ms:-0}
    printf '%d %d' "$cpu_ms" "$(( rss_kb / 1024 ))"
}

median_of() {
    printf '%s\n' "$@" | sort -n | awk '{a[NR]=$1} END{ if(NR==0) print 0; else print a[int((NR+1)/2)]+0 }'
}

verify_output() {
    local out=$1 expectations=$2
    if ! grep -aq "VCHECK" "$out" 2>/dev/null; then
        echo 0
        return
    fi
    local part
    local IFS='|'
    for part in $expectations; do
        [[ -z "$part" ]] && continue
        if ! grep -aqE "(^|[^a-zA-Z0-9_])${part}([^a-zA-Z0-9_]|$)" "$out" 2>/dev/null; then
            echo 0
            return
        fi
    done
    echo 1
}

# ===========================================================================
# One measured execution.
# ===========================================================================
MEAS_CPU=0
MEAS_WALL=0
MEAS_RSS=0
MEAS_ERRORS=0
MEAS_VERIFIED=0
MEAS_RC=0

run_measured() {
    local bin=$1
    local sql=$2
    local expectations=$3

    local out err tfile
    out=$(mktemp); err=$(mktemp); tfile=$(mktemp)

    local t0 t1 rc=0
    t0=$(date +%s%N)
    if (( HAVE_TIME == 1 )); then
        timeout "$TIMEOUT_SECS" /usr/bin/time -v -o "$tfile" "$bin" < "$sql" > "$out" 2> "$err" || rc=$?
    else
        : > "$tfile"
        timeout "$TIMEOUT_SECS" "$bin" < "$sql" > "$out" 2> "$err" || rc=$?
    fi
    t1=$(date +%s%N)

    MEAS_WALL=$(( (t1 - t0) / 1000000 ))
    MEAS_RC=$rc

    local cpu_rss=""
    cpu_rss=$(extract_cpu_rss "$tfile") || cpu_rss=""
    MEAS_CPU=0
    MEAS_RSS=0
    if [[ -n "$cpu_rss" ]]; then
        IFS=' ' read -r MEAS_CPU MEAS_RSS <<<"$cpu_rss" || { MEAS_CPU=0; MEAS_RSS=0; }
    fi
    MEAS_CPU=${MEAS_CPU:-0}
    MEAS_RSS=${MEAS_RSS:-0}

    MEAS_ERRORS=$(count_errors "$out" "$err")
    MEAS_ERRORS=${MEAS_ERRORS:-0}

    if [[ -n "$expectations" ]]; then
        MEAS_VERIFIED=$(verify_output "$out" "$expectations")
    else
        MEAS_VERIFIED=1
    fi
    MEAS_VERIFIED=${MEAS_VERIFIED:-0}

    rm -f "$out" "$err" "$tfile"
}

# ===========================================================================
# Scenario driver for one engine.
# ===========================================================================
run_scenario_for_engine() {
    local engine=$1
    local bin=$2
    local scenario=$3
    local setup_file=$4
    local scenario_file=$5
    local stmts=$6
    local expectations=$7

    local setup_cpu=0
    if [[ -n "$setup_file" && -s "$setup_file" ]]; then
        run_measured "$bin" "$setup_file" ""
        setup_cpu=$MEAS_CPU
    fi

    local cpu_arr=() wall_arr=() rss_arr=()
    local valid=0 vfail=0 errs_total=0 timeout=0
    local first_fail=""
    local r

    for (( r=1; r<=REPEATS; r++ )); do
        run_measured "$bin" "$scenario_file" "$expectations"

        errs_total=$(( errs_total + MEAS_ERRORS ))
        (( MEAS_VERIFIED == 0 )) && vfail=$(( vfail + 1 ))
        (( MEAS_RC == 124 ))    && timeout=$(( timeout + 1 ))

        local scen_cpu=$(( MEAS_CPU - setup_cpu ))

        if (( MEAS_RC == 0 && MEAS_ERRORS == 0 && MEAS_VERIFIED == 1 && scen_cpu > 0 )); then
            cpu_arr+=("$scen_cpu")
            wall_arr+=("$MEAS_WALL")
            rss_arr+=("$MEAS_RSS")
            valid=$(( valid + 1 ))
        else
            if [[ -z "$first_fail" ]]; then
                if   (( MEAS_RC == 124 ));           then first_fail="TIMEOUT"
                elif (( MEAS_RC != 0 ));             then first_fail="FAIL"
                elif (( MEAS_ERRORS > 0 ));          then first_fail="ERROR"
                elif (( MEAS_VERIFIED == 0 ));       then first_fail="VERIFY_FAIL"
                elif (( scen_cpu <= 0 ));            then first_fail="UNRELIABLE"
                fi
            fi
        fi
    done

    local scen_cpu_med=0 wall_med=0 rss_med=0
    if (( valid > 0 )); then
        scen_cpu_med=$(median_of "${cpu_arr[@]}")
        wall_med=$(median_of "${wall_arr[@]}")
        rss_med=$(median_of "${rss_arr[@]}")
    fi

    local ops_sec="—"
    if (( scen_cpu_med > 0 )); then
        ops_sec=$(awk -v n="$stmts" -v ms="$scen_cpu_med" 'BEGIN{ printf "%.1f", n*1000/ms }')
    fi

    local verdict="PASS"
    (( timeout   > 0 )) && verdict="TIMEOUT"
    (( errs_total > 0 )) && [[ "$verdict" == "PASS" ]] && verdict="ERROR"
    (( vfail     > 0 )) && [[ "$verdict" == "PASS" ]] && verdict="VERIFY_FAIL"
    (( rss_med >= RSS_LIMIT_MB )) && verdict="RSS_LIMIT"

    if (( valid == 0 )); then
        if [[ "$verdict" == "PASS" ]]; then
            verdict="${first_fail:-UNRELIABLE}"
        fi
    elif (( valid < REPEATS )); then
        verdict="PASS_WITH_SKIPS"
    fi

    printf "%s\t%s\t%d\t%d\t%d\t%d\t%d\t%s\t%d\t%d\t%d\t%d\t%s\n" \
        "$engine" "$scenario" "$N" "$stmts" \
        "$scen_cpu_med" "$wall_med" "$setup_cpu" "$ops_sec" \
        "$rss_med" "$valid" "$vfail" "$errs_total" "$verdict"
}

# ===========================================================================
# Main
# ===========================================================================
echo -e "engine\tscenario\tn\tstmts\tscenario_cpu_ms\tscenario_wall_ms\tsetup_cpu_ms\tops_sec_cpu\trss_mb\tvalid_runs\tverify_fails\terrors\tverdict" > "$OUT"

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

SCENARIOS=(insert_seq point_select update_point delete_point)

for SCENARIO in "${SCENARIOS[@]}"; do
    setup_file="$WORKLOAD_DIR/crud_setup_${SCENARIO}_${N}.sql"
    scenario_file="$WORKLOAD_DIR/crud_scenario_${SCENARIO}_${N}.sql"

    gen_setup_sql "$SCENARIO" "$N" > "$setup_file"
    {
        gen_setup_sql "$SCENARIO" "$N"
        gen_scenario_ops_sql "$SCENARIO" "$N"
        gen_verify_sql "$SCENARIO"
    } > "$scenario_file"

    stmts=$N
    expectations=$(expected_for "$SCENARIO" "$N")

    echo "─── scenario=$SCENARIO n=$N stmts=$stmts repeats=$REPEATS ───"

    for e in "${AVAILABLE[@]}"; do
        run_scenario_for_engine "$e" "${ENGINES[$e]}" "$SCENARIO" \
            "$setup_file" "$scenario_file" "$stmts" "$expectations" \
            | tee -a "$OUT" || true
    done
done

echo ""
echo "→ $OUT"
echo ""
echo "Notes:"
echo "  * scenario_cpu_ms = pass2_cpu - pass1_cpu. NO wall-for-CPU substitution."
echo "  * Every scenario is verified; a repeat that fails verification is"
echo "    excluded from the median and reported in verify_fails."
echo "  * valid_runs = repeats with measurable CPU and verified output."
echo "    A row is only trustworthy when valid_runs == REPEATS and"
echo "    verdict == PASS."
echo "  * Engines: lavina, sqlite, duckdb, turso (all SQLite-compatible"
echo "    syntax for these CRUD scenarios)."
echo "  * Workload SQL files are removed on exit; KEEP_WORKLOADS=1 keeps them."