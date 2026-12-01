#!/usr/bin/env bash
# bench_analytics.sh — aggregation throughput: Lavina vs SQLite vs DuckDB.
#
# Two-pass measurement so INSERT cost doesn't drown out aggregation cost:
#   pass A — setup only             -> cpu_setup
#   pass B — setup + analytic query -> cpu_total
#   query_cpu = cpu_total - cpu_setup
#
# What this benchmark exercises:
#   * 5 global-aggregate scenarios: COUNT(*), SUM(k), AVG(k),
#     MIN/MAX(k), and a combined projection.
#
# What this benchmark does NOT exercise:
#   * GROUP BY — rejected by the current executor with
#       "Mixed aggregate/non-aggregate projection not supported in MVP".
#     See bench_limits.sh for the full feature matrix.
#   * HAVING — parsed but ignored in MVP.
#
# Honesty note on failures:
#   On the MVP build only COUNT(*) is fully wired through the executor.
#   SUM/AVG/MIN/MAX scenarios are EXPECTED to emit "Execution error" and
#   are reported with verdict=FAIL and rows_per_sec=N/A. This is a real
#   engine limitation, not a bench bug — the script surfaces it instead
#   of hiding it.
#
# Measurement details:
#   * REPEATS runs per scenario; the median is taken over valid runs.
#   * CPU time = user+sys via /usr/bin/time -v.
#   * Same SQL strings are sent to every engine.
#   * Both setup-only and setup+query passes read from a temp file on the
#     local filesystem (mktemp), so I/O overhead is identical across the
#     two passes.
#   * Runs where total_cpu < setup_cpu are marked UNRELIABLE and excluded
#     from the median — CPU timer resolution (10 ms) can otherwise push
#     setup above total on sub-resolution workloads, producing a bogus
#     negative query_cpu. When every run is unreliable, the scenario is
#     reported as UNRELIABLE (rows_per_sec=N/A) instead of misleading
#     "inf" or "0".
#   * The reported query_cpu_ms is derived as median(total_cpu_ms) -
#     median(setup_cpu_ms), so the invariant
#     query_cpu_ms = total_cpu_ms - setup_cpu_ms
#     holds by construction in every emitted row.
set -euo pipefail

N="${N:-100000}"
REPEATS="${REPEATS:-1}"
OUT="${OUT:-./bench_analytics.tsv}"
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
        rm -f "$WORKLOAD_DIR"/analytics_setup_*.sql 2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/analytics_query_*.sql 2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Workload generators
# ---------------------------------------------------------------------------

# Populate bench with N rows in batches of 1000. k = j % 100 so COUNT, SUM,
# MIN, MAX all differ; AVG is meaningful; a hypothetical GROUP BY over k
# would produce 100 groups (context for readers of bench_limits.sh).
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
        agg_count)    echo "SELECT COUNT(*) FROM bench;" ;;
        agg_sum)      echo "SELECT SUM(k) FROM bench;" ;;
        agg_avg)      echo "SELECT AVG(k) FROM bench;" ;;
        agg_minmax)   echo "SELECT MIN(k), MAX(k) FROM bench;" ;;
        agg_combined) echo "SELECT COUNT(*), SUM(k), AVG(k), MIN(k), MAX(k) FROM bench;" ;;
        *)            echo "SELECT COUNT(*) FROM bench;" ;;
    esac
}

