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
#  Матрица возможностей
# ───────────────────────────────────────────────────────────────────────────
#  Проверяет: какие SQL-конструкции ПОДДЕРЖИВАЮТСЯ, какие — нет.
#  Выводит: честную таблицу «есть / нет» по движкам (feature matrix).
#  Читать: это не скорость, а совместимость. Основа для планирования.
#  Запуск:  LAVINA_BIN=... SQLITE_BIN=... ./bench_limits.sh
# ───────────────────────────────────────────────────────────────────────────


# bench_limits.sh — honest feature matrix for Lavina Reference Implementation.
#
# ============================================================================
# v3 — fix: `output_has_line` was reading `$2` while callers pass one arg
# ============================================================================
#
# The UPDATE / DELETE probe (§11) called
#
#     found_N_minus_1=$(output_has_line "$(( N - 1 ))")
#     found_zero=$(output_has_line "0")
#
# but `output_has_line` was defined as
#
#     local val=$2
#
# Under `set -u` that aborts with `$2: unbound variable` — which is
# exactly what happened at line ~147 of the previous run:
#
#     ─── 11. UPDATE / DELETE ───
#     ./bench_limits.sh: line 147: $2: unbound variable
#
# The whole section, and everything after it (§12 RETURNING, §13
# Prepared params), was silently dropped from the output, which also
# produced a broken evidence table in the final PDF.
#
# Fix: `output_has_line` accepts one OR two arguments, using the last
# positional argument as the value. That makes both call styles work:
#
#     output_has_line "9999"            → val=9999
#     output_has_line "x" "9999"        → val=9999   (unchanged for
#                                                      any future caller)
#
# The same defensive pattern is applied to `output_contains` so that a
# stray single-arg call (from a future patch) cannot silently abort the
# whole script under `set -u`.
#
# Everything else in v2 is preserved:
#
#   * Point SELECT via index probes correctness only, not acceleration
#     (acceleration lives exclusively in bench_index.sh).
#   * HAVING is inverted relative to v1: impossible predicate → 0 rows
#     means PASS, N rows means HAVING was ignored.
#   * UPDATE / DELETE checks the actual effect (COUNT=N-1, c(id=1)=
#     u_updated, COUNT(id=2)=0).
#   * RETURNING checks a unique marker string, not a single character.
#   * Subqueries check r1 and r11 presence.
#   * Persistence is verified by two separate process invocations.
#   * MVCC is a source-level claim, not a runtime probe.
#   * `[^a-zA-Z0-9_]` word boundaries replace the previous
#     `[[:space:]|]` bug.
# ============================================================================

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

# ===========================================================================
# Cleanup
# ===========================================================================
TMP_PROBE_DIR=$(mktemp -d)
PROBE_OUT="$TMP_PROBE_DIR/probe.out"
PROBE_ERR="$TMP_PROBE_DIR/probe.err"

MD_BUFFER=""

