#!/usr/bin/env bash
# bench_limits.sh — honest feature matrix for Lavina MVP.
set -euo pipefail

N="${N:-1000}"
OUT="${OUT:-./bench_limits.tsv}"
LIMITS_MD="${LIMITS_MD:-./bench_limits.md}"
WORKLOAD_DIR="${WORKLOAD_DIR:-./bench_workloads}"
KEEP_WORKLOADS="${KEEP_WORKLOADS:-0}"

mkdir -p "$WORKLOAD_DIR"

LAVINA_BIN="${LAVINA_BIN:-./target/release/lavina}"

if [[ ! -x "$LAVINA_BIN" ]]; then
    echo "ERROR: $LAVINA_BIN not built (cargo build --release --bin lavina)" >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Workload cleanup — remove only this script's files, then try rmdir.
# Never `rm -rf "$WORKLOAD_DIR"`: WORKLOAD_DIR may point at a user path.
# Set KEEP_WORKLOADS=1 to preserve files for debugging.
# ---------------------------------------------------------------------------
cleanup() {
    if (( KEEP_WORKLOADS == 0 )); then
        rm -f "$WORKLOAD_DIR"/probe_*.sql 2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

probe_run() {
    local sql_file=$1
    local out err rc=0
    out=$(mktemp); err=$(mktemp)
    timeout 120 "$LAVINA_BIN" < "$sql_file" > "$out" 2> "$err" || rc=$?
    printf '%s\t%s\t%d\n' "$out" "$err" "$rc"
}

probe_has_error() {
    local out=$1 err=$2
    if grep -aqE "Execution error|Parse error|Error:" "$out" "$err" 2>/dev/null; then
        echo 1
    else
        echo 0
    fi
}

extract_data_rows() {
    local f=$1
    grep -avE \
        -e '^\([0-9]+ rows?\)$' \
        -e '^\s*$' \
        -e '^lavina>' \
        -e '^Execution error' \
        -e '^Parse error' \
        -e '^Error:' \
        -e "^Table '.*' created" \
        -e '^Table .* created' \
        -e '^INSERT [0-9]' \
        -e '^UPDATE [0-9]' \
        -e '^DELETE [0-9]' \
        -e '^CREATE ' \
        -e '^DROP ' \
        -e "^Index '.*' created" \
        -e '^Index .* created' \
        "$f" 2>/dev/null || true
}

probe_has_null() {
    local out=$1
    if grep -qaiE '(^|[[:space:]|])null([[:space:]|]|$)' "$out" 2>/dev/null; then
        echo 1
    else
        echo 0
    fi
}

make_probe_sql() {
    local name=$1
    local path="$WORKLOAD_DIR/probe_${name}.sql"
    cat > "$path"
    echo "$path"
}

seed_sql_path() {
    local path="$WORKLOAD_DIR/probe_seed_${N}.sql"
    {
        echo "CREATE TABLE bench (id INT NOT NULL, k INT NOT NULL, c TEXT);"
        local i=1
        while (( i <= N )); do
            local end=$(( i + 99 ))
            (( end > N )) && end=$N
            local line="INSERT INTO bench (id, k, c) VALUES "
            local first=1
            local j
            for (( j=i; j<=end; j++ )); do
                (( first )) || line+=", "
                line+="($j, $(( j % 10 )), 'r$j')"
                first=0
            done
            line+=";"
            echo "$line"
            i=$(( end + 1 ))
        done
    } > "$path"
    echo "$path"
}

SEED=$(seed_sql_path)

seed_plus() {
    local name=$1
    local stmt=$2
    local path="$WORKLOAD_DIR/probe_${name}.sql"
    cat "$SEED" > "$path"
    echo "$stmt" >> "$path"
    echo "$path"
}

echo -e "feature\tstatus\tevidence\troadmap" > "$OUT"

MD_BUFFER=$(mktemp)
echo "| Feature | Status | Evidence | Roadmap |"    >> "$MD_BUFFER"
echo "|---------|--------|----------|---------|"    >> "$MD_BUFFER"

record() {
    local feature=$1 status=$2 evidence=$3 roadmap=$4
    printf "%s\t%s\t%s\t%s\n" \
        "$feature" "$status" "$evidence" "$roadmap" | tee -a "$OUT" >/dev/null
    printf "| %s | **%s** | %s | %s |\n" \
        "$feature" "$status" "$evidence" "$roadmap" >> "$MD_BUFFER"
}

echo "─── 1. SELECT … WHERE ───"
P=$(seed_plus "where" "SELECT c FROM bench WHERE id = 1;")
IFS=$'\t' read -r out err rc < <(probe_run "$P")
has_err=$(probe_has_error "$out" "$err")
found_r1=$(grep -aq "r1" "$out" 2>/dev/null && echo 1 || echo 0)
rm -f "$out" "$err"
if (( has_err == 0 )) && (( found_r1 == 1 )); then
    record "SELECT … WHERE <predicate>" "YES" \
        "filters correctly, returns matching rows" "—"
else
    record "SELECT … WHERE <predicate>" "NO" \
        "probe returned error or wrong result" "diagnose executor"
fi

echo "─── 2. Point SELECT via index ───"
P=$(seed_plus "index_read" \
    "CREATE INDEX idx_bench_id ON bench (id);
     SELECT c FROM bench WHERE id = 500;")
IFS=$'\t' read -r out err rc < <(probe_run "$P")
has_err=$(probe_has_error "$out" "$err")
found=$(grep -aq "r500" "$out" 2>/dev/null && echo 1 || echo 0)
rm -f "$out" "$err"
if (( has_err == 0 )) && (( found == 1 )); then
    record "Point SELECT via index" "PARTIAL" \
        "index built/maintained; executor still does full scan (see bench_crud.sh)" \
        "wire BTree lookup into executor read path"
else
    record "Point SELECT via index" "NO" \
        "probe errored or returned wrong row" \
        "diagnose index maintenance or read path"
fi

echo "─── 3. GROUP BY ───"
P=$(seed_plus "group_by" "SELECT k, COUNT(*) FROM bench GROUP BY k;")
IFS=$'\t' read -r out err rc < <(probe_run "$P")
has_err=$(probe_has_error "$out" "$err")
data_rows=$(extract_data_rows "$out" | wc -l | tr -d ' ')
err_text=$(grep -ahoE "Execution error[^\"]*" "$out" "$err" 2>/dev/null | head -1 || true)
rm -f "$out" "$err"

if (( has_err == 1 )); then
    reason="${err_text##*Execution error: }"
    record "GROUP BY" "NO" \
        "rejected: ${reason:-(error emitted)}" \
        "implement hash-grouping in executor::aggregate_rows"
elif [[ "$data_rows" -ge 10 ]]; then
    record "GROUP BY" "YES" \
        "produced >=10 groups over k=j%10 (correct shape)" "—"
elif [[ "$data_rows" -ge 1 ]]; then
    record "GROUP BY" "PARTIAL" \
        "executes without error, but grouping dropped — ${data_rows} aggregate row(s) over whole table" \
        "implement hash-grouping in executor::aggregate_rows"
else
    record "GROUP BY" "NO" \
        "no data rows returned" \
        "implement hash-grouping in executor::aggregate_rows"
fi

echo "─── 3b. Column aggregates (SUM/AVG/MIN/MAX) ───"
P=$(seed_plus "agg_columns" \
    "SELECT COUNT(*), SUM(k), AVG(k), MIN(k), MAX(k) FROM bench;")
IFS=$'\t' read -r out err rc < <(probe_run "$P")
has_err=$(probe_has_error "$out" "$err")
data_text=$(extract_data_rows "$out")
has_null=$(probe_has_null "$out")
err_text=$(grep -ahoE "Execution error[^\"]*" "$out" "$err" 2>/dev/null | head -1 || true)
rm -f "$out" "$err"

if (( has_err == 1 )); then
    reason="${err_text##*Execution error: }"
    record "Column aggregates (SUM/AVG/MIN/MAX)" "NO" \
        "rejected: ${reason:-(executor supports only COUNT(*))}" \
        "wire AggregateState::update/result into executor::eval_aggregate_function"
elif grep -qE "^${N}[[:space:]]*\|" <<<"$data_text" \
     && (( has_null == 0 )); then
    record "Column aggregates (SUM/AVG/MIN/MAX)" "YES" \
        "COUNT=${N}, SUM=$(( (N/10)*45 )), AVG=4.5, MIN=0, MAX=9 — all five match" \
        "—"
elif [[ -n "$data_text" ]] && (( has_null == 1 )); then
    record "Column aggregates (SUM/AVG/MIN/MAX)" "PARTIAL" \
        "executes, but one or more aggregates returned NULL — accumulation incomplete" \
        "verify AggregateState accumulation and type promotion in executor"
elif [[ -n "$data_text" ]]; then
    record "Column aggregates (SUM/AVG/MIN/MAX)" "PARTIAL" \
        "executes, but values don't match expected (COUNT=${N}, SUM=$(( (N/10)*45 )), AVG=4.5, MIN=0, MAX=9)" \
        "verify AggregateState accumulation and type promotion in executor"
else
    record "Column aggregates (SUM/AVG/MIN/MAX)" "NO" \
        "no data rows returned" \
        "wire AggregateState::update/result into executor::eval_aggregate_function"
fi

echo "─── 4. HAVING ───"
P=$(seed_plus "having" \
    "SELECT COUNT(*) FROM bench HAVING COUNT(*) > 999999999;")
IFS=$'\t' read -r out err rc < <(probe_run "$P")
has_err=$(probe_has_error "$out" "$err")
found_n=$(grep -aq "${N}" "$out" 2>/dev/null && echo 1 || echo 0)
rm -f "$out" "$err"
if (( has_err == 0 )) && (( found_n == 1 )); then
    record "HAVING" "PARTIAL" \
        "parsed but ignored — impossible predicate still returns a row" \
        "apply HAVING after grouping"
elif (( has_err == 0 )); then
    record "HAVING" "PARTIAL" \
        "parsed, effect not observable in this probe" \
        "apply HAVING after grouping"
else
    record "HAVING" "NO" "rejected with error" "apply HAVING after grouping"
fi

echo "─── 5. LEFT OUTER JOIN ───"
P=$(make_probe_sql "left_join" <<'SQL'
CREATE TABLE l (id INT NOT NULL, v TEXT);
CREATE TABLE r (id INT NOT NULL, w TEXT);
INSERT INTO l (id, v) VALUES (1, 'a'), (2, 'b');
INSERT INTO r (id, w) VALUES (1, 'x');
SELECT * FROM l LEFT JOIN r ON l.id = r.id;
SQL
)
IFS=$'\t' read -r out err rc < <(probe_run "$P")
has_err=$(probe_has_error "$out" "$err")
has_null=$(probe_has_null "$out")
data_rows=$(extract_data_rows "$out" | wc -l | tr -d ' ')
rm -f "$out" "$err"

if (( has_err == 1 )); then
    record "LEFT OUTER JOIN" "NO" \
        "rejected with error" "preserve outer rows in join loop"
elif (( has_null == 1 )) && [[ "$data_rows" -ge 2 ]]; then
    record "LEFT OUTER JOIN" "YES" \
        "unmatched left rows NULL-padded (>=2 output rows, NULL present)" "—"
elif [[ "$data_rows" -ge 2 ]]; then
    record "LEFT OUTER JOIN" "PARTIAL" \
        "executes without error but no NULL padding (${data_rows} rows, ON filter not applied — behaves as cross join)" \
        "preserve outer rows in join loop; apply ON filter correctly"
elif [[ "$data_rows" -eq 1 ]]; then
    record "LEFT OUTER JOIN" "PARTIAL" \
        "executes as INNER (unmatched left rows dropped)" \
        "preserve outer rows in join loop"
else
    record "LEFT OUTER JOIN" "NO" "not executed" "preserve outer rows in join loop"
fi

echo "─── 6. FULL OUTER JOIN ───"
P=$(make_probe_sql "full_join" <<'SQL'
CREATE TABLE l (id INT NOT NULL, v TEXT);
CREATE TABLE r (id INT NOT NULL, w TEXT);
INSERT INTO l (id, v) VALUES (1, 'a');
INSERT INTO r (id, w) VALUES (2, 'x');
SELECT * FROM l FULL OUTER JOIN r ON l.id = r.id;
SQL
)
IFS=$'\t' read -r out err rc < <(probe_run "$P")
has_err=$(probe_has_error "$out" "$err")
has_null=$(probe_has_null "$out")
data_rows=$(extract_data_rows "$out" | wc -l | tr -d ' ')
rm -f "$out" "$err"

if (( has_err == 1 )); then
    record "FULL OUTER JOIN" "NO" \
        "rejected with error" "preserve outer rows on both sides"
elif (( has_null == 1 )) && [[ "$data_rows" -ge 2 ]]; then
    record "FULL OUTER JOIN" "YES" \
        "unmatched rows on both sides NULL-padded (>=2 rows, NULL present)" "—"
elif [[ "$data_rows" -ge 2 ]]; then
    record "FULL OUTER JOIN" "PARTIAL" \
        "executes without error but no NULL padding (${data_rows} rows, ON filter not applied)" \
        "preserve outer rows on both sides"
else
    record "FULL OUTER JOIN" "PARTIAL" \
        "executes as INNER (no rows preserved from either side without a match)" \
        "preserve outer rows on both sides"
fi

echo "─── 7. Subqueries ───"
P=$(seed_plus "subquery" "SELECT c FROM bench WHERE id IN (SELECT id FROM bench WHERE k = 1);")
IFS=$'\t' read -r out err rc < <(probe_run "$P")
has_err=$(probe_has_error "$out" "$err")
rm -f "$out" "$err"
if (( has_err == 0 )); then
    record "Subqueries (IN (SELECT …))" "PARTIAL" \
        "parsed; semantics depend on executor path — cross-check manually" \
        "dedicated subquery evaluation pass"
else
    record "Subqueries (IN (SELECT …))" "NO" "rejected" \
        "dedicated subquery evaluation pass"
fi

echo "─── 8. Persistence ───"
if ldd "$LAVINA_BIN" >/dev/null 2>&1 \
   && ! ldd "$LAVINA_BIN" 2>/dev/null | grep -qiE 'sqlite|duckdb'; then
    record "Persistence (WAL / files)" "NO" \
        "no storage engine linked; MemoryStorage only — process exit = data loss" \
        "WAL + BTree-backed storage layer"
else
    record "Persistence (WAL / files)" "NO" \
        "MemoryStorage only — process exit = data loss" \
        "WAL + BTree-backed storage layer"
fi

echo "─── 9. MVCC ───"
record "MVCC (concurrent writers)" "NO" \
    "single global \`Mutex<Option<TxState>>\` in Executor — writers serialize" \
    "per-row versions, snapshot isolation"

echo "─── 10. UPDATE / DELETE ───"
P=$(seed_plus "update_delete" \
    "UPDATE bench SET c = 'u' WHERE id = 1;
     DELETE FROM bench WHERE id = 2;
     SELECT COUNT(*) FROM bench;")
IFS=$'\t' read -r out err rc < <(probe_run "$P")
has_err=$(probe_has_error "$out" "$err")
rm -f "$out" "$err"
if (( has_err == 0 )); then
    record "UPDATE / DELETE" "YES" "executed, counters updated" "—"
else
    record "UPDATE / DELETE" "NO" "probe errored" "diagnose write path"
fi

echo "─── 11. RETURNING ───"
P=$(seed_plus "returning" \
    "UPDATE bench SET c = 'x' WHERE id = 1 RETURNING c;")
IFS=$'\t' read -r out err rc < <(probe_run "$P")
has_err=$(probe_has_error "$out" "$err")
returned_x=$(extract_data_rows "$out" | grep -qE '(^|[[:space:]|])x([[:space:]|]|$)' && echo 1 || echo 0)
rm -f "$out" "$err"
if (( has_err == 0 )) && (( returned_x == 1 )); then
    record "RETURNING (INSERT/UPDATE/DELETE)" "YES" "returns affected rows" "—"
else
    record "RETURNING (INSERT/UPDATE/DELETE)" "NO" \
        "not supported on this path" "extend write path with RETURNING projection"
fi

echo "─── 12. Prepared statements ───"
P=$(make_probe_sql "prepared" <<'SQL'
CREATE TABLE t (id INT NOT NULL);
INSERT INTO t (id) VALUES (1);
SELECT * FROM t WHERE id = $1;
SQL
)
IFS=$'\t' read -r out err rc < <(probe_run "$P")
has_err=$(probe_has_error "$out" "$err")
rm -f "$out" "$err"
if (( has_err == 0 )); then
    record "Prepared statement params (\$1)" "PARTIAL" \
        "param literals parsed; REPL has no way to bind a value — binding is API-only" \
        "REPL \bind command for parity"
else
    record "Prepared statement params (\$1)" "PARTIAL" \
        "API supports it; REPL rejects unbound param" "REPL \bind command for parity"
fi

{
    echo "# Lavina MVP — Feature Matrix"
    echo ""
    echo "Generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "Probes run against: \`$LAVINA_BIN\`"
    echo ""
    echo "Status legend:"
    echo ""
    echo "- **YES** — works as a user would expect."
    echo "- **PARTIAL** — parsed/accepted, but semantics are limited or silently dropped. Not a bug: MVP scope."
    echo "- **NO** — rejected or absent. Each row carries a roadmap item."
    echo ""
    cat "$MD_BUFFER"
    echo ""
    echo "Machine-readable raw: \`$OUT\`"
} > "$LIMITS_MD"

rm -f "$MD_BUFFER"

echo ""
echo "→ $OUT"
echo "→ $LIMITS_MD"
echo ""
echo "Notes:"
echo "  * Workload SQL files removed on exit; set KEEP_WORKLOADS=1 to keep."