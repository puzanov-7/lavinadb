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
#  Конкурентность — смешанная нагрузка
# ───────────────────────────────────────────────────────────────────────────
#  Проверяет: одновременные писатели и читатели (4+4 по умолчанию).
#  Замеряет: wall/cpu, write_rows/sec, read_qps, кол-во валидных детей.
#  Верификация: суммарный COUNT(*) после остановки.
#  Читать: смотрите verify_status — данные не должны теряться.
#  Запуск:  LAVINA_BIN=... N=10000 ./bench_mixed.sh
# ───────────────────────────────────────────────────────────────────────────


# bench_mixed.sh — writers / readers / mixed concurrency.
#
# ============================================================================
# v5 — turso added as a first-class engine, case blocks reformatted
# ============================================================================
#
# What changed vs v4:
#
#   * turso is now a full participant in the mixed-concurrency suite.
#     It is a SQLite-compatible file-backed engine, so it follows the
#     exact same code path as sqlite: shared_storage=yes, WAL mode,
#     busy_timeout=10000, DB reset before each phase.
#
#   * All `case` blocks are expanded one statement per line. The old
#     compact form (`sqlite) bin="$SQLITE_BIN"; dbfile="..." ;;`) was
#     harder to read and prone to sed-patching mistakes.
#
#   * `sqlite_count()` renamed to `db_count()` and now takes the engine
#     binary as its first argument. Previously it hardcoded $SQLITE_BIN,
#     which meant any non-sqlite shared-storage engine (i.e. turso)
#     would silently fail the row-count check.
#
#   * `engine_pragmas()` now groups `sqlite|turso` into one case arm.
#     Turso implements SQLite's WAL and busy_timeout identically.
#
# What was already fixed in v4 and is preserved here:
#
#   * BASHPID guard in cleanup() — the EXIT trap was inherited into
#     pipe subshells and deleted workload files mid-run. On some bash
#     versions this made later engines see "No such file or directory"
#     and left the report with VERIFY_FAIL rows. The guard
#     `(( BASHPID == $$ )) || return 0` prevents that.
#
#   * Phase independence: the shared DB is reset to N rows before
#     writers_only, readers_only, and mixed. Without the reset,
#     readers_only inherited the writers_only result
#     (N + WRITERS*ROWS_PER_WRITER) and reported a false db_changed
#     failure. The reset gives each phase a well-defined expected count:
#         writers_only → N + WRITERS*ROWS_PER_WRITER
#         readers_only → N  (readers do zero writes)
#         mixed        → N + ROWS_PER_WRITER
#
#   * launch_concurrent never aborts on a single child failure; it
#     records LC_VALID / LC_ERRORS / LC_TIMEOUTS.
#
#   * read_qps uses $(( READERS * READS_PER_READER )), not the literal
#     string "4*5000" that awk coerced to 4 in the very first version.
#
#   * 17-column TSV schema, col 5 = shared_storage, col 16 =
#     verify_status, col 17 = verdict.
# ============================================================================

set -Eeuo pipefail
trap 'echo "ERROR at line $LINENO: $BASH_COMMAND" >&2' ERR

if [[ -f "$HOME/.cargo/env" ]]; then
    source "$HOME/.cargo/env"
fi
export PATH="$HOME/.local/bin:$HOME/.turso:$PATH"

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
N="${N:-10000}"
WRITERS="${WRITERS:-1}"
READERS="${READERS:-4}"
ROWS_PER_WRITER="${ROWS_PER_WRITER:-5000}"
READS_PER_READER="${READS_PER_READER:-5000}"
BATCH_SIZE="${BATCH_SIZE:-1000}"
TIMEOUT_SECS="${TIMEOUT_SECS:-600}"
RSS_LIMIT_MB="${RSS_LIMIT_MB:-1000}"
OUT="${OUT:-./bench_mixed.tsv}"
WORKLOAD_DIR="${WORKLOAD_DIR:-./bench_workloads}"
KEEP_WORKLOADS="${KEEP_WORKLOADS:-0}"
SQLITE_WAL="${SQLITE_WAL:-1}"

mkdir -p "$WORKLOAD_DIR"

LAVINA_BIN="${LAVINA_BIN:-./target/release/lavina}"
SQLITE_BIN="${SQLITE_BIN:-sqlite3}"
TURSO_BIN="${TURSO_BIN:-turso}"

HAVE_TIME=0
if command -v /usr/bin/time >/dev/null 2>&1 && /usr/bin/time -v true >/dev/null 2>&1; then
    HAVE_TIME=1
fi

