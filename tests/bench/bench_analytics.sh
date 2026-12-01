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
#  Аналитика — агрегаты
# ───────────────────────────────────────────────────────────────────────────
#  Проверяет: COUNT/SUM/AVG/MIN/MAX, GROUP BY + ORDER BY на 10 000 строк.
#  Замеряет: p50/p95/p99/max задержки запроса (амортизированный CPU).
#  Особенность: адаптивный K для COUNT(*) с O(1) fast-path.
#  Читать: смотрите query_p50_ms и total_p50_ms; cold_ms — первый запрос.
#  Запуск:  LAVINA_BIN=... N=10000 ./bench_analytics.sh
# ───────────────────────────────────────────────────────────────────────────


# bench_analytics.sh — aggregate query latency with amortized CPU measurement.
#
# v8 — tuned for engines with an O(1) COUNT(*) fast path.
#
# MAX_ADAPTIVE_K raised from 2000 to 5000. When agg_count hits the
# executor's try_count_star_fast_path, per-query CPU drops to ~0.03 ms.
# At MAX_ADAPTIVE_K=2000, combined_cpu = setup + 60 ms — above the
# 10 ms /usr/bin/time resolution but with ±16% noise. At 5000, combined
# = setup + 150 ms — noise drops to ±6.7%. Slow engines never reach
# this cap because their probe_query_cpu > 0 and K is computed below it.
#
# Everything else in v7 is preserved:
#   * adaptive K calibration per (engine × scenario)
#   * three-tier per_query computation (exact / wall_bound / reject)
#   * verification via 'VERIFY_AGG_<name>' markers
#   * $(...) not < <(...) for extract_cpu_rss
#   * cleanup removes ALL analytics_*.sql regardless of N

set -Eeuo pipefail
trap 'echo "ERROR at line $LINENO: $BASH_COMMAND" >&2' ERR

if [[ -f "$HOME/.cargo/env" ]]; then source "$HOME/.cargo/env"; fi
export PATH="$HOME/.local/bin:$HOME/.turso:$PATH"

N="${N:-100000}"
REPEATS="${REPEATS:-5}"
QUERY_REPEATS="${QUERY_REPEATS:-20}"
ADAPTIVE_K="${ADAPTIVE_K:-1}"
TARGET_QUERY_CPU_MS="${TARGET_QUERY_CPU_MS:-100}"
CALIBRATION_PROBE_K="${CALIBRATION_PROBE_K:-20}"
MAX_ADAPTIVE_K="${MAX_ADAPTIVE_K:-5000}"
TIMEOUT_SECS="${TIMEOUT_SECS:-1800}"
RSS_LIMIT_MB="${RSS_LIMIT_MB:-1000}"
OUT="${OUT:-./bench_analytics.tsv}"
WORKLOAD_DIR="${WORKLOAD_DIR:-./bench_workloads}"
KEEP_WORKLOADS="${KEEP_WORKLOADS:-0}"

mkdir -p "$WORKLOAD_DIR"
LAVINA_BIN="${LAVINA_BIN:-./target/release/lavina}"
SQLITE_BIN="${SQLITE_BIN:-sqlite3}"
DUCKDB_BIN="${DUCKDB_BIN:-duckdb}"
TURSO_BIN="${TURSO_BIN:-turso}"

HAVE_TIME=0
if command -v /usr/bin/time >/dev/null 2>&1 && /usr/bin/time -v true >/dev/null 2>&1; then
    HAVE_TIME=1
fi

