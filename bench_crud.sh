#!/usr/bin/env bash
# bench_crud.sh — CRUD throughput, Lavina vs SQLite vs DuckDB.
#
# All three engines run as ONE persistent process with SQL piped via stdin,
# so process-startup cost is amortised over N queries. Fair throughput comparison.
#
# What this measures: total statements/sec (CPU time), RSS peak.
# What this does NOT measure: per-query latency, prepared statements.

set -euo pipefail

N="${N:-10000}"
OUT="${OUT:-./bench_crud_results.tsv}"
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
        rm -f "$WORKLOAD_DIR"/insert_seq_*_"${N}".sql 2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/point_select_*_"${N}".sql 2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/update_point_*_"${N}".sql 2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/delete_point_*_"${N}".sql 2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/*.sql.tmp 2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# ---------- workload generators ----------

gen_insert_seq() {
    local n=$1
    echo "CREATE TABLE bench (id INT NOT NULL, k INT NOT NULL, c TEXT);"
    local i
    for ((i=1; i<=n; i++)); do
        echo "INSERT INTO bench (id, k, c) VALUES ($i, $i, 'r$i');"
    done
}

gen_point_select() {
    # Expects bench already populated; emits N point selects.
    local n=$1
    local i
    for ((i=1; i<=n; i++)); do
        echo "SELECT c FROM bench WHERE id = $i;"
    done
}

gen_update_point() {
    local n=$1
    local i
    for ((i=1; i<=n; i++)); do
        echo "UPDATE bench SET c = 'u$i' WHERE id = $i;"
    done
}

gen_delete_point() {
    local n=$1
    local i
    for ((i=1; i<=n; i++)); do
        echo "DELETE FROM bench WHERE id = $i;"
    done
}

# ---------- runner ----------
# args: engine_name binary sql_file
# prints: engine  scenario  n  stmts  cpu_ms  wall_ms  ops_sec_cpu  rss_mb  verdict

run_engine() {
    local engine=$1 bin=$2 sql=$3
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
        u=$(grep -a "User time" "$tfile" | awk -F': ' '{print $2}' | head -1 || echo 0)
        s=$(grep -a "System time" "$tfile" | awk -F': ' '{print $2}' | head -1 || echo 0)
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

    printf "%s\t%s\t%s\t%s\t%d\t%d\t%s\t%d\t%s\n" \
        "$engine" "$SCENARIO" "$SCENARIO_N" "$SCENARIO_STMTS" \
        "$cpu_ms" "$wall_ms" "$(awk -v n="$SCENARIO_STMTS" -v ms="$cpu_ms" \
            'BEGIN { if (ms>0) printf "%.1f", n*1000/ms; else print 0 }')" \
        "$rss_mb" "$verdict"

    rm -f "$out" "$err" "$tfile"
}

# ---------- main ----------

echo -e "engine\tscenario\tn\tstmts\tcpu_ms\twall_ms\tops_sec_cpu\trss_mb\tverdict" > "$OUT"

declare -A ENGINES=(
    ["lavina"]="$LAVINA_BIN"
    ["sqlite"]="$SQLITE_BIN"
    ["duckdb"]="$DUCKDB_BIN"
)

# filter to available binaries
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

# For each scenario: build workload once, run every engine, append results.
SCENARIOS=(insert_seq point_select update_point delete_point)

for SCENARIO in "${SCENARIOS[@]}"; do
    sql="$WORKLOAD_DIR/${SCENARIO}_${N}.sql"
    case "$SCENARIO" in
        insert_seq)     gen_insert_seq "$N" > "$sql";     SCENARIO_STMTS=$((1 + N)) ;;
        point_select)   gen_point_select "$N" > "$sql";   SCENARIO_STMTS=$N ;;
        update_point)   gen_update_point "$N" > "$sql";   SCENARIO_STMTS=$N ;;
        delete_point)   gen_delete_point "$N" > "$sql";   SCENARIO_STMTS=$N ;;
    esac
    SCENARIO_N="$N"

    # For update/delete/select scenarios: prepend CREATE+INSERT to same workload
    # so each engine starts from the same state within one process.
    if [[ "$SCENARIO" != "insert_seq" ]]; then
        tmp="$sql.tmp"
        { gen_insert_seq "$N"; cat "$sql"; } > "$tmp"
        mv "$tmp" "$sql"
        SCENARIO_STMTS=$(( SCENARIO_STMTS + 1 + N ))
    fi

    echo "─── scenario=$SCENARIO n=$N stmts=$SCENARIO_STMTS ───"
    for e in "${AVAILABLE[@]}"; do
        run_engine "$e" "${ENGINES[$e]}" "$sql" | tee -a "$OUT"
    done
done

echo ""
echo "→ $OUT"
echo ""
echo "Notes:"
echo "  * Workload SQL files removed on exit; set KEEP_WORKLOADS=1 to keep."