# ---------------------------------------------------------------------------
# Runner — single execution
# Prints: cpu_ms \t wall_ms \t rss_mb \t verdict \t errors
# ---------------------------------------------------------------------------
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

    local cpu_ms rss_kb
    cpu_ms=0; rss_kb=0
    if (( HAVE_TIME == 1 )); then
        local u s
        u=$(grep -a "User time"  "$tfile" | awk -F': ' '{print $2}' | head -1 || echo 0)
        s=$(grep -a "System time" "$tfile"| awk -F': ' '{print $2}' | head -1 || echo 0)
        rss_kb=$(grep -a "Maximum resident set size" "$tfile" | awk -F': ' '{print $2}' | head -1 || echo 0)
        cpu_ms=$(awk -v u="$u" -v s="$s" 'BEGIN { printf "%d", (u+s)*1000 }')
    fi
    (( cpu_ms == 0 )) && cpu_ms=$wall_ms
    [[ -z "$rss_kb" ]] && rss_kb=0
    local rss_mb=$(( rss_kb / 1024 ))

    local errors
    errors=$(grep -a -c -E "Execution error|Parse error|Error:" "$out" "$err" 2>/dev/null || true)
    errors=$(printf '%s\n' "$errors" | awk -F: '{s+=$NF} END {print s+0}')

    local verdict="PASS"
    (( rc == 124 )) && verdict="TIMEOUT"
    (( rc != 0 && rc != 124 )) && verdict="FAIL"
    (( errors > 0 )) && verdict="FAIL"
    (( rss_mb >= RSS_LIMIT_MB )) && verdict="RSS_LIMIT"

    printf "%d\t%d\t%d\t%s\t%d\n" "$cpu_ms" "$wall_ms" "$rss_mb" "$verdict" "$errors"
    rm -f "$out" "$err" "$tfile"
}

# ---------------------------------------------------------------------------
# Runner — two-pass (setup-only vs setup+query), single run.
#
# I/O symmetry: BOTH passes copy their SQL into a mktemp file on the local
# filesystem, so the two passes read from the same filesystem.
#
# UNRELIABLE: when total_cpu < setup_cpu, this run is discarded. At
# /usr/bin/time -v resolution (10 ms) setup-only and setup+query can round
# into the same bucket, producing a negative query_cpu — physically
# impossible and meaningless if clamped. Rather than silently emit 0, the
# run is flagged UNRELIABLE so run_analytic_two_pass_repeated can exclude
# it from the median. A real FAIL / TIMEOUT / RSS_LIMIT takes priority:
# a broken run is more informative than a noisy one.
#
# Signature: run_analytic_two_pass <bin> <setup_sql> <query_sql>
# Prints: query_cpu_ms \t setup_cpu_ms \t total_cpu_ms \t rss_mb \t verdict \t errors
# ---------------------------------------------------------------------------
run_analytic_two_pass() {
    local bin=$1 setup_sql=$2 query_sql=$3
    local setup_tmp combined
    setup_tmp=$(mktemp)
    combined=$(mktemp)
    cat "$setup_sql" > "$setup_tmp"
    cat "$setup_sql" "$query_sql" > "$combined"

    local setup_cpu setup_wall setup_rss setup_v setup_e
    IFS=$'\t' read -r setup_cpu setup_wall setup_rss setup_v setup_e \
        < <(run_engine_once "$bin" "$setup_tmp")

    local total_cpu total_wall total_rss total_v total_e
    IFS=$'\t' read -r total_cpu total_wall total_rss total_v total_e \
        < <(run_engine_once "$bin" "$combined")

    rm -f "$setup_tmp" "$combined"

    local verdict="PASS"
    local errors=$(( setup_e + total_e ))
    local query_cpu=$(( total_cpu - setup_cpu ))

    if [[ "$setup_v" != "PASS" ]]; then
        verdict="$setup_v"
    elif [[ "$total_v" != "PASS" ]]; then
        verdict="$total_v"
    elif (( errors > 0 )); then
        verdict="FAIL"
    elif (( query_cpu < 0 )); then
        verdict="UNRELIABLE"
        printf 'diag: %s total_cpu<setup_cpu (setup_cpu=%d total_cpu=%d delta=%d; setup_wall=%d total_wall=%d)\n' \
            "$(basename "$bin")" "$setup_cpu" "$total_cpu" "$query_cpu" \
            "$setup_wall" "$total_wall" >&2
        query_cpu=0
    fi

    printf "%d\t%d\t%d\t%d\t%s\t%d\n" \
        "$query_cpu" "$setup_cpu" "$total_cpu" "$total_rss" "$verdict" "$errors"
}