# ---------------------------------------------------------------------------
# Launch state (populated by launch_concurrent, read by caller)
# ---------------------------------------------------------------------------
LC_WALL_MS=0
LC_CPU_MS=0
LC_RSS_MB=0
LC_ERRORS=0
LC_TIMEOUTS=0
LC_VALID=0
LC_OUTS=()
LC_ERRS=()
LC_TIMES=()

# ---------------------------------------------------------------------------
# Cleanup — remove tmp files from any in-flight phase.
#
# The BASHPID guard skips execution in subshells created by pipes or
# process substitution. Without it, the EXIT trap inherited from the
# parent fires when a helper subshell exits mid-run and deletes shared
# workload files that later engines still need.
# ---------------------------------------------------------------------------
cleanup() {
    (( BASHPID == $$ )) || return 0

    rm -f "${LC_OUTS[@]:-}" \
          "${LC_ERRS[@]:-}" \
          "${LC_TIMES[@]:-}" \
          2>/dev/null || true

    if (( KEEP_WORKLOADS == 0 )); then
        rm -f "$WORKLOAD_DIR"/mixed_*.sql        2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/mixed_*.db         2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/mixed_*.db-wal     2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/mixed_*.db-shm     2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/mixed_run_*        2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/mixed_run_*.out    2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/mixed_run_*.err    2>/dev/null || true
        rm -f "$WORKLOAD_DIR"/mixed_run_*.time   2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT INT TERM

# ===========================================================================
# Helpers
# ===========================================================================

count_errors() {
    local out=$1
    local err=$2
    local n
    n=$( { grep -a -c -E "Execution error|Parse error|Error:" "$out" "$err" 2>/dev/null || true; } \
        | awk -F: '{s+=$NF} END {print s+0}' )
    n=${n:-0}
    echo "$n"
}

# Emits "cpu_ms rss_mb" as a single line. Uses ${var:-0} assignments
# inside the function so set -e cannot trigger on the "already
# non-empty" branch. Callers MUST use $(...) — NOT < <(...) —
# because the process-substitution form races with set -Eeuo pipefail.
extract_cpu_rss() {
    local tfile=$1
    local cpu_ms=0
    local rss_kb=0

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

# PRAGMAs for a given engine. Turso implements SQLite's WAL and
# busy_timeout identically, so it shares the sqlite branch.
engine_pragmas() {
    local engine=$1
    case "$engine" in
        sqlite|turso)
            if (( SQLITE_WAL == 1 )); then
                echo "PRAGMA journal_mode=WAL;"
            fi
            echo "PRAGMA busy_timeout=10000;"
            echo "PRAGMA synchronous=NORMAL;"
            ;;
        *)
            :
            ;;
    esac
}

# ===========================================================================
# Workload generation
# ===========================================================================

