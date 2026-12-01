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
#  Индексы — эффективность
# ───────────────────────────────────────────────────────────────────────────
#  Проверяет: ускорение точечных запросов при наличии индекса.
#  Замеряет: us_per_query с индексом и без; speedup = разница.
#  Верификация: результат с индексом == результат без индекса.
#  Читать: speedup > 1 — индекс помогает; < 1 — накладные расходы.
#  Запуск:  LAVINA_BIN=... ./bench_index.sh
# ───────────────────────────────────────────────────────────────────────────


# bench_index.sh — index effectiveness with correctness verification.
#
# ============================================================================
# v4 — fix: subshell abort zeroed CPU measurement on every repeat
# ============================================================================
#
# Symptom in the last run:
#
#     ─── engine=lavina with_index=0 ───
#     lavina  0  1000  1040  0  —  0  0  0  0  —  UNRELIABLE
#     ─── engine=lavina with_index=1 ───
#     lavina  1  1000    58  0  —  0  0  0  0  —  UNRELIABLE
#     ─── engine=sqlite with_index=0 ───
#     sqlite  0  1000   270  0  —  0  0  0  0  —  UNRELIABLE
#     ─── engine=sqlite with_index=1 ───
#     sqlite  1  1000   114  0  —  0  0  0  0  —  UNRELIABLE
#
# Every row had wall_ms populated (1040, 58, 270, 114 — believable
# wall times for this workload) but cpu_ms=0, valid_runs=0. Not
# sub-resolution: 58 ms wall is well above the 10 ms resolution, and
# /usr/bin/time -v definitely produced a tfile.
#
# Root cause — the SAME class of bug that killed bench_crud.sh v4,
# bench_analytics.sh v4, and bench_scaling.sh v3:
#
#     IFS=' ' read -r EX_CPU EX_RSS < <(extract_cpu_rss "$tfile")   # ❌
#
# Under `set -Eeuo pipefail` with an ERR trap (errtrace + nounset),
# the process-substitution subshell races with set -e and can abort
# before extract_cpu_rss reaches printf — even when the function body
# itself is clean. The parent's `|| { EX_CPU=0; EX_RSS=0; }` guard
# then substitutes zeros, valid_runs stays 0, speedup is not reported
# because neither side PASSes, and every row is UNRELIABLE.
#
# bench_mixed.sh uses the SAME extract_cpu_rss but calls it via
#
#     cpu_rss=$(extract_cpu_rss "$tfile")
#
# and works. The difference is purely the caller pattern:
#
#   * $(...)    blocks the parent until the subshell exits cleanly,
#               so set -e cannot fire mid-function.
#   * < <(...)  races. Under set -e + errtrace, ANY internal non-zero
#               return kills the subshell before printf.
#
# v4 fix:
#
#   1. Replace BOTH `read < <(...)` calls in run_once (extract_cpu_rss
#      and verify_output) with `$(...)` + `read <<<`.
#
#   2. Keep `|| true` on `tee -a "$OUT"` so one engine failure cannot
#      abort the whole section.
#
#   3. Keep the diagnostic path — if any call truly returns empty, the
#      `|| { X=0; Y=0; }` guard turns that single repeat into a
#      measurement of zero, not a section abort.
#
# Everything else in v3 is preserved:
#
#   * Two-pass measurement per side (with_index=0, with_index=1):
#     seed + queries for pass A, seed + queries for pass B.
#   * Every workload is verified: all N_QUERIES expected values must
#     appear in the output. A missing value makes the repeat
#     VERIFY_FAIL and it does not count toward the median.
#   * Speedup is only reported when BOTH sides PASS verification.
#   * No wall-for-CPU substitution. If cpu_ms == 0, verdict is
#     UNRELIABLE and the repeat is excluded.
#   * 12-column TSV schema preserved; run_all.sh reads speedup from
#     column 11 verbatim.
#   * Cleanup removes ALL index_*.sql AND index_*.expected, regardless
#     of N.
# ============================================================================

set -Eeuo pipefail
trap 'echo "ERROR at line $LINENO: $BASH_COMMAND" >&2' ERR

if [[ -f "$HOME/.cargo/env" ]]; then source "$HOME/.cargo/env"; fi
export PATH="$HOME/.local/bin:$HOME/.turso:$PATH"