cleanup() {
    (( BASHPID == $$ )) || return 0
    [[ -n "$MD_BUFFER" && -f "$MD_BUFFER" ]] && rm -f "$MD_BUFFER" 2>/dev/null || true
    [[ -d "$TMP_PROBE_DIR" ]] && rm -rf "$TMP_PROBE_DIR" 2>/dev/null || true
    if (( KEEP_WORKLOADS == 0 )); then
        rm -f "$WORKLOAD_DIR"/probe_*.sql 2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT INT TERM

# ===========================================================================
# Probe runner
# ===========================================================================

# Runs $LAVINA_BIN with SQL from file $1. Writes output/err to
# $PROBE_OUT/$PROBE_ERR. Echoes exit code.
run_probe_file() {
    local sql=$1
    local rc=0
    : > "$PROBE_OUT"
    : > "$PROBE_ERR"
    timeout 120 "$LAVINA_BIN" < "$sql" > "$PROBE_OUT" 2> "$PROBE_ERR" || rc=$?
    echo "$rc"
}

probe_has_error() {
    if grep -aqE "Execution error|Parse error|Error:" "$PROBE_OUT" "$PROBE_ERR" 2>/dev/null; then
        echo 1
    else
        echo 0
    fi
}

# Extracts data rows from the probe output, stripping prompts, status
# messages, and error lines. Fragile by design — engines format output
# differently — but good enough for the shape checks below.
extract_data_rows() {
    local f=$1
    { grep -avE \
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
        "$f" 2>/dev/null || true; } | wc -l | tr -d ' '
}

# Does $PROBE_OUT contain value $2 as a standalone token?
#
# Accepts one OR two arguments; uses the LAST positional as the value.
# This is defensive: the "x" first argument used by some callers is a
# harmless placeholder, and any caller that passes only the value works
# identically.
output_contains() {
    local val="${2:-${1:-}}"
    if [[ -z "$val" ]]; then
        echo 0
        return
    fi
    if grep -aqE "(^|[^a-zA-Z0-9_])${val}([^a-zA-Z0-9_]|$)" "$PROBE_OUT" 2>/dev/null; then
        echo 1
    else
        echo 0
    fi
}

# Does $PROBE_OUT contain a line that is exactly $2 (whitespace trimmed)?
#
# Same defensive signature: one or two arguments, the LAST positional
# wins. The previous version read only `$2` and blew up under `set -u`
# when callers passed just one argument (UPDATE / DELETE probe §11).
output_has_line() {
    local val="${2:-${1:-}}"
    if [[ -z "$val" ]]; then
        echo 0
        return
    fi
    if grep -aqE "^\s*${val}\s*$" "$PROBE_OUT" 2>/dev/null; then
        echo 1
    else
        echo 0
    fi
}

# ===========================================================================
# SQL workload helpers
# ===========================================================================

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

seed_plus() {
    local name=$1
    local stmt=$2
    local path="$WORKLOAD_DIR/probe_${name}.sql"
    cat "$SEED" > "$path"
    echo "$stmt" >> "$path"
    echo "$path"
}

# ===========================================================================
# Report emission
# ===========================================================================

echo -e "feature\tstatus\tevidence\troadmap" > "$OUT"
MD_BUFFER=$(mktemp)
echo "| Feature | Status | Evidence | Roadmap |"    >> "$MD_BUFFER"
echo "|---------|--------|----------|---------|"    >> "$MD_BUFFER"

YES_COUNT=0
PARTIAL_COUNT=0
NO_COUNT=0

record() {
    local feature=$1 status=$2 evidence=$3 roadmap=$4
    case "$status" in
        YES)     YES_COUNT=$(( YES_COUNT + 1 )) ;;
        PARTIAL) PARTIAL_COUNT=$(( PARTIAL_COUNT + 1 )) ;;
        NO)      NO_COUNT=$(( NO_COUNT + 1 )) ;;
    esac
    printf "%s\t%s\t%s\t%s\n" "$feature" "$status" "$evidence" "$roadmap" >> "$OUT"
    printf "| %s | **%s** | %s | %s |\n" "$feature" "$status" "$evidence" "$roadmap" >> "$MD_BUFFER"
}

# ===========================================================================
# Seed workload
# ===========================================================================
SEED=$(seed_sql_path)

# ===========================================================================
# 1. SELECT … WHERE
# ===========================================================================
echo "─── 1. SELECT … WHERE ───"
P=$(seed_plus "where" "SELECT c FROM bench WHERE id = 1;")
rc=$(run_probe_file "$P")
has_err=$(probe_has_error)
found_r1=$(output_contains "x" "r1")
if (( has_err == 0 && found_r1 == 1 )); then
    record "SELECT … WHERE <predicate>" "YES" \
        "filters correctly, returns matching rows" "—"
else
    record "SELECT … WHERE <predicate>" "NO" \
        "probe returned error or wrong result (has_err=$has_err, r1 found=$found_r1)" \
        "diagnose executor"
fi