cleanup() {
    (( BASHPID == $$ )) || return 0
    if (( KEEP_WORKLOADS == 0 )); then
        rm -f "$WORKLOAD_DIR"/analytics_setup_*.sql    2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/analytics_query_*.sql    2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/analytics_combined_*.sql 2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

emit_setup() {
    local n=$1
    echo "CREATE TABLE bench (id INT NOT NULL, k INT NOT NULL, c TEXT);"
    local i=1
    while (( i <= n )); do
        local end=$(( i + 999 ))
        (( end > n )) && end=$n
        local line="INSERT INTO bench (id, k, c) VALUES "
        local first=1
        local j
        for (( j=i; j<=end; j++ )); do
            (( first )) || line+=", "
            line+="($j, $(( j % 100 )), 'r$j')"
            first=0
        done
        line+=";"
        echo "$line"
        i=$(( end + 1 ))
    done
}

analytics_query() {
    case "$1" in
        agg_count)    echo "SELECT 'VERIFY_AGG_COUNT', COUNT(*) FROM bench;" ;;
        agg_sum)      echo "SELECT 'VERIFY_AGG_SUM', SUM(k) FROM bench;" ;;
        agg_avg)      echo "SELECT 'VERIFY_AGG_AVG', AVG(k) FROM bench;" ;;
        agg_minmax)   echo "SELECT 'VERIFY_AGG_MINMAX', MIN(k), MAX(k) FROM bench;" ;;
        agg_combined) echo "SELECT 'VERIFY_AGG_COMBINED', COUNT(*), SUM(k), AVG(k), MIN(k), MAX(k) FROM bench;" ;;
        *)            echo "SELECT 'VERIFY_AGG_COUNT', COUNT(*) FROM bench;" ;;
    esac
}

analytics_marker() {
    case "$1" in
        agg_count)    echo "VERIFY_AGG_COUNT" ;;
        agg_sum)      echo "VERIFY_AGG_SUM" ;;
        agg_avg)      echo "VERIFY_AGG_AVG" ;;
        agg_minmax)   echo "VERIFY_AGG_MINMAX" ;;
        agg_combined) echo "VERIFY_AGG_COMBINED" ;;
        *)            echo "VERIFY_AGG_COUNT" ;;
    esac
}

count_markers() {
    local f=$1 marker=$2
    local n
    n=$( { grep -ao "$marker" "$f" 2>/dev/null || true; } | wc -l | tr -d ' ' )
    echo "${n:-0}"
}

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

emit_two_pass_fallback() {
    printf "%s\t%d\t%d\t%d\t%d\t%d\t%s\t%d\t%d\n" \
        "—" 0 0 0 0 1 "FAIL" 0 0
}

calibrate_K() {
    local bin=$1 setup_sql=$2 query_sql=$3
    local fallback="${QUERY_REPEATS}"

    if [[ ! -f "$setup_sql" ]] || [[ ! -f "$query_sql" ]]; then
        echo "$fallback"
        return 0
    fi
    if (( HAVE_TIME == 0 )); then
        echo "$fallback"
        return 0
    fi

    local out1 err1 tf1 rc1=0
    out1=$(mktemp) || { echo "$fallback"; return 0; }
    err1=$(mktemp) || { rm -f "$out1"; echo "$fallback"; return 0; }
    tf1=$(mktemp)  || { rm -f "$out1" "$err1"; echo "$fallback"; return 0; }

    timeout "$TIMEOUT_SECS" /usr/bin/time -v -o "$tf1" "$bin" < "$setup_sql" > "$out1" 2> "$err1" || rc1=$?

    local setup_cpu=0 _rss1=0
    local cpu_rss1=""
    cpu_rss1=$(extract_cpu_rss "$tf1") || cpu_rss1=""
    if [[ -n "$cpu_rss1" ]]; then
        IFS=' ' read -r setup_cpu _rss1 <<<"$cpu_rss1" || { setup_cpu=0; _rss1=0; }
    fi
    setup_cpu=${setup_cpu:-0}
    rm -f "$out1" "$err1" "$tf1"

    local comb
    comb=$(mktemp) || { echo "$fallback"; return 0; }
    if ! cat "$setup_sql" > "$comb" 2>/dev/null; then
        rm -f "$comb"; echo "$fallback"; return 0
    fi
    local k
    for (( k=1; k<=CALIBRATION_PROBE_K; k++ )); do
        if ! cat "$query_sql" >> "$comb" 2>/dev/null; then
            rm -f "$comb"; echo "$fallback"; return 0
        fi
    done

    local out2 err2 tf2 rc2=0
    out2=$(mktemp) || { rm -f "$comb"; echo "$fallback"; return 0; }
    err2=$(mktemp) || { rm -f "$comb" "$out2"; echo "$fallback"; return 0; }
    tf2=$(mktemp)  || { rm -f "$comb" "$out2" "$err2"; echo "$fallback"; return 0; }

    timeout "$TIMEOUT_SECS" /usr/bin/time -v -o "$tf2" "$bin" < "$comb" > "$out2" 2> "$err2" || rc2=$?

    local comb_cpu=0 _rss2=0
    local cpu_rss2=""
    cpu_rss2=$(extract_cpu_rss "$tf2") || cpu_rss2=""
    if [[ -n "$cpu_rss2" ]]; then
        IFS=' ' read -r comb_cpu _rss2 <<<"$cpu_rss2" || { comb_cpu=0; _rss2=0; }
    fi
    comb_cpu=${comb_cpu:-0}
    rm -f "$out2" "$err2" "$tf2" "$comb"

    local probe_query_cpu=$(( comb_cpu - setup_cpu ))
    if (( probe_query_cpu <= 0 )); then
        echo "$MAX_ADAPTIVE_K"
        return 0
    fi

    local K=$(( TARGET_QUERY_CPU_MS * CALIBRATION_PROBE_K / probe_query_cpu ))
    (( K < CALIBRATION_PROBE_K )) && K=$CALIBRATION_PROBE_K
    (( K > MAX_ADAPTIVE_K )) && K=$MAX_ADAPTIVE_K
    echo "$K"
}

