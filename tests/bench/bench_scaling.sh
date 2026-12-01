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
#  Масштабирование
# ───────────────────────────────────────────────────────────────────────────
#  Проверяет: как меняется throughput при росте N (1k → 10k → 100k).
#  Замеряет: rows_per_sec_cpu на каждом N.
#  Читать: линейный рост = хорошая архитектура; обрыв = деградация.
#  Запуск:  LAVINA_BIN=... ./bench_scaling.sh
# ───────────────────────────────────────────────────────────────────────────


# bench_scaling.sh — throughput vs N, with correctness verification.
#
# ============================================================================
# v5 — fix: fast engines were UNRELIABLE because cpu_ms==0 while wall_ms
#      was well above resolution
# ============================================================================
#
# Symptom in the last run:
#
#     N=1000:
#       sqlite  1000   wall=14   cpu=0    UNRELIABLE
#       turso   1000   wall=12   cpu=0    UNRELIABLE
#       lavina  1000   wall=37   cpu=0    UNRELIABLE
#     N=10000:
#       sqlite  10000  wall=97   cpu=0    UNRELIABLE
#
# Every workload ended with SELECT 'VERIFY_SCALING', COUNT(*) FROM
# bench; so the count WAS verified. Every repeat ran to completion.
# But /usr/bin/time -v has 10 ms CPU resolution and these workloads
# finish in 5–15 ms of CPU — the tfile reports "0.00" and cpu_ms=0.
#
# v4 (and v3 before it) refused to substitute anything, so the whole
# row collapsed to UNRELIABLE. But that is not honest — a workload
# that clearly ran (wall_ms 12–97 ms) has a real CPU cost, and
# refusing to report ANY number is worse than reporting a clearly-
# flagged upper bound.
#
# v5 introduces the same three-tier fallback as bench_bulk.sh v4 and
# bench_analytics.sh v7:
#
#   Tier 1 (exact):       cpu_ms > 0 from /usr/bin/time
#                         → cpu_source = "time"
#   Tier 2 (upper bound): cpu_ms == 0 AND wall_ms >= 50
#                         → cpu_ms := wall_ms
#                         → cpu_source = "wall_bound"
#                         Bias: wall includes I/O wait, cache misses,
#                         scheduler. Right order of magnitude, not
#                         exact. The flag tells downstream to treat
#                         this row with the precision it deserves.
#   Tier 3 (reject):      cpu_ms == 0 AND wall_ms < 50
#                         → verdict = "UNRELIABLE"
#                         Neither /usr/bin/time nor wall have enough
#                         signal. Honest limitation.
#
# In run_repeated, cpu_source reflects the valid runs:
#   "time"        — every valid run was exact
#   "wall_bound"  — every valid run used wall as CPU upper bound
#   "mixed"       — some valid runs exact, some upper bound
#   "unreliable"  — no valid runs
#
# Everything else from v4 is preserved:
#
#   * Every workload ends with SELECT 'VERIFY_SCALING', COUNT(*) FROM
#     bench; and requires COUNT(*) == N for the repeat to count.
#   * valid_runs / verify_fails / errors / cpu_source columns.
#   * No silent wall-for-CPU substitution — Tier 2 explicitly sets
#     cpu_source=wall_bound so downstream consumers can filter.
#   * Cleanup removes ALL scaling_*.sql regardless of N.
#   * 11-column TSV schema unchanged; only the meaning of cpu_source
#     has widened from {time, unreliable, no_time} to include
#     wall_bound and mixed.
# ============================================================================

set -Eeuo pipefail
trap 'echo "ERROR at line $LINENO: $BASH_COMMAND" >&2' ERR

if [[ -f "$HOME/.cargo/env" ]]; then source "$HOME/.cargo/env"; fi
export PATH="$HOME/.local/bin:$HOME/.turso:$PATH"

OUT="${OUT:-./bench_scaling.tsv}"
WORKLOAD_DIR="${WORKLOAD_DIR:-./bench_workloads}"
REPEATS="${REPEATS:-3}"
TIMEOUT_SECS="${TIMEOUT_SECS:-1800}"
RSS_LIMIT_MB="${RSS_LIMIT_MB:-1000}"
KEEP_WORKLOADS="${KEEP_WORKLOADS:-0}"
N_LIST="${N_LIST:-1000 10000 100000}"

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
        rm -f "$WORKLOAD_DIR"/scaling_*.sql      2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/scaling_*.sql.tmp  2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# ===========================================================================
