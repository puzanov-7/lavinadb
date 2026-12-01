#!/usr/bin/env bash
# bench_bulk.sh — bulk INSERT throughput: Lavina vs SQLite vs DuckDB.
#
# Additional per-run metrics extracted from /usr/bin/time -v:
#   cpu_pct        — "% of CPU this job got" (0–100 single-thread; >100 multi-thread)
#   peak_rss_mb    — "Maximum resident set size"
#   avg_rss_mb     — "Average resident set size" (GNU time 1.9+)
#   minor_faults   — "Minor (reclaiming a frame) page faults"
#   major_faults   — "Major (requiring I/O) page faults"
#
# Throughput is reported twice:
#   * rows_sec_cpu / stmts_sec_cpu — OPS/TPS based on CPU time
#   * rows_sec_wall / stmts_sec_wall — OPS/TPS based on wall time
set -euo pipefail

N="${N:-10000}"
REPEATS="${REPEATS:-1}"
OUT="${OUT:-./bench_bulk.tsv}"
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
        rm -f "$WORKLOAD_DIR"/bulk_*_"${N}".sql 2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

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
}

count_stmts() {
    local n=$1 batch=$2
    echo $(( 1 + (n + batch - 1) / batch ))
}

# Run one engine once. Prints:
#   cpu_ms<TAB>wall_ms<TAB>cpu_pct<TAB>peak_rss_mb<TAB>avg_rss_mb<TAB>minor_faults<TAB>major_faults<TAB>verdict<TAB>errors
run_engine_once() {
    local bin=$1 sql=$2
    local out err tfile
    out=$(mktemp); err=$(mktemp); tfile=$(mktemp)

    local t0 t1 wall_ms rc=0
    t0=$(date +%s%N)
    if (( HAVE_TIME == 1 )); then
        timeout 1800 /usr/bin/time -v -o "$tfile" "$bin" < "$sql" > "$out" 2> "$err" || rc=$?
    else
        : > "$tfile"
        timeout 1800 "$bin" < "$sql" > "$out" 2> "$err" || rc=$?
    fi
    t1=$(date +%s%N)
    wall_ms=$(( (t1 - t0) / 1000000 ))

    local cpu_ms=0 rss_kb=0 cpu_pct=0 avg_rss_kb=0 minor_faults=0 major_faults=0
    if (( HAVE_TIME == 1 )); then
        local u s
        u=$(grep -a "User time" "$tfile" | awk -F': ' '{print $2}' | head -1)
        s=$(grep -a "System time" "$tfile"| awk -F': ' '{print $2}' | head -1)
        rss_kb=$(grep -a "Maximum resident set size" "$tfile" | awk -F': ' '{print $2}' | head -1)
        cpu_ms=$(awk -v u="$u" -v s="$s" 'BEGIN { printf "%d", (u+s)*1000 }')

        local pct_raw
        pct_raw=$(grep -a "Percent of CPU this job got" "$tfile" | awk -F': ' '{print $2}' | head -1)
        if [[ -n "$pct_raw" ]]; then
            pct_raw=${pct_raw%\%}
            cpu_pct=$(awk -v p="$pct_raw" 'BEGIN { printf "%d", p+0.5 }')
        fi

        avg_rss_kb=$(grep -a "Average resident set size" "$tfile" | awk -F': ' '{print $2}' | head -1)
        minor_faults=$(grep -a "Minor (reclaiming a frame) page faults" "$tfile" | awk -F': ' '{print $2}' | head -1)
        major_faults=$(grep -a "Major (requiring I/O) page faults" "$tfile" | awk -F': ' '{print $2}' | head -1)
    fi
    (( cpu_ms == 0 )) && cpu_ms=$wall_ms
    [[ -z "$rss_kb" ]] && rss_kb=0
    [[ -z "$avg_rss_kb" ]] && avg_rss_kb=0
    [[ -z "$minor_faults" ]] && minor_faults=0
    [[ -z "$major_faults" ]] && major_faults=0
    local peak_rss_mb=$(( rss_kb / 1024 ))
    local avg_rss_mb=$(( avg_rss_kb / 1024 ))

    local errors
    errors=$(grep -a -c -E "Execution error|Parse error|Error:" "$out" "$err" 2>/dev/null || true)
    errors=$(printf '%s\n' "$errors" | awk -F: '{s+=$NF} END {print s+0}')

    local verdict="PASS"
    (( rc == 124 )) && verdict="TIMEOUT"
    (( rc != 0 && rc != 124 )) && verdict="FAIL"
    (( errors > 0 )) && verdict="FAIL"
    (( peak_rss_mb >= RSS_LIMIT_MB )) && verdict="RSS_LIMIT"

    printf "%d\t%d\t%d\t%d\t%d\t%d\t%d\t%s\t%d\n" \
        "$cpu_ms" "$wall_ms" "$cpu_pct" "$peak_rss_mb" "$avg_rss_mb" \
        "$minor_faults" "$major_faults" "$verdict" "$errors"
    rm -f "$out" "$err" "$tfile"
}