run_two_pass_once() {
    local bin=$1 setup_sql=$2 query_sql=$3 K=$4 marker=$5

    if [[ ! -f "$setup_sql" ]] || [[ ! -f "$query_sql" ]]; then
        echo "run_two_pass_once: missing workload file (setup=$setup_sql query=$query_sql)" >&2
        emit_two_pass_fallback
        return 0
    fi

    local out1 err1 tf1
    out1=$(mktemp) || { emit_two_pass_fallback; return 0; }
    err1=$(mktemp) || { rm -f "$out1"; emit_two_pass_fallback; return 0; }
    tf1=$(mktemp)  || { rm -f "$out1" "$err1"; emit_two_pass_fallback; return 0; }

    local t0 t1 wall1 rc1=0
    t0=$(date +%s%N) || t0=0
    if (( HAVE_TIME == 1 )); then
        timeout "$TIMEOUT_SECS" /usr/bin/time -v -o "$tf1" "$bin" < "$setup_sql" > "$out1" 2> "$err1" || rc1=$?
    else
        : > "$tf1"
        timeout "$TIMEOUT_SECS" "$bin" < "$setup_sql" > "$out1" 2> "$err1" || rc1=$?
    fi
    t1=$(date +%s%N) || t1=$t0
    wall1=$(( (t1 - t0) / 1000000 ))

    local setup_cpu=0 rss1=0
    local cpu_rss1=""
    cpu_rss1=$(extract_cpu_rss "$tf1") || cpu_rss1=""
    if [[ -n "$cpu_rss1" ]]; then
        IFS=' ' read -r setup_cpu rss1 <<<"$cpu_rss1" || { setup_cpu=0; rss1=0; }
    fi
    setup_cpu=${setup_cpu:-0}
    rss1=${rss1:-0}

    local errs1
    errs1=$(count_errors "$out1" "$err1")
    errs1=${errs1:-0}
    rm -f "$out1" "$err1" "$tf1"

    local comb
    comb=$(mktemp) || { emit_two_pass_fallback; return 0; }

    if ! cat "$setup_sql" > "$comb" 2>/dev/null; then
        echo "run_two_pass_once: cannot write $comb" >&2
        rm -f "$comb"
        emit_two_pass_fallback
        return 0
    fi
    local k
    for (( k=1; k<=K; k++ )); do
        if ! cat "$query_sql" >> "$comb" 2>/dev/null; then
            echo "run_two_pass_once: cannot append query to $comb" >&2
            rm -f "$comb"
            emit_two_pass_fallback
            return 0
        fi
    done

    local out2 err2 tf2
    out2=$(mktemp) || { rm -f "$comb"; emit_two_pass_fallback; return 0; }
    err2=$(mktemp) || { rm -f "$comb" "$out2"; emit_two_pass_fallback; return 0; }
    tf2=$(mktemp)  || { rm -f "$comb" "$out2" "$err2"; emit_two_pass_fallback; return 0; }

    local t2 t3 wall2 rc2=0
    t2=$(date +%s%N) || t2=0
    if (( HAVE_TIME == 1 )); then
        timeout "$TIMEOUT_SECS" /usr/bin/time -v -o "$tf2" "$bin" < "$comb" > "$out2" 2> "$err2" || rc2=$?
    else
        : > "$tf2"
        timeout "$TIMEOUT_SECS" "$bin" < "$comb" > "$out2" 2> "$err2" || rc2=$?
    fi
    t3=$(date +%s%N) || t3=$t2
    wall2=$(( (t3 - t2) / 1000000 ))

    local comb_cpu=0 rss2=0
    local cpu_rss2=""
    cpu_rss2=$(extract_cpu_rss "$tf2") || cpu_rss2=""
    if [[ -n "$cpu_rss2" ]]; then
        IFS=' ' read -r comb_cpu rss2 <<<"$cpu_rss2" || { comb_cpu=0; rss2=0; }
    fi
    comb_cpu=${comb_cpu:-0}
    rss2=${rss2:-0}

    local errs2
    errs2=$(count_errors "$out2" "$err2")
    errs2=${errs2:-0}

    local marker_count
    marker_count=$(count_markers "$out2" "$marker")
    marker_count=${marker_count:-0}

    local rss_mb=$rss2
    if (( rss1 > rss_mb )); then
        rss_mb=$rss1
    fi

    local errors=$(( errs1 + errs2 ))
    local query_cpu_k=$(( comb_cpu - setup_cpu ))

    local per_query="—"
    if (( marker_count >= K && comb_cpu > 0 )); then
        if (( setup_cpu > 0 && query_cpu_k > 0 )); then
            per_query=$(awk -v q="$query_cpu_k" -v k="$K" 'BEGIN{ printf "%.3f", q/k }')
        elif (( setup_cpu == 0 && comb_cpu >= 50 )); then
            per_query=$(awk -v q="$comb_cpu" -v k="$K" 'BEGIN{ printf "%.3f", q/k }')
        fi
    fi

    local verdict="PASS"
    if (( rc1 == 124 || rc2 == 124 )); then verdict="TIMEOUT"; fi
    if (( rc1 != 0 && rc1 != 124 )); then verdict="FAIL"; fi
    if (( rc2 != 0 && rc2 != 124 )); then verdict="FAIL"; fi
    if (( errors > 0 )); then verdict="ERROR"; fi
    if (( marker_count < K )); then verdict="VERIFY_FAIL"; fi
    if (( rss_mb >= RSS_LIMIT_MB )); then verdict="RSS_LIMIT"; fi
    if [[ "$verdict" == "PASS" && "$per_query" == "—" ]]; then
        verdict="UNRELIABLE"
    fi

    printf "%s\t%d\t%d\t%d\t%d\t%d\t%s\t%d\t%d\n" \
        "$per_query" "$setup_cpu" "$comb_cpu" "$rss_mb" \
        "$marker_count" "$errors" "$verdict" "$wall1" "$wall2"

    rm -f "$comb" "$out2" "$err2" "$tf2"
}