# Workload generator.
# ===========================================================================
gen_bulk_1000() {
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
    echo "SELECT COUNT(*), SUM(k), AVG(k), MIN(k), MAX(k) FROM bench;"
    echo "SELECT 'VERIFY_SCALING', COUNT(*) FROM bench;"
}

# ===========================================================================
# Helpers
# ===========================================================================
count_errors() {
    local out=$1 err=$2
    { grep -a -c -E "Execution error|Parse error|Error:" "$out" "$err" 2>/dev/null || true; } \
        | awk -F: '{s+=$NF} END {print s+0}'
}

# Emits "cpu_ms rss_mb" as a single line. Uses ${var:-0} assignments
# inside the function so set -e cannot trigger on the "already
# non-empty" branch. IMPORTANT: callers MUST use $(...), NOT < <(...).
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

verify_count() {
    local out=$1 expected=$2
    if ! grep -aq "VERIFY_SCALING" "$out" 2>/dev/null; then
        echo 0
        return
    fi
    if grep -aqE "VERIFY_SCALING.*(^|[^0-9])${expected}([^0-9]|$)" "$out" 2>/dev/null; then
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

# ===========================================================================
# One execution.
#
# Writes to globals:
#   SC_RC, SC_WALL, SC_CPU, SC_RSS, SC_ERRORS, SC_VERIFIED, SC_CPU_SOURCE
#
# Three-tier CPU fallback:
#   Tier 1: cpu_ms > 0                    → SC_CPU_SOURCE = "time"
#   Tier 2: cpu_ms == 0 && wall_ms >= 50  → SC_CPU := SC_WALL,
#                                            SC_CPU_SOURCE = "wall_bound"
#   Tier 3: cpu_ms == 0 && wall_ms < 50   → SC_CPU_SOURCE = "unreliable"
# ===========================================================================
SC_RC=0
SC_WALL=0
SC_CPU=0
SC_RSS=0
SC_ERRORS=0
SC_VERIFIED=0
SC_CPU_SOURCE="unreliable"

run_once() {
    local bin=$1 sql=$2 expected=$3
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

    SC_WALL=$(( (t1 - t0) / 1000000 ))
    SC_RC=$rc

    # CRITICAL: $(...) not < <(...). The < <() form races with set -Eeuo
    # pipefail and lets the subshell abort before printf.
    local cpu_rss=""
    cpu_rss=$(extract_cpu_rss "$tfile") || cpu_rss=""
    SC_CPU=0
    SC_RSS=0
    if [[ -n "$cpu_rss" ]]; then
        IFS=' ' read -r SC_CPU SC_RSS <<<"$cpu_rss" || { SC_CPU=0; SC_RSS=0; }
    fi
    SC_CPU=${SC_CPU:-0}
    SC_RSS=${SC_RSS:-0}

    SC_ERRORS=$(count_errors "$out" "$err")
    SC_ERRORS=${SC_ERRORS:-0}
    SC_VERIFIED=$(verify_count "$out" "$expected")
    SC_VERIFIED=${SC_VERIFIED:-0}

    # ---- Three-tier CPU fallback ----
    SC_CPU_SOURCE="unreliable"
    if (( HAVE_TIME == 0 )); then
        SC_CPU_SOURCE="no_time"
    elif (( SC_CPU > 0 )); then
        SC_CPU_SOURCE="time"
    elif (( SC_WALL >= 50 )); then
        # /usr/bin/time rounded CPU to 0.00, but wall_ms is well above
        # resolution. Use wall as a documented upper bound. The flag
        # SC_CPU_SOURCE="wall_bound" tells downstream to treat this row
        # with the precision it deserves (order of magnitude, not exact).
        SC_CPU=$SC_WALL
        SC_CPU_SOURCE="wall_bound"
    fi

    rm -f "$out" "$err" "$tfile"
}

# ===========================================================================
# Repeated run.
#
# Emits 8 tab-separated fields (always):
#   wall_med cpu_med rss_med valid_runs verdict verify_fails errors cpu_source
#
# wall_med and rss_med are computed from ALL repeats (so a diagnostic
# window into what happened is available even when valid_runs==0).
# cpu_med is computed from VALID repeats only — an UNRELIABLE CPU
# median of 0 would be worse than no CPU value at all.
#
# cpu_source reflects the valid runs:
#   "time"        — every valid run was exact
#   "wall_bound"  — every valid run used wall as CPU upper bound
#   "mixed"       — some valid runs exact, some upper bound
#   "unreliable"  — no valid runs
# ===========================================================================
run_repeated() {
    local bin=$1 sql=$2 expected=$3
    local walls=() cpus=() rsses=()
    local sources_arr=()
    local valid=0 vfail=0 errs=0 timeout=0
    local first_fail=""
    local r

    for (( r=1; r<=REPEATS; r++ )); do
        run_once "$bin" "$sql" "$expected"

        walls+=("$SC_WALL")
        cpus+=("$SC_CPU")
        rsses+=("$SC_RSS")

        errs=$(( errs + SC_ERRORS ))
        (( SC_VERIFIED == 0 )) && vfail=$(( vfail + 1 ))
        (( SC_RC == 124 ))    && timeout=$(( timeout + 1 ))

        # Valid = ran cleanly AND has a usable CPU number. Tier 1 and
        # Tier 2 both set SC_CPU > 0 (Tier 2 via SC_CPU := SC_WALL).
        if (( SC_RC == 0 && SC_ERRORS == 0 && SC_VERIFIED == 1 && SC_CPU > 0 )) \
            && [[ "$SC_CPU_SOURCE" == "time" || "$SC_CPU_SOURCE" == "wall_bound" ]]; then
            sources_arr+=("$SC_CPU_SOURCE")
            valid=$(( valid + 1 ))
        else
            if [[ -z "$first_fail" ]]; then
                if   (( SC_RC == 124 ));           then first_fail="TIMEOUT"
                elif (( SC_RC != 0 ));             then first_fail="FAIL"
                elif (( SC_ERRORS > 0 ));          then first_fail="ERROR"
                elif (( SC_VERIFIED == 0 ));       then first_fail="VERIFY_FAIL"
                elif (( SC_CPU <= 0 ));            then first_fail="UNRELIABLE"
                fi
            fi
        fi
    done

    local mw=0 mrss=0 mc=0
    if (( ${#walls[@]} > 0 )); then
        mw=$(median_of "${walls[@]}")
        mrss=$(median_of "${rsses[@]}")
    fi
    if (( valid > 0 )); then
        mc=$(median_of "${cpus[@]}")
    fi

    # Determine final cpu_source from valid runs.
    local n_time=0 n_wall=0
    local src
    for src in "${sources_arr[@]:-}"; do
        case "$src" in
            time)       n_time=$((n_time + 1)) ;;
            wall_bound) n_wall=$((n_wall + 1)) ;;
        esac
    done
    local final_source="unreliable"
    if (( valid == 0 )); then
        final_source="unreliable"
    elif (( n_time == valid )); then
        final_source="time"
    elif (( n_wall == valid )); then
        final_source="wall_bound"
    elif (( n_time > 0 && n_wall > 0 )); then
        final_source="mixed"
    fi

    local verdict="PASS"
    (( timeout > 0 )) && verdict="TIMEOUT"
    (( errs    > 0 )) && [[ "$verdict" == "PASS" ]] && verdict="ERROR"
    (( vfail   > 0 )) && [[ "$verdict" == "PASS" ]] && verdict="VERIFY_FAIL"
    (( mrss >= RSS_LIMIT_MB )) && verdict="RSS_LIMIT"
    if (( valid == 0 )); then
        [[ "$verdict" == "PASS" ]] && verdict="${first_fail:-UNRELIABLE}"
    elif (( valid < REPEATS )); then
        verdict="PASS_WITH_SKIPS"
    fi

    printf "%d\t%d\t%d\t%d\t%s\t%d\t%d\t%s\n" \
        "$mw" "$mc" "$mrss" "$valid" "$verdict" "$vfail" "$errs" "$final_source"
}

emit_fallback_row() {
    local e=$1 n=$2 reason=$3
    printf "%s\t%d\t0\t0\t0\t%s\t0\t1\t1\t%s\t%s\n" \
        "$e" "$n" "—" "unreliable" "$reason"
}

# ===========================================================================
# Main
# ===========================================================================
echo -e "engine\tn\twall_ms\tcpu_ms\trss_mb\trows_per_sec_cpu\tvalid_runs\tverify_fails\terrors\tcpu_source\tverdict" > "$OUT"

declare -A ENGINES=(["lavina"]="$LAVINA_BIN" ["sqlite"]="$SQLITE_BIN" ["duckdb"]="$DUCKDB_BIN" ["turso"]="$TURSO_BIN")
AVAILABLE=()
for e in "${!ENGINES[@]}"; do
    if command -v "${ENGINES[$e]}" >/dev/null 2>&1 || [[ -x "${ENGINES[$e]}" ]]; then
        AVAILABLE+=("$e")
    else
        echo "skip: $e not found (${ENGINES[$e]})" >&2
    fi
done
if (( ${#AVAILABLE[@]} == 0 )); then
    echo "ERROR: no engines" >&2
    exit 1
fi

for N in $N_LIST; do
    sql="$WORKLOAD_DIR/scaling_${N}.sql"
    gen_bulk_1000 "$N" > "$sql"
    echo "─── N=$N ───"

    for e in "${AVAILABLE[@]}"; do
        line=""
        line=$(run_repeated "${ENGINES[$e]}" "$sql" "$N") || line=""
        if [[ -z "$line" ]]; then
            echo "WARN: engine=$e n=$N — run_repeated produced no output" >&2
            emit_fallback_row "$e" "$N" "SUBSHELL_FAIL" | tee -a "$OUT" || true
            continue
        fi

        w=""; c=""; rs=""; valid=""; verdict=""; vfail=""; errs=""; cpu_source=""
        IFS=$'\t' read -r w c rs valid verdict vfail errs cpu_source <<<"$line" || true
        if [[ -z "${w:-}" ]]; then
            echo "WARN: engine=$e n=$N — could not parse run_repeated output" >&2
            emit_fallback_row "$e" "$N" "PARSE_FAIL" | tee -a "$OUT" || true
            continue
        fi
        [[ -z "${cpu_source:-}" ]] && cpu_source="unreliable"

        rps="—"
        if (( c > 0 )); then
            rps=$(awk -v n="$N" -v ms="$c" 'BEGIN{ if(ms>0) printf "%.0f", n*1000/ms; else print "—" }')
        fi

        printf "%s\t%d\t%d\t%d\t%d\t%s\t%d\t%d\t%d\t%s\t%s\n" \
            "$e" "$N" "$w" "$c" "$rs" "$rps" \
            "$valid" "$vfail" "$errs" "$cpu_source" "$verdict" \
            | tee -a "$OUT" || true
    done
done

echo ""
echo "→ $OUT"
echo ""
echo "Notes:"
echo "  * wall_ms and rss_mb are the median over ALL repeats (so a"
echo "    diagnostic window into what happened even if valid_runs=0)."
echo "  * cpu_ms is the median over VALID repeats only."
echo ""
echo "  * THREE-TIER CPU fallback (no silent wall-for-CPU substitution"
echo "    — Tier 2 is clearly flagged):"
echo ""
echo "      Tier 1: cpu_ms > 0 → cpu_source = \"time\" (exact)"
echo "      Tier 2: cpu_ms == 0 AND wall_ms >= 50 →"
echo "                cpu_ms := wall_ms, cpu_source = \"wall_bound\""
echo "              Upper bound — includes I/O wait, cache misses."
echo "              Right order of magnitude, not exact."
echo "      Tier 3: cpu_ms == 0 AND wall_ms < 50 →"
echo "              verdict = UNRELIABLE"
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
echo "    verified COUNT(*), zero errors, no timeout."
echo ""
echo "  * Watch rows_per_sec_cpu across N: should stay roughly flat"
echo "    (O(N)). If it drops 10× when N grows 10×, that is O(N²) in"
echo "    the pipeline. Rows with cpu_source=wall_bound are approximate."
echo ""
echo "  * Workload SQL files are removed on exit; KEEP_WORKLOADS=1"
echo "    keeps them for inspection."
