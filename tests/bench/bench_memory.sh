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
#  Память — peak RSS
# ───────────────────────────────────────────────────────────────────────────
#  Проверяет: пиковое потребление памяти при загрузке N строк.
#  Замеряет: rss_kb через /usr/bin/time -v.
#  Читать: сравнивайте Lavina vs SQLite vs Turso. Разница 1.4× — норма.
#  Запуск:  LAVINA_BIN=... N=10000 ./bench_memory.sh
# ───────────────────────────────────────────────────────────────────────────


# Copyright (c) 2026 KVANTT LLC (INN 5024262519, OGRN 1265000044748).
# Author: Puzanov Andrey Anatolyevich <cp@lavinadb.com>.
# Contact: cp@lavinadb.com · www.lavinadb.com
# Watermark: v0.0 @ 12.11.2026.
#
# ============================================================================
# bench_memory.sh — peak RSS while loading N rows, per engine.
# ============================================================================
#
# v2 changes vs v1:
#
#   1. SCHEMA COMPATIBILITY WITH run_all.sh §5.
#      v1 emitted  engine, n, rss_after_insert_mb, bytes_per_row, verdict
#      §5 emits    engine, n, rss_kb, verdict
#
#      run_all.sh's compute_winners() / summary_row() look up columns BY
#      NAME via `cell "$OUT/bench_memory.tsv" <engine> rss_kb ""`. A v1-
#      shaped file has no column named `rss_kb`, so cell() returns an
#      empty string for every engine and the dynamic report silently falls
#      back to "not enough data" for the RSS metric. That is the bug this
#      version fixes: the standalone script and §5 inline now produce the
#      SAME 4-column schema.
#
#   2. DERIVED SIDECAR.
#      The old rss_after_insert_mb and bytes_per_row columns are useful
#      for human inspection. They now live in a sidecar file:
#
#          ${OUT%.tsv}.derived.tsv
#              →  engine, n, rss_kb, rss_mb, bytes_per_row, verdict
#
#      The primary TSV is never extended with these columns — doing so
#      would re-break §5 compatibility the other way (a caller that reads
#      the primary file positionally would trip on the extra fields).
#
#   3. VERIFICATION.
#      The workload now ends with `SELECT COUNT(*) FROM bench;` and the
#      row count is verified. A run whose count does not match N is
#      marked VERIFY_FAIL and excluded from the derived file's bytes/row
#      math. §5 already does this for its inline path; the standalone
#      script previously did not, so standalone and inline rows had
#      different reliability guarantees.
#
#   4. HAVE_TIME == 0 → verdict NO_TIME.
#      v1 emitted rss_kb=0 and verdict=PASS when /usr/bin/time was
#      unavailable. That is silently misleading — 0 KB peak RSS is not
#      what happened, and a downstream consumer that reads only the
#      verdict column would happily rank the engine first. v2 emits
#      verdict=NO_TIME instead, and the derived file omits rss_mb and
#      bytes/row.
#
#   5. REPEATS.
#      Each (engine, N) pair is now measured REPEATS times (default 3)
#      and the median rss_kb is reported. This reduces noise on a value
#      that is inherently spiky (peak RSS includes allocator slack and
#      transient copies). Set REPEATS=1 to exactly match §5's single-run
#      behaviour.
#
# Everything else is preserved from v1: N_LIST loop, cleanup trap,
# /usr/bin/time detection, engine availability check, KEEP_WORKLOADS,
# WORKLOAD_DIR layout.
#
# ============================================================================

set -euo pipefail
if [[ -f "$HOME/.cargo/env" ]]; then source "$HOME/.cargo/env"; fi
export PATH="$HOME/.local/bin:$HOME/.turso:$PATH"

N_LIST="${N_LIST:-10000 100000}"
OUT="${OUT:-./bench_memory.tsv}"
WORKLOAD_DIR="${WORKLOAD_DIR:-./bench_workloads}"
KEEP_WORKLOADS="${KEEP_WORKLOADS:-0}"
REPEATS="${REPEATS:-3}"

# Sidecar path for derived (human-facing) metrics. If OUT ends in .tsv,
# replace the extension; otherwise append .derived.tsv to the full name.
if [[ "$OUT" == *.tsv ]]; then
    DERIVED="${OUT%.tsv}.derived.tsv"
else
    DERIVED="${OUT}.derived.tsv"
fi

mkdir -p "$WORKLOAD_DIR"

TURSO_BIN="${TURSO_BIN:-turso}"
LAVINA_BIN="${LAVINA_BIN:-./target/release/lavina}"
SQLITE_BIN="${SQLITE_BIN:-sqlite3}"