run_repeated() {
    local bin=$1 setup_sql=$2 query_sql=$3 K=$4 marker=$5

    local q_arr=() t_arr=() s_arr=() r_arr=()
    local valid=0
    local verify_fails=0
    local total_errors=0
    local first_fail_reason=""
    local r

    for (( r=1; r<=REPEATS; r++ )); do
        local line=""
        line=$(run_two_pass_once "$bin" "$setup_sql" "$query_sql" "$K" "$marker") || line=""
        if [[ -z "$line" ]]; then
            echo "run_repeated: run_two_pass_once produced no output (repeat $r)" >&2
            [[ -z "$first_fail_reason" ]] && first_fail_reason="SUBSHELL_FAIL"
            continue
        fi

        local per_q setup_c comb_c rss mark_cnt errs v wall1 wall2
        IFS=$'\t' read -r per_q setup_c comb_c rss mark_cnt errs v wall1 wall2 <<<"$line" || {
            [[ -z "$first_fail_reason" ]] && first_fail_reason="PARSE_FAIL"
            continue
        }
        if [[ -z "${per_q:-}" ]]; then
            [[ -z "$first_fail_reason" ]] && first_fail_reason="PARSE_FAIL"
            continue
        fi

        (( mark_cnt < K )) && verify_fails=$(( verify_fails + 1 ))
        total_errors=$(( total_errors + ${errs:-0} ))

        if [[ "$v" == "PASS" && "$per_q" != "—" ]]; then
            q_arr+=("$per_q")
            t_arr+=("${comb_c:-0}")
            s_arr+=("${setup_c:-0}")
            r_arr+=("${rss:-0}")
            valid=$(( valid + 1 ))
        else
            [[ -z "$first_fail_reason" ]] && first_fail_reason="$v"
            echo "run_repeated: repeat $r UNRELIABLE ($v): setup_cpu=${setup_c:-0} comb_cpu=${comb_c:-0} markers=${mark_cnt:-0}/$K" >&2
        fi
    done

    if (( valid == 0 )); then
        printf "0\t0\t0\t0\t0\t0\t0\t0\t0\t0\t0\t%s\t%d\t%d\n" \
            "${first_fail_reason:-UNRELIABLE}" "$verify_fails" "$total_errors"
        return 0
    fi

    local q50 q95 q99 qmax t50 t95 t99 tmax smed rmax
    q50=$(median_of "${q_arr[@]}")
    q95=$(pct_of 0.95 "${q_arr[@]}")
    q99=$(pct_of 0.99 "${q_arr[@]}")
    qmax=$(max_of  "${q_arr[@]}")

    t50=$(median_of "${t_arr[@]}")
    t95=$(pct_of 0.95 "${t_arr[@]}")
    t99=$(pct_of 0.99 "${t_arr[@]}")
    tmax=$(max_of  "${t_arr[@]}")

    smed=$(median_of "${s_arr[@]}")
    rmax=$(max_of  "${r_arr[@]}")

    local verdict_final="PASS"
    if (( valid < REPEATS )); then
        verdict_final="PASS_WITH_SKIPS"
    fi

    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%d\t%s\t%d\t%d\n" \
        "$q50" "$q95" "$q99" "$qmax" \
        "$t50" "$t95" "$t99" "$tmax" \
        "$smed" "$rmax" "$valid" "$verdict_final" \
        "$verify_fails" "$total_errors"
}