# ---------------------------------------------------------------------------
# Runner — two-pass median over REPEATS valid runs.
#
# UNRELIABLE runs (total_cpu < setup_cpu, see run_analytic_two_pass) are
# excluded from the median. If every run in the set is UNRELIABLE, the
# whole scenario is reported as UNRELIABLE with zeros.
#
# Invariant: query_cpu_ms is derived as median(total_cpu_ms) -
# median(setup_cpu_ms) rather than median of per-run query_cpu. Because
# every surviving run has total_cpu >= setup_cpu, the per-column medians
# satisfy median(total) >= median(setup), and the derived query_cpu
# preserves total = setup + query in the emitted row. Taking median of
# three independent columns would let med(total) < med(setup) slip through
# when the median run of each column is a different run.
#
# Signature: run_analytic_two_pass_repeated <bin> <setup_sql> <query_sql>
# Prints: query_cpu_ms \t setup_cpu_ms \t total_cpu_ms \t rss_mb \t verdict \t errors
# ---------------------------------------------------------------------------
run_analytic_two_pass_repeated() {
    local bin=$1 setup_sql=$2 query_sql=$3
    local scpus_v=() tcpus_v=() rsses_v=()
    local v_agg="PASS" e_total=0 valid=0 skipped=0 r
    for (( r=1; r<=REPEATS; r++ )); do
        local q s t rss v e
        IFS=$'\t' read -r q s t rss v e \
            < <(run_analytic_two_pass "$bin" "$setup_sql" "$query_sql")
        e_total=$(( e_total + e ))
        if [[ "$v" == "UNRELIABLE" ]]; then
            skipped=$(( skipped + 1 ))
            continue
        fi
        if [[ "$v" != "PASS" ]]; then
            v_agg="$v"
        fi
        scpus_v+=("$s"); tcpus_v+=("$t"); rsses_v+=("$rss")
        valid=$(( valid + 1 ))
    done

    if (( valid == 0 )); then
        printf 'diag: %s all %d runs UNRELIABLE — scenario reported as UNRELIABLE\n' \
            "$(basename "$bin")" "$REPEATS" >&2
        printf "0\t0\t0\t0\tUNRELIABLE\t%d\n" "$e_total"
        return
    fi

    if (( skipped > 0 )); then
        printf 'diag: %s median over %d/%d valid runs (%d UNRELIABLE discarded)\n' \
            "$(basename "$bin")" "$valid" "$REPEATS" "$skipped" >&2
    fi

    local med_s med_t max_rss med_q
    med_s=$(printf '%s\n' "${scpus_v[@]}" | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}')
    med_t=$(printf '%s\n' "${tcpus_v[@]}" | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}')
    max_rss=$(printf '%s\n' "${rsses_v[@]}" | sort -n | tail -1)

    med_q=$(( med_t - med_s ))
    if (( med_q < 0 )); then
        # Should be impossible: each surviving run has t_i >= s_i, which
        # forces median(t) >= median(s). Defensive guard only.
        printf 'diag: %s median(total)=%d < median(setup)=%d — inconsistent, marking UNRELIABLE\n' \
            "$(basename "$bin")" "$med_t" "$med_s" >&2
        v_agg="UNRELIABLE"
        med_q=0
    fi

    if (( e_total > 0 )); then
        v_agg="FAIL"
    fi

    printf "%d\t%d\t%d\t%d\t%s\t%d\n" \
        "$med_q" "$med_s" "$med_t" "$max_rss" "$v_agg" "$e_total"
}

# ---------------------------------------------------------------------------
# Engine discovery
# ---------------------------------------------------------------------------
echo -e "engine\tscenario\tn\tquery_cpu_ms\tsetup_cpu_ms\ttotal_cpu_ms\trss_mb\trows_per_sec\tverdict" > "$OUT"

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