HAVE_TIME=0
if command -v /usr/bin/time >/dev/null 2>&1 && /usr/bin/time -v true >/dev/null 2>&1; then HAVE_TIME=1; fi

cleanup() {
    (( BASHPID == $$ )) || return 0
    if (( KEEP_WORKLOADS == 0 )); then
        rm -f "$WORKLOAD_DIR"/mem_*.sql 2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# ===========================================================================
# Workload: CREATE TABLE + batched INSERTs + final COUNT(*) verification.
# ===========================================================================
gen_insert() {
    local n=$1
    echo "CREATE TABLE bench (id INT NOT NULL, k INT NOT NULL, c TEXT);"
    local i=1
    while (( i <= n )); do
        local end=$(( i + 999 )); (( end > n )) && end=$n
        local line="INSERT INTO bench (id, k, c) VALUES "
        local first=1 j
        for (( j=i; j<=end; j++ )); do
            (( first )) || line+=", "
            line+="($j, $(( j % 100 )), 'r$j')"; first=0
        done
        line+=";"; echo "$line"; i=$(( end + 1 ))
    done
    echo "SELECT COUNT(*) FROM bench;"
}

# ===========================================================================
# One execution.
#
# Emits three tab-separated fields:
#   rss_kb   verdict   count_ok
#
# count_ok is 1 if the expected row count appeared in the output as a
# standalone value, 0 otherwise. The caller uses it to decide whether
# the rss_kb value is trustworthy for the derived file.
# ===========================================================================
run_measure_once() {
    local bin=$1 sql=$2 expected=$3
    local out err tfile rc=0
    out=$(mktemp); err=$(mktemp); tfile=$(mktemp)

    if (( HAVE_TIME == 1 )); then
        timeout 1800 /usr/bin/time -v -o "$tfile" "$bin" < "$sql" > "$out" 2> "$err" || rc=$?
    else
        : > "$tfile"
        timeout 1800 "$bin" < "$sql" > "$out" 2> "$err" || rc=$?
    fi

    local rss_kb=0
    if (( HAVE_TIME == 1 )); then
        rss_kb=$(grep -a "Maximum resident set size" "$tfile" 2>/dev/null \
            | awk -F': ' '{print $2}' | head -1 || echo 0)
        [[ -z "$rss_kb" ]] && rss_kb=0
    fi

    local errors
    errors=$( { grep -a -c -E "Execution error|Parse error|Error:" "$out" "$err" 2>/dev/null || true; } \
        | awk -F: '{s+=$NF} END {print s+0}' )
    errors=${errors:-0}

    local count_ok=0
    if grep -aqE "^\s*${expected}\s*$" "$out" 2>/dev/null; then
        count_ok=1
    elif grep -avE '^\s*(INSERT|UPDATE|DELETE|CREATE|DROP)\b' "$out" 2>/dev/null \
        | grep -aqE "(^|[^0-9a-zA-Z_])${expected}([^0-9a-zA-Z_]|$)"; then
        count_ok=1
    fi

    local verdict="PASS"
    (( rc == 124 ))              && verdict="TIMEOUT"
    (( rc != 0 && rc != 124 ))   && verdict="FAIL"
    (( errors > 0 ))             && verdict="ERROR"
    (( count_ok == 0 ))          && verdict="VERIFY_FAIL"
    if [[ "$verdict" == "PASS" ]] && (( HAVE_TIME == 0 )); then
        verdict="NO_TIME"
    fi

    printf "%s\t%s\t%d\n" "$rss_kb" "$verdict" "$count_ok"
    rm -f "$out" "$err" "$tfile"
}

# ===========================================================================
# Repeated measurement. Takes the median rss_kb over PASS repeats; if no
# PASS repeat exists, reports the first observed failure verdict and 0 KB.
#
# Emits two tab-separated fields:
#   rss_kb   verdict
# ===========================================================================
run_measure() {
    local bin=$1 sql=$2 expected=$3
    local rss_arr=() first_fail=""
    local rss verdict ignore line
    local r

    for (( r=1; r<=REPEATS; r++ )); do
        line=$(run_measure_once "$bin" "$sql" "$expected") || line=""
        if [[ -z "$line" ]]; then
            [[ -z "$first_fail" ]] && first_fail="SUBSHELL_FAIL"
            continue
        fi
        IFS=$'\t' read -r rss verdict ignore <<< "$line" || {
            [[ -z "$first_fail" ]] && first_fail="PARSE_FAIL"
            continue
        }
        if [[ "$verdict" == "PASS" ]]; then
            rss_arr+=("$rss")
        else
            [[ -z "$first_fail" ]] && first_fail="$verdict"
        fi
    done

    if (( ${#rss_arr[@]} == 0 )); then
        printf "0\t%s\n" "${first_fail:-UNRELIABLE}"
        return
    fi

    local med
    med=$(printf '%s\n' "${rss_arr[@]}" | sort -n \
        | awk '{a[NR]=$1} END{ if(NR==0) print 0; else print a[int((NR+1)/2)] }')

    local final_verdict="PASS"
    if (( ${#rss_arr[@]} < REPEATS )); then
        final_verdict="PASS_WITH_SKIPS"
    fi

    printf "%s\t%s\n" "$med" "$final_verdict"
}

# ===========================================================================
# Primary + derived output.
#
# Primary schema matches run_all.sh §5 exactly:
#     engine, n, rss_kb, verdict
#
# Derived sidecar adds human-facing fields without touching the primary
# contract:
#     engine, n, rss_kb, rss_mb, bytes_per_row, verdict
# ===========================================================================
echo -e "engine\tn\trss_kb\tverdict" > "$OUT"
echo -e "engine\tn\trss_kb\trss_mb\tbytes_per_row\tverdict" > "$DERIVED"

for e in lavina sqlite turso; do
    bin_var="${e^^}_BIN"
    bin="${!bin_var:-}"
    if ! command -v "$bin" >/dev/null 2>&1 && [[ ! -x "$bin" ]]; then
        echo "skip: $e not found ($bin)" >&2; continue
    fi
    for N in $N_LIST; do
        sql="$WORKLOAD_DIR/mem_${e}_${N}.sql"
        gen_insert "$N" > "$sql"

        echo "─── engine=$e n=$N insert-only (repeats=$REPEATS) ───"

        res=$(run_measure "$bin" "$sql" "$N") || res=""
        rss_kb=""
        verdict=""
        IFS=$'\t' read -r rss_kb verdict <<< "$res" || true
        rss_kb=${rss_kb:-0}
        verdict=${verdict:-UNRELIABLE}

        # Primary row — byte-for-byte compatible with run_all.sh §5.
        printf "%s\t%d\t%s\t%s\n" "$e" "$N" "$rss_kb" "$verdict" | tee -a "$OUT"

        # Derived sidecar — extra columns for human analysis.
        rss_mb="—"
        bpr="—"
        if [[ "$rss_kb" =~ ^[0-9]+$ ]] && (( rss_kb > 0 )) && [[ "$verdict" == "PASS" || "$verdict" == "PASS_WITH_SKIPS" ]]; then
            rss_mb=$(awk -v k="$rss_kb" 'BEGIN{ printf "%.2f", k/1024 }')
            if (( N > 0 )); then
                bpr=$(awk -v r="$rss_kb" -v n="$N" 'BEGIN{ printf "%.1f", r*1024/n }')
            fi
        fi
        printf "%s\t%d\t%s\t%s\t%s\t%s\n" \
            "$e" "$N" "$rss_kb" "$rss_mb" "$bpr" "$verdict" >> "$DERIVED"

        rm -f "$sql"
    done
done

echo ""
echo "→ $OUT"
echo "→ $DERIVED"
echo ""
echo "Notes:"
echo "  * Primary TSV schema (col 1..4): engine, n, rss_kb, verdict."
echo "    This matches run_all.sh §5 inline output, so the dynamic report"
echo "    (§14 compute_winners) can consume it unchanged."
echo "  * rss_kb = peak RSS while loading N rows, in KB."
echo "  * rss_kb is the median over REPEATS=${REPEATS} runs."
echo "    Set REPEATS=1 to exactly match §5's single-run behaviour."
echo "  * Derived sidecar (${DERIVED}):"
echo "      engine, n, rss_kb, rss_mb, bytes_per_row, verdict"
echo "    bytes_per_row = rss_kb*1024 / N — the amortized cost per row."
echo "    rss_mb = rss_kb / 1024 — the value v1 used to print directly."
echo "  * Growth from 10K → 100K should be roughly linear; superlinear"
echo "    growth indicates an allocation issue."
echo "  * Verdict values:"
echo "      PASS              — count verified, RSS measured, no errors."
echo "      PASS_WITH_SKIPS   — at least one repeat passed; some failed."
echo "      VERIFY_FAIL       — count mismatch, RSS is untrustworthy."
echo "      TIMEOUT / FAIL    — engine-level failure."
echo "      ERROR             — engine emitted an error string."
echo "      NO_TIME           — /usr/bin/time -v unavailable; RSS not"
echo "                          measurable on this host."
echo "      UNRELIABLE        — no valid repeats at all."
echo "  * Workload SQL files are removed on exit; KEEP_WORKLOADS=1 keeps"
echo "    them for inspection."