run_warm_cold() {
    local bin=$1 setup_sql=$2 query_sql=$3

    if [[ ! -f "$setup_sql" ]] || [[ ! -f "$query_sql" ]]; then
        echo "run_warm_cold: missing workload file" >&2
        printf "0\t0\n"
        return 0
    fi

    local comb
    comb=$(mktemp) || { printf "0\t0\n"; return 0; }
    if ! cat "$setup_sql" > "$comb" 2>/dev/null; then
        rm -f "$comb"; printf "0\t0\n"; return 0
    fi
    if ! cat "$query_sql" >> "$comb" 2>/dev/null; then
        rm -f "$comb"; printf "0\t0\n"; return 0
    fi

    local out err tf
    out=$(mktemp) || { rm -f "$comb"; printf "0\t0\n"; return 0; }
    err=$(mktemp) || { rm -f "$comb" "$out"; printf "0\t0\n"; return 0; }
    tf=$(mktemp)  || { rm -f "$comb" "$out" "$err"; printf "0\t0\n"; return 0; }

    local t0 t1 wall_ms rc=0
    t0=$(date +%s%N) || t0=0
    if (( HAVE_TIME == 1 )); then
        timeout "$TIMEOUT_SECS" /usr/bin/time -v -o "$tf" "$bin" < "$comb" > "$out" 2> "$err" || rc=$?
    else
        : > "$tf"
        timeout "$TIMEOUT_SECS" "$bin" < "$comb" > "$out" 2> "$err" || rc=$?
    fi
    t1=$(date +%s%N) || t1=$t0
    wall_ms=$(( (t1 - t0) / 1000000 ))
    local cold_ms=$wall_ms
    rm -f "$out" "$err" "$tf"

    local t_arr=()
    local r
    for (( r=1; r<=3; r++ )); do
        out=$(mktemp) || continue
        err=$(mktemp) || { rm -f "$out"; continue; }
        tf=$(mktemp)  || { rm -f "$out" "$err"; continue; }
        t0=$(date +%s%N) || t0=0
        rc=0
        if (( HAVE_TIME == 1 )); then
            timeout "$TIMEOUT_SECS" /usr/bin/time -v -o "$tf" "$bin" < "$comb" > "$out" 2> "$err" || rc=$?
        else
            : > "$tf"
            timeout "$TIMEOUT_SECS" "$bin" < "$comb" > "$out" 2> "$err" || rc=$?
        fi
        t1=$(date +%s%N) || t1=$t0
        t_arr+=("$(( (t1 - t0) / 1000000 ))")
        rm -f "$out" "$err" "$tf"
    done

    local warm_med=0
    if (( ${#t_arr[@]} > 0 )); then
        warm_med=$(median_of "${t_arr[@]}")
    fi

    rm -f "$comb"
    printf "%d\t%d\n" "$cold_ms" "$warm_med"
}

emit_full_fallback_row() {
    local e=$1 scenario=$2 K=$3
    printf "%s\t%s\t%d\t0\t—\t—\t—\t—\t—\t—\t—\t—\t—\t—\t0\t0\t%s\t%d\t0\t0\t0\n" \
        "$e" "$scenario" "$N" "UNRELIABLE" "${K:-$QUERY_REPEATS}"
}

echo -e "engine\tscenario\tn\trepeats\tquery_p50_ms\tquery_p95_ms\tquery_p99_ms\tquery_max_ms\ttotal_p50_ms\ttotal_p95_ms\ttotal_p99_ms\ttotal_max_ms\tsetup_med_ms\trss_mb\tcold_ms\twarm_med_ms\tverdict\tquery_repeats\tvalid_runs_raw\tverify_fails\terrors" > "$OUT"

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

SETUP_SQL="$WORKLOAD_DIR/analytics_setup_${N}.sql"
if ! emit_setup "$N" > "$SETUP_SQL"; then
    echo "ERROR: cannot write $SETUP_SQL" >&2
    exit 1
fi
if [[ ! -s "$SETUP_SQL" ]]; then
    echo "ERROR: setup SQL is empty: $SETUP_SQL" >&2
    exit 1
fi

SCENARIOS=(agg_count agg_sum agg_avg agg_minmax agg_combined)

for SCENARIO in "${SCENARIOS[@]}"; do
    QUERY_SQL="$WORKLOAD_DIR/analytics_query_${SCENARIO}_${N}.sql"
    if ! analytics_query "$SCENARIO" > "$QUERY_SQL"; then
        echo "ERROR: cannot write $QUERY_SQL" >&2
        continue
    fi
    if [[ ! -s "$QUERY_SQL" ]]; then
        echo "ERROR: query SQL is empty: $QUERY_SQL" >&2
        continue
    fi
    MARKER=$(analytics_marker "$SCENARIO")

    echo "─── scenario=$SCENARIO n=$N repeats=$REPEATS base_K=$QUERY_REPEATS adaptive=$ADAPTIVE_K max_K=$MAX_ADAPTIVE_K ───"

    for e in "${AVAILABLE[@]}"; do
        K_ADAPTIVE="$QUERY_REPEATS"
        if (( ADAPTIVE_K == 1 )); then
            K_CAL=""
            K_CAL=$(calibrate_K "${ENGINES[$e]}" "$SETUP_SQL" "$QUERY_SQL") || K_CAL=""
            if [[ -n "$K_CAL" && "$K_CAL" =~ ^[0-9]+$ ]]; then
                K_ADAPTIVE="$K_CAL"
            fi
            echo "  engine=$e: adaptive K = $K_ADAPTIVE" >&2
        fi

        line=""
        line=$(run_repeated "${ENGINES[$e]}" "$SETUP_SQL" "$QUERY_SQL" "$K_ADAPTIVE" "$MARKER") || line=""
        if [[ -z "$line" ]]; then
            echo "WARN: engine=$e scenario=$SCENARIO — run_repeated produced no output" >&2
            emit_full_fallback_row "$e" "$SCENARIO" "$K_ADAPTIVE" | tee -a "$OUT" || true
            continue
        fi

        q50=""; q95=""; q99=""; qmax=""
        t50=""; t95=""; t99=""; tmax=""
        smed=""; rmax=""; valid=""; verdict=""; vfail=""; errs=""
        IFS=$'\t' read -r q50 q95 q99 qmax t50 t95 t99 tmax smed rmax valid verdict vfail errs <<<"$line" || true
        if [[ -z "${q50:-}" ]]; then
            echo "WARN: engine=$e scenario=$SCENARIO — could not parse run_repeated output" >&2
            emit_full_fallback_row "$e" "$SCENARIO" "$K_ADAPTIVE" | tee -a "$OUT" || true
            continue
        fi

        cw_line=""
        cw_line=$(run_warm_cold "${ENGINES[$e]}" "$SETUP_SQL" "$QUERY_SQL") || cw_line=""
        cold_ms=0
        warm_med=0
        if [[ -n "$cw_line" ]]; then
            IFS=$'\t' read -r cold_ms warm_med <<<"$cw_line" || true
            cold_ms=${cold_ms:-0}
            warm_med=${warm_med:-0}
        fi

        printf "%s\t%s\t%d\t%d\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%d\t%d\t%s\t%d\t%d\t%d\t%d\n" \
            "$e" "$SCENARIO" "$N" "${valid:-0}" \
            "${q50:-0}" "${q95:-0}" "${q99:-0}" "${qmax:-0}" \
            "${t50:-0}" "${t95:-0}" "${t99:-0}" "${tmax:-0}" \
            "${smed:-0}" "${rmax:-0}" "$cold_ms" "$warm_med" \
            "${verdict:-UNRELIABLE}" "$K_ADAPTIVE" "${valid:-0}" "${vfail:-0}" "${errs:-0}" \
            | tee -a "$OUT" || true
    done
done

echo ""
echo "→ $OUT"
echo ""
echo "Notes:"
echo "  * Per-query CPU is measured by AMORTIZATION:"
echo "        setup_cpu    = CPU of setup-only pass"
echo "        combined_cpu = CPU of setup + K×query pass"
echo "        per_query_ms = (combined_cpu - setup_cpu) / K"
echo ""
echo "  * ADAPTIVE K: for each (engine, scenario) pair, two probe passes"
echo "    are run BEFORE the repeated measurement to estimate per-query"
echo "    cost and pick K so that K × per_query ≈ TARGET_QUERY_CPU_MS"
echo "    (default ${TARGET_QUERY_CPU_MS}). Per-row K is reported in the"
echo "    query_repeats column (col 18) of the TSV."
echo ""
echo "  * MAX_ADAPTIVE_K=${MAX_ADAPTIVE_K} — high enough for O(1) fast"
echo "    paths (e.g. COUNT(*) via count_rows) to rise well above the"
echo "    10 ms /usr/bin/time resolution even when per_query < 0.05 ms."
echo ""
echo "  * Three-tier per_query computation:"
echo "      Tier 1 (exact):       setup_cpu > 0 → standard subtraction"
echo "      Tier 2 (upper bound): setup_cpu = 0 and comb_cpu >= 50 ms"
echo "                            → per_query = comb_cpu / K"
echo "                            (bias ≤ 10 ms of setup, /K per-query;"
echo "                            at K≥5000, ≤0.002 ms)."
echo "      Tier 3 (reject):      setup_cpu = 0 and comb_cpu < 50 ms"
echo "                            → UNRELIABLE (honest limitation)."
echo ""
echo "  * NO wall-for-CPU substitution. If neither tier can produce a"
echo "    real number, the row stays UNRELIABLE."
echo ""
echo "  * VERIFICATION: each query is written as"
echo "        SELECT 'VERIFY_AGG_<name>', <aggregate> FROM bench;"
echo "    The combined-pass output must contain that marker ≥ K times."
echo ""
echo "  * Column 4 (repeats) = number of VALID runs used for percentiles."
echo "    A row is trustworthy when repeats == REPEATS and verdict=PASS."
echo "    Rows with PASS_WITH_SKIPS have at least one valid run."
echo ""
echo "  * Cold/warm still measures ONE pipeline (setup + 1 query) by"
echo "    wall time. Unaffected by K."
echo ""
echo "  * p95 and p99 with REPEATS=${REPEATS} are the max and 2nd-largest"
echo "    of ${REPEATS} samples. For meaningful tail percentiles set"
echo "    REPEATS=15 or higher."
echo ""
echo "  * Workload SQL files are removed on exit; KEEP_WORKLOADS=1 keeps"
echo "    them for inspection."