# ---------------------------------------------------------------------------
# Main loop
# ---------------------------------------------------------------------------

# Pre-generate setup SQL once; per-scenario query is small.
SETUP_SQL="$WORKLOAD_DIR/analytics_setup_${N}.sql"
emit_setup "$N" > "$SETUP_SQL"

SCENARIOS=(agg_count agg_sum agg_avg agg_minmax agg_combined)

for SCENARIO in "${SCENARIOS[@]}"; do
    QUERY_SQL="$WORKLOAD_DIR/analytics_query_${SCENARIO}_${N}.sql"
    analytics_query "$SCENARIO" > "$QUERY_SQL"

    echo "─── scenario=$SCENARIO n=$N repeats=$REPEATS ───"
    for e in "${AVAILABLE[@]}"; do
        IFS=$'\t' read -r query_cpu setup_cpu total_cpu rss_mb verdict errors \
            < <(run_analytic_two_pass_repeated "${ENGINES[$e]}" "$SETUP_SQL" "$QUERY_SQL")

        # rows_per_sec: rows scanned per second of query CPU.
        #   * FAIL / TIMEOUT / RSS_LIMIT / UNRELIABLE → "N/A": the query
        #     didn't produce a trustworthy number, so throughput is
        #     undefined. Reporting "inf" here (as a naive 1000*N/0 would)
        #     is misleading.
        #   * PASS with query_cpu == 0 → "inf": the aggregate really was
        #     too cheap to register on this timer's resolution.
        #   * PASS with query_cpu  > 0 → numeric rows/sec.
        if [[ "$verdict" != "PASS" ]]; then
            rows_sec="N/A"
        elif (( query_cpu > 0 )); then
            rows_sec=$(awk -v n="$N" -v ms="$query_cpu" \
                'BEGIN{ printf "%.0f", n*1000/ms }')
        else
            rows_sec="inf"
        fi

        printf "%s\t%s\t%d\t%d\t%d\t%d\t%d\t%s\t%s\n" \
            "$e" "$SCENARIO" "$N" "$query_cpu" "$setup_cpu" "$total_cpu" \
            "$rss_mb" "$rows_sec" "$verdict" | tee -a "$OUT"
    done
done

echo ""
echo "→ $OUT"
echo ""
echo "Notes:"
echo "  * query_cpu = total_cpu - setup_cpu (isolates aggregation cost)."
echo "  * Both passes read their SQL from a local mktemp file, so I/O"
echo "    overhead is identical — otherwise total_cpu could come out"
echo "    smaller than setup_cpu on network/9p filesystems."
echo "  * Runs where total_cpu < setup_cpu (timer resolution at 10 ms)"
echo "    are marked UNRELIABLE and excluded from the median. If every run"
echo "    in a scenario is UNRELIABLE, the row is reported as UNRELIABLE"
echo "    with rows_per_sec=N/A — not a fake 'inf' or a fake number."
echo "  * Reported query_cpu_ms = median(total_cpu_ms) - median(setup_cpu_ms),"
echo "    so query = total - setup holds in every emitted row."
echo "  * REPEATS=$REPEATS per scenario; median taken for each metric,"
echo "    peak RSS = max across valid runs."
echo "  * GROUP BY is NOT exercised — see bench_limits.sh for MVP status."
echo "  * rows_per_sec = N/A when the query failed or was UNRELIABLE;"
echo "    comparing failed/unreliable queries to passing ones is meaningless."
echo "  * On the MVP build, COUNT(*) passes but SUM/AVG/MIN/MAX fail with"
echo "    'Execution error'. That is a real engine limitation surfaced by"
echo "    this benchmark, not a script bug."
echo "  * DuckDB columnar engine is expected to lead when present; SQLite"
echo "    and Lavina are expected to be in the same order of magnitude for"
echo "    the aggregates that both actually execute."
echo "  * Workload SQL files removed on exit; set KEEP_WORKLOADS=1 to keep."