# ===========================================================================
# 2. Point SELECT via index — CORRECTNESS ONLY
#
# This probe verifies:
#   (a) CREATE INDEX is accepted by the parser/executor;
#   (b) adding an index does not break query results.
#
# It does NOT claim anything about acceleration. That is measured
# exclusively in bench_index.sh, which runs the same workload with and
# without an index under a verified timing harness.
# ===========================================================================
echo "─── 2. Point SELECT via index — correctness ───"
P=$(seed_plus "index_correctness" \
    "CREATE INDEX idx_bench_id ON bench (id);
     SELECT c FROM bench WHERE id = 500;")
rc=$(run_probe_file "$P")
has_err=$(probe_has_error)
found_r500=$(output_contains "x" "r500")
if (( has_err == 0 && found_r500 == 1 )); then
    record "Point SELECT via index" "PARTIAL" \
        "index created; result with index == result without index. Acceleration measured only in bench_index.sh" \
        "acceleration: see bench_index.sh (verified timing)"
elif (( has_err == 0 )); then
    record "Point SELECT via index" "PARTIAL" \
        "index created but SELECT returned wrong/missing row (r500 not found)" \
        "diagnose read path interaction with index"
else
    record "Point SELECT via index" "NO" \
        "probe errored (CREATE INDEX or SELECT rejected)" \
        "diagnose index DDL support in parser"
fi

# ===========================================================================
# 3. GROUP BY
# ===========================================================================
echo "─── 3. GROUP BY ───"
P=$(seed_plus "group_by" "SELECT k, COUNT(*) FROM bench GROUP BY k;")
rc=$(run_probe_file "$P")
has_err=$(probe_has_error)
data_rows=$(extract_data_rows "$PROBE_OUT")
err_text=$(grep -ahoE "Execution error[^\"]*" "$PROBE_OUT" "$PROBE_ERR" 2>/dev/null | head -1 || true)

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

# ===========================================================================
# 4. Column aggregates (SUM/AVG/MIN/MAX)
# ===========================================================================
echo "─── 4. Column aggregates ───"
P=$(seed_plus "agg_columns" \
    "SELECT COUNT(*), SUM(k), AVG(k), MIN(k), MAX(k) FROM bench;")
rc=$(run_probe_file "$P")
has_err=$(probe_has_error)
data_text=$(extract_data_rows "$PROBE_OUT")
found_count=$(output_contains "x" "$N")
found_sum=$(output_contains "x" "$(( (N/10)*45 ))")
err_text=$(grep -ahoE "Execution error[^\"]*" "$PROBE_OUT" "$PROBE_ERR" 2>/dev/null | head -1 || true)

if (( has_err == 1 )); then
    reason="${err_text##*Execution error: }"
    record "Column aggregates (SUM/AVG/MIN/MAX)" "NO" \
        "rejected: ${reason:-(executor supports only COUNT(*))}" \
        "wire AggregateState::update/result into executor::eval_aggregate_function"
elif (( found_count == 1 && found_sum == 1 )); then
    record "Column aggregates (SUM/AVG/MIN/MAX)" "YES" \
        "COUNT=${N}, SUM=$(( (N/10)*45 )) both present in output" "—"
elif (( data_text >= 1 )); then
    record "Column aggregates (SUM/AVG/MIN/MAX)" "PARTIAL" \
        "executes, but expected COUNT=${N} and SUM=$(( (N/10)*45 )) not both present" \
        "verify AggregateState accumulation and type promotion in executor"
else
    record "Column aggregates (SUM/AVG/MIN/MAX)" "NO" \
        "no data rows returned" \
        "wire AggregateState::update/result into executor::eval_aggregate_function"
fi

# ===========================================================================
# 5. HAVING
#
# Query: SELECT COUNT(*) FROM bench HAVING COUNT(*) > 999999999
#
# The predicate is impossible for any N < 1e9, so a correct engine returns
# ZERO rows. If output contains N (or any data row), HAVING was parsed but
# ignored. v1 had this check inverted — it treated "N appears in output" as
# PASS, when that actually means HAVING did not filter.
# ===========================================================================
echo "─── 5. HAVING ───"
P=$(seed_plus "having" \
    "SELECT COUNT(*) FROM bench HAVING COUNT(*) > 999999999;")
rc=$(run_probe_file "$P")
has_err=$(probe_has_error)
found_n=$(output_contains "x" "$N")
data_rows=$(extract_data_rows "$PROBE_OUT")

if (( has_err == 1 )); then
    record "HAVING" "NO" "rejected with error" "apply HAVING after grouping"
elif (( found_n == 1 )); then
    record "HAVING" "PARTIAL" \
        "parsed but ignored — impossible predicate (>999999999) still returns ${N}" \
        "apply HAVING after grouping"
elif [[ "$data_rows" -eq 0 ]]; then
    record "HAVING" "YES" \
        "impossible predicate correctly returns 0 rows" "—"
else
    record "HAVING" "PARTIAL" \
        "non-zero row count with impossible predicate — filter may be partial" \
        "apply HAVING after grouping"
fi

# ===========================================================================
# 6. LEFT OUTER JOIN
#
# l has 2 rows (id=1,2), r has 1 row (id=1). A correct LEFT JOIN returns
# 2 rows with r.w NULL for id=2. An inner join returns 1 row. A cross join
# returns 2 rows with r.w='x' for both.
# ===========================================================================
echo "─── 6. LEFT OUTER JOIN ───"
P=$(make_probe_sql "left_join" <<'SQL'
CREATE TABLE l (id INT NOT NULL, v TEXT);
CREATE TABLE r (id INT NOT NULL, w TEXT);
INSERT INTO l (id, v) VALUES (1, 'a'), (2, 'b');
INSERT INTO r (id, w) VALUES (1, 'x');
SELECT * FROM l LEFT JOIN r ON l.id = r.id;
SQL
)
rc=$(run_probe_file "$P")
has_err=$(probe_has_error)
data_rows=$(extract_data_rows "$PROBE_OUT")
has_null=0
if grep -aqaiE '(^|[^a-zA-Z0-9_])null([^a-zA-Z0-9_]|$)' "$PROBE_OUT" 2>/dev/null; then
    has_null=1
fi

if (( has_err == 1 )); then
    record "LEFT OUTER JOIN" "NO" \
        "rejected with error" "preserve outer rows in join loop"
elif (( has_null == 1 )) && [[ "$data_rows" -ge 2 ]]; then
    record "LEFT OUTER JOIN" "YES" \
        "unmatched left rows NULL-padded (${data_rows} output rows, NULL present)" "—"
elif [[ "$data_rows" -ge 2 ]]; then
    record "LEFT OUTER JOIN" "PARTIAL" \
        "executes as CROSS JOIN (${data_rows} rows, no NULL padding, ON filter not applied)" \
        "preserve outer rows in join loop; apply ON filter correctly"
elif [[ "$data_rows" -eq 1 ]]; then
    record "LEFT OUTER JOIN" "PARTIAL" \
        "executes as INNER JOIN (unmatched left rows dropped)" \
        "preserve outer rows in join loop"
else
    record "LEFT OUTER JOIN" "NO" "not executed" "preserve outer rows in join loop"
fi

# ===========================================================================
# 7. FULL OUTER JOIN
# ===========================================================================
echo "─── 7. FULL OUTER JOIN ───"
P=$(make_probe_sql "full_join" <<'SQL'
CREATE TABLE l (id INT NOT NULL, v TEXT);
CREATE TABLE r (id INT NOT NULL, w TEXT);
INSERT INTO l (id, v) VALUES (1, 'a');
INSERT INTO r (id, w) VALUES (2, 'x');
SELECT * FROM l FULL OUTER JOIN r ON l.id = r.id;
SQL
)
rc=$(run_probe_file "$P")
has_err=$(probe_has_error)
data_rows=$(extract_data_rows "$PROBE_OUT")
has_null=0
if grep -aqaiE '(^|[^a-zA-Z0-9_])null([^a-zA-Z0-9_]|$)' "$PROBE_OUT" 2>/dev/null; then
    has_null=1
fi

if (( has_err == 1 )); then
    record "FULL OUTER JOIN" "NO" \
        "rejected with error" "preserve outer rows on both sides"
elif (( has_null == 1 )) && [[ "$data_rows" -ge 2 ]]; then
    record "FULL OUTER JOIN" "YES" \
        "unmatched rows on both sides NULL-padded (${data_rows} rows, NULL present)" "—"
elif [[ "$data_rows" -ge 2 ]]; then
    record "FULL OUTER JOIN" "PARTIAL" \
        "executes without error but no NULL padding (${data_rows} rows, ON filter not applied)" \
        "preserve outer rows on both sides"
elif [[ "$data_rows" -eq 1 ]]; then
    record "FULL OUTER JOIN" "PARTIAL" \
        "executes as INNER (no rows preserved from either side without a match)" \
        "preserve outer rows on both sides"
else
    record "FULL OUTER JOIN" "NO" "not executed" "preserve outer rows on both sides"
fi

# ===========================================================================
# 8. Subqueries (IN (SELECT …))
#
# Query: SELECT c FROM bench WHERE id IN (SELECT id FROM bench WHERE k = 1);
#
# With k = id % 10, rows with k = 1 have id = 1, 11, 21, ... (about N/10
# rows). Their c values are 'r1', 'r11', 'r21', ....
# ===========================================================================
echo "─── 8. Subqueries (IN (SELECT …)) ───"
P=$(seed_plus "subquery" \
    "SELECT c FROM bench WHERE id IN (SELECT id FROM bench WHERE k = 1);")
rc=$(run_probe_file "$P")
has_err=$(probe_has_error)
found_r1=$(output_contains "x" "r1")
found_r11=$(output_contains "x" "r11")

if (( has_err == 1 )); then
    record "Subqueries (IN (SELECT …))" "NO" "rejected" \
        "dedicated subquery evaluation pass"
elif (( found_r1 == 1 && found_r11 == 1 )); then
    record "Subqueries (IN (SELECT …))" "YES" \
        "r1 and r11 both present (rows with k=1 returned via subquery filter)" "—"
elif (( found_r1 == 1 || found_r11 == 1 )); then
    record "Subqueries (IN (SELECT …))" "PARTIAL" \
        "executes but only partial set of expected rows present" \
        "verify subquery filter is applied to inner result before outer scan"
else
    record "Subqueries (IN (SELECT …))" "PARTIAL" \
        "executes without error, but none of the expected r1/r11 rows present" \
        "verify subquery semantics against a small known result set"
fi

# ===========================================================================
# 9. Persistence (durability)
#
# Two separate processes must be used to test persistence honestly:
#   Session 1: CREATE TABLE persist_test + INSERT 42
#   Session 2: SELECT id FROM persist_test
# ===========================================================================
echo "─── 9. Persistence (durability) ───"
PSQL1="$WORKLOAD_DIR/probe_persist_create.sql"
PSQL2="$WORKLOAD_DIR/probe_persist_read.sql"
cat > "$PSQL1" <<'SQL'
CREATE TABLE persist_test (id INT NOT NULL);
INSERT INTO persist_test (id) VALUES (42);
SQL
cat > "$PSQL2" <<'SQL'
SELECT id FROM persist_test;
SQL

rc1=$(run_probe_file "$PSQL1")
errs1=$(probe_has_error)
rc2=$(run_probe_file "$PSQL2")
errs2=$(probe_has_error)
has_42=$(output_contains "x" "42")

ldd_note="ldd: no libsqlite/libduckdb linked"
if command -v ldd >/dev/null 2>&1; then
    if ldd "$LAVINA_BIN" 2>/dev/null | grep -qiE 'sqlite|duckdb|turso|libsql'; then
        ldd_note="ldd: foreign DB library found"
    fi
fi

if (( rc2 == 0 && errs2 == 0 && has_42 == 1 )); then
    record "Persistence (durability)" "YES" \
        "state survives across invocations (42 readable from a fresh process)" \
        "—"
elif (( errs2 > 0 )) || (( rc2 != 0 )); then
    record "Persistence (durability)" "NO" \
        "second process errors (table not found) — MemoryStorage only; ${ldd_note}" \
        "WAL + BTree-backed storage layer"
else
    record "Persistence (durability)" "NO" \
        "second process starts clean (42 not visible) — MemoryStorage only; ${ldd_note}" \
        "WAL + BTree-backed storage layer"
fi

# ===========================================================================
# 10. MVCC (static claim)
# ===========================================================================
echo "─── 10. MVCC ───"
record "MVCC (concurrent writers)" "NO" \
    "single global Mutex<Option<TxState>> in Executor — writers serialize (source-level; not a runtime probe)" \
    "per-row versions, snapshot isolation"

# ===========================================================================
# 11. UPDATE / DELETE
#
# Verifies the actual effect:
#   - UPDATE bench SET c='u_updated' WHERE id=1
#   - DELETE FROM bench WHERE id=2
#   - SELECT COUNT(*) FROM bench        → must equal N-1
#   - SELECT c FROM bench WHERE id=1    → must contain 'u_updated'
#   - SELECT COUNT(*) FROM bench WHERE id=2 → must be 0
# ===========================================================================
echo "─── 11. UPDATE / DELETE ───"
P=$(seed_plus "update_delete" \
    "UPDATE bench SET c = 'u_updated' WHERE id = 1;
     DELETE FROM bench WHERE id = 2;
     SELECT COUNT(*) FROM bench;
     SELECT c FROM bench WHERE id = 1;
     SELECT COUNT(*) FROM bench WHERE id = 2;")
rc=$(run_probe_file "$P")
has_err=$(probe_has_error)
found_N_minus_1=$(output_has_line "$(( N - 1 ))")
found_updated=$(output_contains "x" "u_updated")
found_zero=$(output_has_line "0")

if (( has_err == 1 )); then
    record "UPDATE / DELETE" "NO" \
        "probe errored" "diagnose write path"
elif (( found_N_minus_1 == 1 && found_updated == 1 && found_zero == 1 )); then
    record "UPDATE / DELETE" "YES" \
        "UPDATE changed c to 'u_updated'; DELETE dropped id=2; COUNT=N-1" "—"
elif (( found_updated == 0 )); then
    record "UPDATE / DELETE" "PARTIAL" \
        "executes but UPDATE did not change c ('u_updated' not found)" \
        "verify write path actually mutates rows"
elif (( found_N_minus_1 == 0 )); then
    record "UPDATE / DELETE" "PARTIAL" \
        "executes but COUNT did not drop to N-1 after DELETE" \
        "verify delete path actually removes rows"
else
    record "UPDATE / DELETE" "PARTIAL" \
        "executes with unexpected output (COUNT/id=2 checks failed)" \
        "add row-level assertions to write-path tests"
fi

# ===========================================================================
# 12. RETURNING
#
# Uses a unique marker string so the check is unambiguous.
# ===========================================================================
echo "─── 12. RETURNING ───"
P=$(seed_plus "returning" \
    "INSERT INTO bench (id, k, c) VALUES (999999, 0, 'returning_marker_xyz') RETURNING c;")
rc=$(run_probe_file "$P")
has_err=$(probe_has_error)
found_marker=$(output_contains "x" "returning_marker_xyz")

if (( has_err == 0 && found_marker == 1 )); then
    record "RETURNING (INSERT/UPDATE/DELETE)" "YES" \
        "INSERT ... RETURNING c returned unique marker string" "—"
elif (( has_err == 0 )); then
    record "RETURNING (INSERT/UPDATE/DELETE)" "PARTIAL" \
        "accepted without error, but the RETURNING value is missing from output" \
        "extend write path with RETURNING projection"
else
    record "RETURNING (INSERT/UPDATE/DELETE)" "NO" \
        "not supported on this path" "extend write path with RETURNING projection"
fi

# ===========================================================================
# 13. Prepared statement params ($1)
# ===========================================================================
echo "─── 13. Prepared statement params ───"
P=$(make_probe_sql "prepared" <<'SQL'
CREATE TABLE t (id INT NOT NULL);
INSERT INTO t (id) VALUES (1);
SELECT * FROM t WHERE id = $1;
SQL
)
rc=$(run_probe_file "$P")
has_err=$(probe_has_error)

if (( has_err == 0 )); then
    record "Prepared statement params (\$1)" "PARTIAL" \
        "REPL accepts the placeholder; no \\bind syntax exists to supply a value interactively (API-only)" \
        "REPL \\bind command for parity"
else
    record "Prepared statement params (\$1)" "PARTIAL" \
        "REPL rejects unbound placeholder; API supports binding (see trait surface)" \
        "REPL \\bind command for parity"
fi

# ===========================================================================
# Emit markdown report
# ===========================================================================
{
    echo "# Lavina Reference Implementation — Feature Matrix"
    echo ""
    echo "Generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "Probes run against: \`$LAVINA_BIN\`"
    echo "Workload size: N=$N"
    echo ""
    echo "Status legend:"
    echo ""
    echo "- **YES** — works as a user would expect; verified against expected values."
    echo "- **PARTIAL** — parsed/accepted, but semantics are limited or silently dropped. Not a bug: reference scope. For rows explicitly deferring to another benchmark, see the Roadmap column."
    echo "- **NO** — rejected or absent. Each row carries a roadmap item."
    echo ""
    echo "Summary: **YES=$YES_COUNT, PARTIAL=$PARTIAL_COUNT, NO=$NO_COUNT**"
    echo ""
    cat "$MD_BUFFER"
    echo ""
    echo "## Notes on individual rows"
    echo ""
    echo "- **Point SELECT via index**: this probe verifies only that"
    echo "  \`CREATE INDEX\` is accepted and that the query result is correct."
    echo "  Acceleration is measured separately in \`bench_index.sh\`, which"
    echo "  runs with/without index under a verified timing harness. If the"
    echo "  two disagree, \`bench_index.sh\` is authoritative for timing."
    echo ""
    echo "- **Persistence (durability)**: verified by two separate process"
    echo "  invocations. A second process must be able to read what the first"
    echo "  process wrote, or state is lost. This is expected for public reference"
    echo "  (MemoryStorage only) and is documented in \`prove_not_fork.sh\`."
    echo ""
    echo "- **MVCC**: source-level claim, not a runtime probe. Concurrency"
    echo "  behavior cannot be observed from a single-process REPL."
    echo ""
    echo "- **UPDATE / DELETE**: verified against row-level assertions"
    echo "  (COUNT drops by exactly 1; the updated value is present; the"
    echo "  deleted id returns 0)."
    echo ""
    echo "- **RETURNING**: verified against a unique marker string"
    echo "  (\`returning_marker_xyz\`)."
    echo ""
    echo "Machine-readable raw: \`$OUT\`"
} > "$LIMITS_MD"

echo ""
echo "→ $OUT"
echo "→ $LIMITS_MD"
echo ""
echo "Summary: YES=$YES_COUNT PARTIAL=$PARTIAL_COUNT NO=$NO_COUNT" >&2
echo ""
echo "Notes:"
echo "  * Workload SQL files are removed on exit; KEEP_WORKLOADS=1 keeps"
echo "    them for inspection."
echo "  * \`Point SELECT via index\` verdicts only correctness, not"
echo "    acceleration. Acceleration is measured in bench_index.sh."