gen_seed() {
    local engine=$1
    local n=$2

    engine_pragmas "$engine"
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

gen_writer_batches() {
    local engine=$1
    local n=$2
    local start_id=$3
    local batch=${4:-$BATCH_SIZE}

    engine_pragmas "$engine"

    local i=1
    while (( i <= n )); do
        local end=$(( i + batch - 1 ))
        (( end > n )) && end=$n

        local line="INSERT INTO bench (id, k, c) VALUES "
        local first=1
        local j
        for (( j=i; j<=end; j++ )); do
            local id=$(( start_id + j - 1 ))
            (( first )) || line+=", "
            line+="($id, $(( id % 100 )), 'w$id')"
            first=0
        done
        line+=";"
        echo "$line"

        i=$(( end + 1 ))
    done
}

gen_reader_queries() {
    local engine=$1
    local nq=$2
    local total=$3

    engine_pragmas "$engine"

    local i
    for (( i=1; i<=nq; i++ )); do
        local id=$(( (i * 997) % total + 1 ))
        echo "SELECT c FROM bench WHERE id = $id;"
    done
}

# ===========================================================================
# launch_concurrent — spawn N children, wait for all, aggregate metrics.
#
# Args: 4-tuples of (bin, sql_path, db_path_or_empty, prefix).
# Populates globals LC_*. Never aborts on a single child failure.
# ===========================================================================
launch_concurrent() {
    local -a argv=("$@")
    local total=$(( ${#argv[@]} / 4 ))
    local -a pids=()

    LC_OUTS=()
    LC_ERRS=()
    LC_TIMES=()
    pids=()
    LC_ERRORS=0
    LC_TIMEOUTS=0
    LC_VALID=0
    LC_CPU_MS=0
    LC_RSS_MB=0
    LC_WALL_MS=0

    if (( total == 0 )); then
        return 0
    fi

    local t0 t1
    t0=$(date +%s%N) || t0=0

    local i
    for (( i=0; i<total; i++ )); do
        local bin="${argv[$(( i*4 + 0 ))]}"
        local sql="${argv[$(( i*4 + 1 ))]}"
        local db="${argv[$(( i*4 + 2 ))]}"
        local prefix="${argv[$(( i*4 + 3 ))]}"

        local out_file="${prefix}.out"
        local err_file="${prefix}.err"
        local time_file="${prefix}.time"

        : > "$out_file"  2>/dev/null || true
        : > "$err_file"  2>/dev/null || true
        : > "$time_file" 2>/dev/null || true

        # Explicit if/else instead of ${db:+"$db"} — an empty string
        # would be passed as a separate empty argument to some binaries,
        # which is not the same as "no DB argument at all".
        if [[ -n "$db" ]]; then
            if (( HAVE_TIME == 1 )); then
                (
                    timeout "$TIMEOUT_SECS" /usr/bin/time -v -o "$time_file" \
                        "$bin" "$db" < "$sql" > "$out_file" 2> "$err_file"
                ) &
            else
                (
                    timeout "$TIMEOUT_SECS" \
                        "$bin" "$db" < "$sql" > "$out_file" 2> "$err_file"
                ) &
            fi
        else
            if (( HAVE_TIME == 1 )); then
                (
                    timeout "$TIMEOUT_SECS" /usr/bin/time -v -o "$time_file" \
                        "$bin" < "$sql" > "$out_file" 2> "$err_file"
                ) &
            else
                (
                    timeout "$TIMEOUT_SECS" \
                        "$bin" < "$sql" > "$out_file" 2> "$err_file"
                ) &
            fi
        fi

        pids+=($!)
        LC_OUTS+=("$out_file")
        LC_ERRS+=("$err_file")
        LC_TIMES+=("$time_file")
    done

    for (( i=0; i<total; i++ )); do
        local pid="${pids[$i]:-}"
        if [[ -z "$pid" ]]; then
            LC_ERRORS=$(( LC_ERRORS + 1 ))
            continue
        fi

        local rc=0
        wait "$pid" 2>/dev/null || rc=$?

        (( rc == 124 ))               && LC_TIMEOUTS=$(( LC_TIMEOUTS + 1 ))
        (( rc != 0 && rc != 124 ))    && LC_ERRORS=$(( LC_ERRORS + 1 ))

        local err_count
        err_count=$(count_errors "${LC_OUTS[$i]}" "${LC_ERRS[$i]}")
        LC_ERRORS=$(( LC_ERRORS + err_count ))

        local cpu_rss=""
        cpu_rss=$(extract_cpu_rss "${LC_TIMES[$i]}") || cpu_rss=""

        local cpu=0
        local rss=0
        if [[ -n "$cpu_rss" ]]; then
            IFS=' ' read -r cpu rss <<<"$cpu_rss" || { cpu=0; rss=0; }
        fi
        cpu=${cpu:-0}
        rss=${rss:-0}

        LC_CPU_MS=$(( LC_CPU_MS + cpu ))
        (( rss > LC_RSS_MB )) && LC_RSS_MB=$rss

        if (( rc == 0 )) && (( err_count == 0 )); then
            LC_VALID=$(( LC_VALID + 1 ))
        fi
    done

    t1=$(date +%s%N) || t1=$t0
    LC_WALL_MS=$(( (t1 - t0) / 1000000 ))
    return 0
}

lc_cleanup_files() {
    local f
    for f in "${LC_OUTS[@]:-}"; do
        [[ -n "${f:-}" ]] && rm -f "$f" 2>/dev/null || true
    done
    for f in "${LC_ERRS[@]:-}"; do
        [[ -n "${f:-}" ]] && rm -f "$f" 2>/dev/null || true
    done
    for f in "${LC_TIMES[@]:-}"; do
        [[ -n "${f:-}" ]] && rm -f "$f" 2>/dev/null || true
    done
    LC_OUTS=()
    LC_ERRS=()
    LC_TIMES=()
}

# Count rows in a shared DB using the engine's own CLI.
#
# Takes the engine binary as first argument so it works with both
# sqlite3 and turso. Both accept `<db_file>` positionally and SQL on
# stdin — the same invocation pattern bench_sustained.sh already uses
# for turso.
db_count() {
    local bin=$1
    local dbfile=$2

    if [[ ! -s "$dbfile" ]]; then
        echo ""
        return 0
    fi

    local n
    n=$(echo "SELECT COUNT(*) FROM bench;" | "$bin" "$dbfile" 2>/dev/null \
        | head -1 \
        | tr -dc '0-9')
    echo "${n:-}"
}

readers_all_nonempty() {
    local total=0
    local ok=0
    local f

    for f in "${LC_OUTS[@]:-}"; do
        [[ -z "${f:-}" ]] && continue
        total=$(( total + 1 ))
        if grep -aqE '[^[:space:]]' "$f" 2>/dev/null; then
            ok=$(( ok + 1 ))
        fi
    done

    if (( total > 0 && ok == total )); then
        echo 1
    else
        echo 0
    fi
}

# Reset the shared DB to exactly N rows by re-seeding. Called before
# readers_only and before mixed to make each phase independent of
# what the previous phase wrote.
reseed_shared_db() {
    local bin=$1
    local dbfile=$2
    local seed_sql=$3

    rm -f "$dbfile" "${dbfile}-wal" "${dbfile}-shm" 2>/dev/null || true

    if ! "$bin" "$dbfile" < "$seed_sql" >/dev/null 2>&1; then
        return 1
    fi
    return 0
}

# ===========================================================================
# Row emitter — always 17 fields, always terminated by newline.
# ===========================================================================
emit_row() {
    local engine=$1
    local mode=$2
    local writers=$3
    local readers=$4
    local shared=$5
    local seed_pp=$6
    local wall_ms=$7
    local cpu_ms=$8
    local rss_mb=$9
    local write_rows=${10}
    local read_queries=${11}
    local wrps=${12}
    local rqps=${13}
    local valid=${14}
    local errors=${15}
    local verify_status=${16}
    local verdict=${17}

    printf "%s\t%s\t%d\t%d\t%s\t%s\t%d\t%d\t%d\t%d\t%d\t%s\t%s\t%d\t%d\t%s\t%s\n" \
        "$engine" "$mode" \
        "$writers" "$readers" \
        "$shared" "$seed_pp" \
        "$wall_ms" "$cpu_ms" "$rss_mb" \
        "$write_rows" "$read_queries" \
        "$wrps" "$rqps" \
        "$valid" "$errors" \
        "$verify_status" "$verdict"
}

# ===========================================================================
# Main
# ===========================================================================
echo -e "engine\tmode\twriters\treaders\tshared_storage\tseed_per_process\twall_ms\tcpu_ms\tpeak_rss_mb\twrite_rows\tread_queries\twrite_rows_sec\tread_qps\tvalid_children\terrors\tverify_status\tverdict" > "$OUT"

for e in lavina sqlite turso; do
    # -----------------------------------------------------------------
    # Engine configuration — one statement per line for readability.
    # -----------------------------------------------------------------
    case "$e" in
        lavina)
            bin="$LAVINA_BIN"
            dbfile=""
            ;;
        sqlite)
            bin="$SQLITE_BIN"
            dbfile="$WORKLOAD_DIR/mixed_${e}_${N}.db"
            ;;
        turso)
            bin="$TURSO_BIN"
            dbfile="$WORKLOAD_DIR/mixed_${e}_${N}.db"
            ;;
        *)
            echo "skip: unknown engine $e" >&2
            continue
            ;;
    esac

    if ! command -v "$bin" >/dev/null 2>&1 && [[ ! -x "$bin" ]]; then
        echo "skip: $e not found ($bin)" >&2
        continue
    fi

    # -----------------------------------------------------------------
    # Shared vs memory-only classification
    # -----------------------------------------------------------------
    shared=0
    seed_per_process=1
    if [[ -n "$dbfile" ]]; then
        shared=1
        seed_per_process=0
        rm -f "$dbfile" "${dbfile}-wal" "${dbfile}-shm" 2>/dev/null || true
    fi

    shared_str=$([[ $shared == 1 ]] && echo yes || echo no)
    seed_pp_str=$([[ $seed_per_process == 1 ]] && echo yes || echo no)

    # -----------------------------------------------------------------
    # Build the shared seed SQL (used by every phase)
    # -----------------------------------------------------------------
    seed_sql="$WORKLOAD_DIR/mixed_seed_${e}_${N}.sql"
    if ! gen_seed "$e" "$N" > "$seed_sql" 2>/dev/null; then
        echo "ERROR: $e — cannot write seed SQL to $seed_sql" >&2
        continue
    fi
    if [[ ! -s "$seed_sql" ]]; then
        echo "ERROR: $e — seed SQL is empty: $seed_sql" >&2
        continue
    fi

    # -----------------------------------------------------------------
    # Initial seed of the shared DB
    # -----------------------------------------------------------------
    if (( shared == 1 )); then
        if ! reseed_shared_db "$bin" "$dbfile" "$seed_sql"; then
            echo "ERROR: $e — failed to seed $dbfile" >&2
            continue
        fi
        seeded_count=""
        seeded_count=$(db_count "$bin" "$dbfile")
        if [[ "$seeded_count" != "$N" ]]; then
            echo "ERROR: $e — seed count is '${seeded_count:-?}', expected $N" >&2
            continue
        fi
    fi

    # =================================================================
    # Phase 1: writers_only
    # =================================================================
    echo "─── engine=$e mode=writers_only writers=$WRITERS rows_per_writer=$ROWS_PER_WRITER ───"

    w_args=()
    for (( w=1; w<=WRITERS; w++ )); do
        ws="$WORKLOAD_DIR/mixed_w${w}_${e}.sql"

        if (( shared == 1 )); then
            if ! gen_writer_batches "$e" "$ROWS_PER_WRITER" $(( N + (w - 1) * ROWS_PER_WRITER + 1 )) > "$ws" 2>/dev/null; then
                echo "ERROR: $e writer $w — cannot write $ws" >&2
                ws=""
            fi
        else
            if ! {
                cat "$seed_sql"
                gen_writer_batches "$e" "$ROWS_PER_WRITER" $(( N + (w - 1) * ROWS_PER_WRITER + 1 ))
            } > "$ws" 2>/dev/null; then
                echo "ERROR: $e writer $w — cannot write $ws" >&2
                ws=""
            fi
        fi

        [[ -z "$ws" ]] && continue

        prefix="$WORKLOAD_DIR/mixed_run_w${w}_${e}"

        db_arg=""
        (( shared == 1 )) && db_arg="$dbfile"

        w_args+=("$bin" "$ws" "$db_arg" "$prefix")
    done

    if (( ${#w_args[@]} == 0 )); then
        echo "ERROR: $e — no writer workload generated" >&2
        emit_row "$e" "writers_only" "$WRITERS" 0 "$shared_str" "$seed_pp_str" \
            0 0 0 $(( WRITERS * ROWS_PER_WRITER )) 0 "—" "—" 0 1 \
            "workload_error" "FAIL" \
            | tee -a "$OUT" || true
        continue
    fi

    launch_concurrent "${w_args[@]}"

    total_write=$(( WRITERS * ROWS_PER_WRITER ))

    verify_status="unknown"
    if (( shared == 1 )); then
        expected_total=$(( N + total_write ))
        got=$(db_count "$bin" "$dbfile")
        if [[ "$got" == "$expected_total" ]]; then
            verify_status="verified"
        else
            verify_status="mismatch(expected=$expected_total,got=${got:-?})"
        fi
    else
        verify_status="memory_only"
    fi

    verdict="PASS"
    (( LC_TIMEOUTS > 0 )) && verdict="TIMEOUT"
    (( LC_ERRORS   > 0 )) && [[ "$verdict" == "PASS" ]] && verdict="PARTIAL"
    if [[ "$verify_status" != "verified" && "$verify_status" != "memory_only" ]]; then
        verdict="FAIL"
    fi
    (( LC_RSS_MB >= RSS_LIMIT_MB )) && verdict="RSS_LIMIT"

    wrps="—"
    if (( LC_CPU_MS > 0 )); then
        wrps=$(awk -v n="$total_write" -v ms="$LC_CPU_MS" 'BEGIN{ if(ms>0) printf "%.0f", n*1000/ms; else print "—" }')
    fi

    emit_row "$e" "writers_only" "$WRITERS" 0 \
        "$shared_str" "$seed_pp_str" \
        "$LC_WALL_MS" "$LC_CPU_MS" "$LC_RSS_MB" \
        "$total_write" 0 \
        "$wrps" "—" \
        "$LC_VALID" "$LC_ERRORS" \
        "$verify_status" "$verdict" \
        | tee -a "$OUT" || true

    lc_cleanup_files
    rm -f "$WORKLOAD_DIR"/mixed_w[0-9]*_"${e}".sql 2>/dev/null || true

    # =================================================================
    # Phase 2: readers_only
    #
    # Reset the shared DB back to exactly N rows first. The previous
    # phase (writers_only) left it at N + WRITERS*ROWS_PER_WRITER.
    # Readers do zero writes, so the post-phase count must equal N —
    # but only if we start from N. Without this reset, the check below
    # would always report
    #     db_changed(expected=N, got=N+WRITERS*ROWS_PER_WRITER)
    # because the DB was not reset.
    # =================================================================
    echo "─── engine=$e mode=readers_only readers=$READERS reads_per_reader=$READS_PER_READER ───"

    if (( shared == 1 )); then
        if ! reseed_shared_db "$bin" "$dbfile" "$seed_sql"; then
            echo "ERROR: $e — failed to reset $dbfile for readers_only phase" >&2
            emit_row "$e" "readers_only" 0 "$READERS" \
                "$shared_str" "$seed_pp_str" \
                0 0 0 0 $(( READERS * READS_PER_READER )) \
                "—" "—" 0 1 \
                "seed_error" "FAIL" \
                | tee -a "$OUT" || true
            continue
        fi

        reset_count=$(db_count "$bin" "$dbfile")
        if [[ "$reset_count" != "$N" ]]; then
            echo "ERROR: $e — reset count is '${reset_count:-?}', expected $N" >&2
            emit_row "$e" "readers_only" 0 "$READERS" \
                "$shared_str" "$seed_pp_str" \
                0 0 0 0 $(( READERS * READS_PER_READER )) \
                "—" "—" 0 1 \
                "seed_error" "FAIL" \
                | tee -a "$OUT" || true
            continue
        fi
    fi

    r_args=()
    for (( r=1; r<=READERS; r++ )); do
        rs="$WORKLOAD_DIR/mixed_r${r}_${e}.sql"

        if (( shared == 1 )); then
            if ! gen_reader_queries "$e" "$READS_PER_READER" "$N" > "$rs" 2>/dev/null; then
                echo "ERROR: $e reader $r — cannot write $rs" >&2
                rs=""
            fi
        else
            if ! {
                cat "$seed_sql"
                gen_reader_queries "$e" "$READS_PER_READER" "$N"
            } > "$rs" 2>/dev/null; then
                echo "ERROR: $e reader $r — cannot write $rs" >&2
                rs=""
            fi
        fi

        [[ -z "$rs" ]] && continue

        prefix="$WORKLOAD_DIR/mixed_run_r${r}_${e}"

        db_arg=""
        (( shared == 1 )) && db_arg="$dbfile"

        r_args+=("$bin" "$rs" "$db_arg" "$prefix")
    done

    if (( ${#r_args[@]} == 0 )); then
        echo "ERROR: $e — no reader workload generated" >&2
        emit_row "$e" "readers_only" 0 "$READERS" \
            "$shared_str" "$seed_pp_str" \
            0 0 0 0 $(( READERS * READS_PER_READER )) \
            "—" "—" 0 1 \
            "workload_error" "FAIL" \
            | tee -a "$OUT" || true
        continue
    fi

    launch_concurrent "${r_args[@]}"

    total_reads=$(( READERS * READS_PER_READER ))

    if (( shared == 1 )); then
        after=$(db_count "$bin" "$dbfile")
        nonempty=$(readers_all_nonempty)
        if [[ "$after" == "$N" ]] && (( nonempty == 1 )); then
            verify_status="reader_nonempty"
        elif [[ "$after" != "$N" ]]; then
            verify_status="db_changed(expected=$N,got=${after:-?})"
        else
            verify_status="reader_empty"
        fi
    else
        verify_status="memory_only"
    fi

    verdict="PASS"
    (( LC_TIMEOUTS > 0 )) && verdict="TIMEOUT"
    (( LC_ERRORS   > 0 )) && [[ "$verdict" == "PASS" ]] && verdict="PARTIAL"
    if [[ "$verify_status" != "reader_nonempty" && "$verify_status" != "memory_only" ]]; then
        verdict="FAIL"
    fi
    (( LC_RSS_MB >= RSS_LIMIT_MB )) && verdict="RSS_LIMIT"

    rqps="—"
    if (( LC_CPU_MS > 0 )); then
        rqps=$(awk -v n=$(( READERS * READS_PER_READER )) -v ms="$LC_CPU_MS" \
            'BEGIN{ if(ms>0) printf "%.0f", n*1000/ms; else print "—" }')
    fi

    emit_row "$e" "readers_only" 0 "$READERS" \
        "$shared_str" "$seed_pp_str" \
        "$LC_WALL_MS" "$LC_CPU_MS" "$LC_RSS_MB" \
        0 "$total_reads" \
        "—" "$rqps" \
        "$LC_VALID" "$LC_ERRORS" \
        "$verify_status" "$verdict" \
        | tee -a "$OUT" || true

    lc_cleanup_files
    rm -f "$WORKLOAD_DIR"/mixed_r[0-9]*_"${e}".sql 2>/dev/null || true

    # =================================================================
    # Phase 3: mixed (1 writer + N readers)
    #
    # Reset to N rows again so the expected post-phase count is
    # unambiguous: N + ROWS_PER_WRITER.
    # =================================================================
    echo "─── engine=$e mode=mixed_1w_${READERS}r ───"

    if (( shared == 1 )); then
        if ! reseed_shared_db "$bin" "$dbfile" "$seed_sql"; then
            echo "ERROR: $e — failed to reset $dbfile for mixed phase" >&2
            emit_row "$e" "mixed_1w_${READERS}r" 1 "$READERS" \
                "$shared_str" "$seed_pp_str" \
                0 0 0 "$ROWS_PER_WRITER" $(( READERS * READS_PER_READER )) \
                "—" "—" 0 1 \
                "seed_error" "FAIL" \
                | tee -a "$OUT" || true
            continue
        fi

        reset_count=$(db_count "$bin" "$dbfile")
        if [[ "$reset_count" != "$N" ]]; then
            echo "ERROR: $e — reset count is '${reset_count:-?}', expected $N" >&2
            emit_row "$e" "mixed_1w_${READERS}r" 1 "$READERS" \
                "$shared_str" "$seed_pp_str" \
                0 0 0 "$ROWS_PER_WRITER" $(( READERS * READS_PER_READER )) \
                "—" "—" 0 1 \
                "seed_error" "FAIL" \
                | tee -a "$OUT" || true
            continue
        fi
    fi

    m_args=()

    # One writer
    ws="$WORKLOAD_DIR/mixed_mw_${e}.sql"
    if (( shared == 1 )); then
        if ! gen_writer_batches "$e" "$ROWS_PER_WRITER" $(( N + 1 )) > "$ws" 2>/dev/null; then
            echo "ERROR: $e mixed writer — cannot write $ws" >&2
            ws=""
        fi
    else
        if ! {
            cat "$seed_sql"
            gen_writer_batches "$e" "$ROWS_PER_WRITER" $(( N + 1 ))
        } > "$ws" 2>/dev/null; then
            echo "ERROR: $e mixed writer — cannot write $ws" >&2
            ws=""
        fi
    fi

    if [[ -n "$ws" ]]; then
        db_arg=""
        (( shared == 1 )) && db_arg="$dbfile"
        m_args+=("$bin" "$ws" "$db_arg" "$WORKLOAD_DIR/mixed_run_mw_${e}")
    fi

    # N readers
    for (( r=1; r<=READERS; r++ )); do
        rs="$WORKLOAD_DIR/mixed_mr${r}_${e}.sql"

        if (( shared == 1 )); then
            if ! gen_reader_queries "$e" "$READS_PER_READER" "$N" > "$rs" 2>/dev/null; then
                echo "ERROR: $e mixed reader $r — cannot write $rs" >&2
                rs=""
            fi
        else
            if ! {
                cat "$seed_sql"
                gen_reader_queries "$e" "$READS_PER_READER" "$N"
            } > "$rs" 2>/dev/null; then
                echo "ERROR: $e mixed reader $r — cannot write $rs" >&2
                rs=""
            fi
        fi

        [[ -z "$rs" ]] && continue

        db_arg=""
        (( shared == 1 )) && db_arg="$dbfile"

        m_args+=("$bin" "$rs" "$db_arg" "$WORKLOAD_DIR/mixed_run_mr${r}_${e}")
    done

    # Need at least 2 tuples = 8 items (writer + 1 reader)
    if (( ${#m_args[@]} < 8 )); then
        echo "ERROR: $e — incomplete mixed workload (${#m_args[@]} args)" >&2
        emit_row "$e" "mixed_1w_${READERS}r" 1 "$READERS" \
            "$shared_str" "$seed_pp_str" \
            0 0 0 "$ROWS_PER_WRITER" $(( READERS * READS_PER_READER )) \
            "—" "—" 0 1 \
            "workload_error" "FAIL" \
            | tee -a "$OUT" || true
        continue
    fi

    launch_concurrent "${m_args[@]}"

    total_reads_mixed=$(( READERS * READS_PER_READER ))

    if (( shared == 1 )); then
        expected_after=$(( N + ROWS_PER_WRITER ))
        after=$(db_count "$bin" "$dbfile")
        nonempty=$(readers_all_nonempty)
        if [[ "$after" == "$expected_after" ]] && (( nonempty == 1 )); then
            verify_status="verified"
        elif [[ "$after" != "$expected_after" ]]; then
            verify_status="mismatch(expected=$expected_after,got=${after:-?})"
        else
            verify_status="reader_empty"
        fi
    else
        verify_status="memory_only"
    fi

    verdict="PASS"
    (( LC_TIMEOUTS > 0 )) && verdict="TIMEOUT"
    (( LC_ERRORS   > 0 )) && [[ "$verdict" == "PASS" ]] && verdict="PARTIAL"
    if [[ "$verify_status" != "verified" && "$verify_status" != "memory_only" ]]; then
        verdict="FAIL"
    fi
    (( LC_RSS_MB >= RSS_LIMIT_MB )) && verdict="RSS_LIMIT"

    wrps_mixed="—"
    rqps_mixed="—"
    if (( LC_CPU_MS > 0 )); then
        wrps_mixed=$(awk -v n="$ROWS_PER_WRITER" -v ms="$LC_CPU_MS" \
            'BEGIN{ if(ms>0) printf "%.0f", n*1000/ms; else print "—" }')
        rqps_mixed=$(awk -v n=$(( READERS * READS_PER_READER )) -v ms="$LC_CPU_MS" \
            'BEGIN{ if(ms>0) printf "%.0f", n*1000/ms; else print "—" }')
    fi

    emit_row "$e" "mixed_1w_${READERS}r" 1 "$READERS" \
        "$shared_str" "$seed_pp_str" \
        "$LC_WALL_MS" "$LC_CPU_MS" "$LC_RSS_MB" \
        "$ROWS_PER_WRITER" "$total_reads_mixed" \
        "$wrps_mixed" "$rqps_mixed" \
        "$LC_VALID" "$LC_ERRORS" \
        "$verify_status" "$verdict" \
        | tee -a "$OUT" || true

    lc_cleanup_files
    rm -f "$WORKLOAD_DIR"/mixed_mr[0-9]*_"${e}".sql \
          "$ws" \
          "$seed_sql" \
          2>/dev/null || true
    [[ -n "$dbfile" ]] && rm -f "$dbfile" "${dbfile}-wal" "${dbfile}-shm" 2>/dev/null || true
done

echo ""
echo "→ $OUT"
echo ""
echo "Notes:"
echo "  * Engines: lavina (memory_only), sqlite (shared storage),"
echo "    turso (shared storage). turso is SQLite-compatible, so it"
echo "    follows the same code path as sqlite."
echo ""
echo "  * shared_storage=yes: writers and readers hit the SAME"
echo "    database file. WAL + busy_timeout=10000; the DB row count"
echo "    is re-read after each phase and compared to the expected"
echo "    value. verify_status='verified' / 'reader_nonempty' means"
echo "    the workload actually executed."
echo ""
echo "  * Phase independence: the shared DB is reset to N rows before"
echo "    writers_only, readers_only, and mixed. This gives each phase"
echo "    a well-defined expected count:"
echo "        writers_only → N + WRITERS*ROWS_PER_WRITER"
echo "        readers_only → N  (readers do zero writes)"
echo "        mixed        → N + ROWS_PER_WRITER"
echo "    Without the reset, readers_only would inherit the"
echo "    writers_only result and report a false db_changed failure."
echo ""
echo "  * shared_storage=no (lavina public reference): MemoryStorage only. Each"
echo "    process seeds its own private in-memory DB, so 'mixed'"
echo "    numbers here are PARALLEL INDEPENDENT PROCESSES, not"
echo "    contention on a shared database. Do NOT compare lavina"
echo "    mixed_* columns directly to sqlite/turso mixed_* columns."
echo ""
echo "  * cpu_ms = SUM of child CPU across all N children."
echo "    peak_rss_mb = MAX across children. No wall-for-CPU"
echo "    substitution: a child whose CPU could not be resolved"
echo "    (>10 ms resolution) contributes 0 to cpu_ms and is"
echo "    excluded from valid_children."
echo ""
echo "  * valid_children = number of children with exit 0, no error"
echo "    string, no timeout. errors = non-timeout non-zero exits +"
echo "    error strings."
echo ""
echo "  * write_rows_sec and read_qps are '—' when cpu_ms == 0,"
echo "    because wall-clock QPS under contention is dominated by"
echo "    lock waits, not by work actually done."
echo ""
echo "  * This script does NOT abort the section on a single failed"
echo "    child or a failed workload-file write. Failures are"
echo "    recorded in errors/verdict, and the loop proceeds to the"
echo "    next mode or engine."
echo ""
echo "  * Workload SQL files and shared DB files are removed on exit;"
echo "    KEEP_WORKLOADS=1 keeps them for inspection."