# Run REPEATS times; median for every metric, max for peak RSS.
# Prints: med_cpu<TAB>med_wall<TAB>med_pct<TAB>max_rss<TAB>med_avg_rss<TAB>med_minor<TAB>med_major<TAB>verdict
run_engine_repeated() {
    local engine=$1 bin=$2 sql=$3
    local cpus=() walls=() pcts=() rsses=() avg_rsses=() minors=() majors=()
    local v_agg="PASS" e_total=0
    local r
    for (( r=1; r<=REPEATS; r++ )); do
        local cpu wall pct rss avg_rss minor major v errs
        IFS=$'\t' read -r cpu wall pct rss avg_rss minor major v errs \
            < <(run_engine_once "$bin" "$sql")
        cpus+=("$cpu"); walls+=("$wall"); pcts+=("$pct")
        rsses+=("$rss"); avg_rsses+=("$avg_rss")
        minors+=("$minor"); majors+=("$major")
        e_total=$(( e_total + errs ))
        [[ "$v" != "PASS" ]] && v_agg="$v"
    done
    local med_cpu med_wall med_pct max_rss med_avg_rss med_minor med_major
    med_cpu=$(printf '%s\n' "${cpus[@]}"  | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}')
    med_wall=$(printf '%s\n' "${walls[@]}" | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}')
    med_pct=$(printf '%s\n' "${pcts[@]}"  | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}')
    max_rss=$(printf '%s\n' "${rsses[@]}" | sort -n | tail -1)
    med_avg_rss=$(printf '%s\n' "${avg_rsses[@]}" | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}')
    med_minor=$(printf '%s\n' "${minors[@]}" | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}')
    med_major=$(printf '%s\n' "${majors[@]}" | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}')
    (( e_total > 0 )) && v_agg="FAIL"
    printf "%d\t%d\t%d\t%d\t%d\t%d\t%d\t%s\n" \
        "$med_cpu" "$med_wall" "$med_pct" "$max_rss" "$med_avg_rss" \
        "$med_minor" "$med_major" "$v_agg"
}

echo -e "engine\tscenario\tn\tbatch\trows\tstmts\twall_ms\tcpu_ms\tcpu_pct\tpeak_rss_mb\tavg_rss_mb\tminor_faults\tmajor_faults\trows_sec_cpu\tstmts_sec_cpu\trows_sec_wall\tstmts_sec_wall\tverdict" > "$OUT"

declare -A ENGINES=(
    ["lavina"]="$LAVINA_BIN"
    ["sqlite"]="$SQLITE_BIN"
    ["duckdb"]="$DUCKDB_BIN"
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
        IFS=$'\t' read -r cpu_ms wall_ms cpu_pct peak_rss avg_rss minor_faults major_faults verdict \
            < <(run_engine_repeated "$e" "${ENGINES[$e]}" "$sql")
        rows_sec_cpu=$(awk -v n="$N"    -v ms="$cpu_ms"  'BEGIN{ if(ms>0) printf "%.0f", n*1000/ms; else print 0 }')
        st_sec_cpu=$(awk   -v n="$stmts" -v ms="$cpu_ms"  'BEGIN{ if(ms>0) printf "%.1f", n*1000/ms; else print 0 }')
        rows_sec_wall=$(awk -v n="$N"    -v ms="$wall_ms" 'BEGIN{ if(ms>0) printf "%.0f", n*1000/ms; else print 0 }')
        st_sec_wall=$(awk   -v n="$stmts" -v ms="$wall_ms" 'BEGIN{ if(ms>0) printf "%.1f", n*1000/ms; else print 0 }')
        printf "%s\t%s\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%s\t%s\t%s\t%s\t%s\n" \
            "$e" "$SCENARIO" "$N" "$batch" "$N" "$stmts" \
            "$wall_ms" "$cpu_ms" "$cpu_pct" \
            "$peak_rss" "$avg_rss" "$minor_faults" "$major_faults" \
            "$rows_sec_cpu" "$st_sec_cpu" "$rows_sec_wall" "$st_sec_wall" \
            "$verdict" | tee -a "$OUT"
    done
done

echo ""
echo "→ $OUT"
echo ""
echo "Notes:"
echo "  * Workload SQL files removed on exit; set KEEP_WORKLOADS=1 to keep."