N="${N:-100000}"
N_QUERIES="${N_QUERIES:-1000}"
REPEATS="${REPEATS:-3}"
TIMEOUT_SECS="${TIMEOUT_SECS:-600}"
RSS_LIMIT_MB="${RSS_LIMIT_MB:-1000}"
OUT="${OUT:-./bench_index.tsv}"
WORKLOAD_DIR="${WORKLOAD_DIR:-./bench_workloads}"
KEEP_WORKLOADS="${KEEP_WORKLOADS:-0}"

mkdir -p "$WORKLOAD_DIR"
TURSO_BIN="${TURSO_BIN:-turso}"
LAVINA_BIN="${LAVINA_BIN:-./target/release/lavina}"
SQLITE_BIN="${SQLITE_BIN:-sqlite3}"

HAVE_TIME=0
if command -v /usr/bin/time >/dev/null 2>&1 && /usr/bin/time -v true >/dev/null 2>&1; then
    HAVE_TIME=1
fi

cleanup() {
    (( BASHPID == $$ )) || return 0
    if (( KEEP_WORKLOADS == 0 )); then
        rm -f "$WORKLOAD_DIR"/index_*.sql       2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/index_*.expected  2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# ===========================================================================
# Workload generators
# ===========================================================================
gen_setup() {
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
}

gen_point_queries() {
    local nq=$1 total=$2
    local i
    for (( i=1; i<=nq; i++ )); do
        local id=$(( (i * 997) % total + 1 ))
        echo "SELECT c FROM bench WHERE id = $id;"
    done
}

gen_expected_values() {
    local nq=$1 total=$2
    local i
    for (( i=1; i<=nq; i++ )); do
        local id=$(( (i * 997) % total + 1 ))
        echo "r$id"
    done
}

# ===========================================================================
# Helpers
# ===========================================================================
count_errors() {
    local out=$1 err=$2
    local n
    n=$( { grep -a -c -E "Execution error|Parse error|Error:" "$out" "$err" 2>/dev/null || true; } \
        | awk -F: '{s+=$NF} END {print s+0}' )
    echo "${n:-0}"
}

# Emits "cpu_ms rss_mb" as a single line. Uses ${var:-0} assignments
# inside the function so set -e cannot trigger on the "already
# non-empty" branch. IMPORTANT: callers MUST use $(...), NOT < <(...).
# The process-substitution form races with set -Eeuo pipefail and lets
# the subshell abort before printf — which is exactly how cpu_ms became
# zero on every row in the previous run.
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

# Emits "missing total" as a single line. Called via $() in run_once
# for the same reason extract_cpu_rss is: process-substitution races
# with set -Eeuo pipefail.
verify_output() {
    local out=$1 expected_file=$2
    local missing=0 total=0 val
    if [[ ! -f "$expected_file" ]]; then
        echo "0 0"
        return
    fi
    while IFS= read -r val; do
        total=$(( total + 1 ))
        if ! grep -aqE "(^|[^a-zA-Z0-9_])${val}([^a-zA-Z0-9_]|$)" "$out" 2>/dev/null; then
            missing=$(( missing + 1 ))
        fi
    done < "$expected_file"
    echo "${missing:-0} ${total:-0}"
}

# ===========================================================================
# One execution. Writes to globals EX_RC, EX_WALL, EX_CPU, EX_RSS,
# EX_ERRORS, EX_MISSING.
# ===========================================================================
EX_RC=0
EX_WALL=0
EX_CPU=0
EX_RSS=0
EX_ERRORS=0
EX_MISSING=0

run_once() {
    local bin=$1 sql=$2 expected_file=$3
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

    EX_WALL=$(( (t1 - t0) / 1000000 ))
    EX_RC=$rc

    # CRITICAL: $(...) not < <(...). The < <() form races with set -Eeuo
    # pipefail and lets the subshell abort before printf, which we saw as
    # EX_CPU=0 on every row in the previous run.
    local cpu_rss=""
    cpu_rss=$(extract_cpu_rss "$tfile") || cpu_rss=""
    EX_CPU=0
    EX_RSS=0
    if [[ -n "$cpu_rss" ]]; then
        IFS=' ' read -r EX_CPU EX_RSS <<<"$cpu_rss" || { EX_CPU=0; EX_RSS=0; }
    fi
    EX_CPU=${EX_CPU:-0}
    EX_RSS=${EX_RSS:-0}

    EX_ERRORS=$(count_errors "$out" "$err")
    EX_ERRORS=${EX_ERRORS:-0}

    # CRITICAL: $(...) not < <(...). Same reasoning as above.
    local missing total verify_str=""
    missing=0
    total=0
    verify_str=$(verify_output "$out" "$expected_file") || verify_str=""
    if [[ -n "$verify_str" ]]; then
        IFS=' ' read -r missing total <<<"$verify_str" || { missing=0; total=0; }
    fi
    EX_MISSING=${missing:-0}

    rm -f "$out" "$err" "$tfile"
}

# ===========================================================================
# Repeated run with verification.
#
# Emits 7 tab-separated fields (always):
#   wall_med cpu_med rss_med verify_fail_total errors_total valid_runs verdict
# ===========================================================================
run_med() {
    local bin=$1 sql=$2 expected_file=$3
    local walls=() cpus=() rsses=()
    local missing_total=0 errors_total=0 valid=0 timeout_hits=0
    local r

    for (( r=1; r<=REPEATS; r++ )); do
        run_once "$bin" "$sql" "$expected_file"

        walls+=("$EX_WALL")
        cpus+=("$EX_CPU")
        rsses+=("$EX_RSS")

        missing_total=$(( missing_total + EX_MISSING ))
        errors_total=$(( errors_total + EX_ERRORS ))
        (( EX_RC == 124 )) && timeout_hits=$(( timeout_hits + 1 ))

        if (( EX_CPU > 0 && EX_RC != 124 && EX_MISSING == 0 && EX_ERRORS == 0 )); then
            valid=$(( valid + 1 ))
        fi
    done

    local mw mc mrss
    mw=$(median_of "${walls[@]}")
    mc=$(median_of "${cpus[@]}")
    mrss=$(median_of "${rsses[@]}")

    local v="PASS"
    (( timeout_hits  > 0 )) && v="TIMEOUT"
    (( missing_total > 0 )) && v="VERIFY_FAIL"
    (( errors_total  > 0 )) && v="ERROR"
    if (( valid == 0 && timeout_hits == 0 && missing_total == 0 && errors_total == 0 )); then
        v="UNRELIABLE"
    fi
    (( mrss >= RSS_LIMIT_MB )) && v="RSS_LIMIT"

    printf "%d\t%d\t%d\t%d\t%d\t%d\t%s\n" \
        "$mw" "$mc" "$mrss" "$missing_total" "$errors_total" "$valid" "$v"
}

emit_fallback_row() {
    local e=$1 with_idx=$2 reason=$3
    printf "%s\t%d\t%d\t0\t0\t%s\t0\t1\t1\t0\t%s\t%s\n" \
        "$e" "$with_idx" "$N_QUERIES" "—" "$reason" "—"
}

# ===========================================================================
# Main
# ===========================================================================
echo -e "engine\twith_index\tqueries\twall_ms\tcpu_ms\tus_per_query\tverify_fail\terrors\tvalid_runs\trss_mb\tspeedup\tverdict" > "$OUT"

for e in lavina sqlite turso; do
    bin_var="${e^^}_BIN"
    bin="${!bin_var:-}"
    if ! command -v "$bin" >/dev/null 2>&1 && [[ ! -x "$bin" ]]; then
        echo "skip: $e not found ($bin)" >&2
        continue
    fi

    setup="$WORKLOAD_DIR/index_setup_${e}_${N}.sql"
    qs="$WORKLOAD_DIR/index_queries_${e}_${N}.sql"
    expected="$WORKLOAD_DIR/index_expected_${e}_${N}.expected"
    gen_setup "$N" > "$setup"
    gen_point_queries "$N_QUERIES" "$N" > "$qs"
    gen_expected_values "$N_QUERIES" "$N" > "$expected"

    # --- without index -----------------------------------------------------
    comb0="$WORKLOAD_DIR/index_comb_${e}_0.sql"
    { cat "$setup"; cat "$qs"; } > "$comb0"

    echo "─── engine=$e with_index=0 ───"
    line0=""
    line0=$(run_med "$bin" "$comb0" "$expected") || line0=""
    if [[ -z "$line0" ]]; then
        echo "WARN: engine=$e with_index=0 — run_med produced no output" >&2
        emit_fallback_row "$e" 0 "SUBSHELL_FAIL" | tee -a "$OUT" || true
        rm -f "$comb0"
        continue
    fi

    w0=""; c0=""; rss0=""; vfail0=""; errs0=""; valid0=""; v0=""
    IFS=$'\t' read -r w0 c0 rss0 vfail0 errs0 valid0 v0 <<<"$line0" || true
    if [[ -z "${w0:-}" ]]; then
        echo "WARN: engine=$e with_index=0 — could not parse run_med output" >&2
        emit_fallback_row "$e" 0 "PARSE_FAIL" | tee -a "$OUT" || true
        rm -f "$comb0"
        continue
    fi

    usq0="—"
    if (( c0 > 0 )); then
        usq0=$(awk -v c="$c0" -v nq="$N_QUERIES" 'BEGIN{ if(nq>0) printf "%.1f", c*1000/nq; else print "—" }')
    fi

    printf "%s\t%d\t%d\t%d\t%d\t%s\t%d\t%d\t%d\t%d\t%s\t%s\n" \
        "$e" 0 "$N_QUERIES" "$w0" "$c0" "$usq0" \
        "$vfail0" "$errs0" "$valid0" "$rss0" "—" "$v0" | tee -a "$OUT" || true

    rm -f "$comb0"

    # --- with index --------------------------------------------------------
    comb1="$WORKLOAD_DIR/index_comb_${e}_1.sql"
    { cat "$setup"; echo "CREATE INDEX idx_id ON bench (id);"; cat "$qs"; } > "$comb1"

    echo "─── engine=$e with_index=1 ───"
    line1=""
    line1=$(run_med "$bin" "$comb1" "$expected") || line1=""
    if [[ -z "$line1" ]]; then
        echo "WARN: engine=$e with_index=1 — run_med produced no output" >&2
        emit_fallback_row "$e" 1 "SUBSHELL_FAIL" | tee -a "$OUT" || true
        rm -f "$comb1"
        continue
    fi

    w1=""; c1=""; rss1=""; vfail1=""; errs1=""; valid1=""; v1=""
    IFS=$'\t' read -r w1 c1 rss1 vfail1 errs1 valid1 v1 <<<"$line1" || true
    if [[ -z "${w1:-}" ]]; then
        echo "WARN: engine=$e with_index=1 — could not parse run_med output" >&2
        emit_fallback_row "$e" 1 "PARSE_FAIL" | tee -a "$OUT" || true
        rm -f "$comb1"
        continue
    fi

    usq1="—"
    if (( c1 > 0 )); then
        usq1=$(awk -v c="$c1" -v nq="$N_QUERIES" 'BEGIN{ if(nq>0) printf "%.1f", c*1000/nq; else print "—" }')
    fi

    speedup="—"
    if [[ "$v0" == "PASS" && "$v1" == "PASS" ]] && (( c0 > 0 && c1 > 0 )); then
        speedup=$(awk -v a="$c0" -v b="$c1" 'BEGIN{ if(b>0) printf "%.2fx", a/b; else print "—" }')
    fi

    printf "%s\t%d\t%d\t%d\t%d\t%s\t%d\t%d\t%d\t%d\t%s\t%s\n" \
        "$e" 1 "$N_QUERIES" "$w1" "$c1" "$usq1" \
        "$vfail1" "$errs1" "$valid1" "$rss1" "$speedup" "$v1" | tee -a "$OUT" || true

    rm -f "$comb1"
done

echo ""
echo "→ $OUT"
echo ""
echo "Notes:"
echo "  * with_index=0: seed N rows, then N_QUERIES point SELECTs by id."
echo "  * with_index=1: same, plus CREATE INDEX idx_id before the SELECTs."
echo "  * verify_fail > 0 means the workload did NOT execute correctly —"
echo "    the timing is invalid."
echo "  * valid_runs = repeats with measurable CPU and no verify/error/"
echo "    timeout. A row is trustworthy only when valid_runs == REPEATS"
echo "    and verdict == PASS."
echo "  * cpu_ms == 0 → UNRELIABLE; no wall-for-CPU substitution."
echo "  * speedup is reported only when BOTH sides PASS."
echo "  * If a subshell dies before producing output, the outer loop"
echo "    emits a fallback row with verdict=SUBSHELL_FAIL and continues."
echo "  * Run with KEEP_WORKLOADS=1 to preserve generated SQL and"
echo "    expected values for manual inspection."
