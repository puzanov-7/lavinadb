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
#  Длительная запись
# ───────────────────────────────────────────────────────────────────────────
#  Проверяет: стабильность при непрерывной записи (30 с по умолчанию).
#  Замеряет: мгновенный throughput по секундам + RSS.
#  Читать: падение rows_per_sec_instant = утечка или деградация.
#  Запуск:  LAVINA_BIN=... DURATION=30 ./bench_sustained.sh
# ───────────────────────────────────────────────────────────────────────────


# Copyright (c) 2026 KVANTT LLC (INN 5024262519, OGRN 1265000044748).
# Author: Puzanov Andrey Anatolyevich <cp@lavinadb.com>.
# Contact: cp@lavinadb.com · www.lavinadb.com
# Watermark: v0.0 @ 12.11.2026.
#
# ============================================================================
# bench_sustained.sh — sustained write throughput with per-interval delta metrics.
# ============================================================================
#
# v3 — what changed vs v2:
# ============================================================================
#
#   1. SECONDARY SIDECAR IN run_all.sh §4 SCHEMA.
#
#      v2's detailed TSV ($OUT) has 10 columns, one row per interval plus
#      a final summary row:
#          engine, second, cumulative_rows, rss_mb, wall_ms,
#          rows_per_sec_instant, verdict, batch_size, shared_storage,
#          verify_status
#
#      run_all.sh §4 emits a 5-column TSV:
#          engine, rows, wall_ms, throughput_ops_s, verdict
#
#      §14's compute_winners reads column `throughput_ops_s` by header
#      name from bench_sustained.tsv. On a v2 detailed file that column
#      does not exist — the closest is `rows_per_sec_instant`, but the
#      one row that has a meaningful aggregate throughput is the FINAL
#      summary row, where `rows_per_sec_instant` is literally "—". So a
#      v2 file is silently unusable by compute_winners for the sustained
#      metric.
#
#      v3 still writes the detailed file to $OUT, AND emits a sidecar at
#      ${OUT%.tsv}.summary.tsv with one row per engine in exactly §4's
#      schema:
#
#          engine   rows   wall_ms   throughput_ops_s   verdict
#          lavina   7500   3021      2482               PASS
#          sqlite   12000  3011      3985               PASS
#          turso    4000   3050      1311               PASS
#
#      `rows` is the total number of rows that actually landed (verify
#      this against the final cumulative_rows in the detailed file).
#      `throughput_ops_s = rows * 1000 / wall_ms`.
#
#   2. WORKFLOW NOTE (repeated in the Notes section at the end of the
#      script's output):
#
#      For use with run_all.sh's dynamic report:
#          cp bench_sustained.summary.tsv evidence/bench_sustained.tsv
#      The detailed $OUT file is for human analysis and is NOT consumed
#      by compute_winners — it is deliberately NOT the file the report
#      reads, because §4 writes its own bench_sustained.tsv and the two
#      must not collide.
#
#   3. PRESERVED FROM v2 (all v2 semantics, fixes, and comments):
#
#      * ONE long-lived engine process per run, driven via bash coproc.
#        State persists across intervals — that is the whole point of a
#        sustained test.
#      * Per-interval DELTA metrics: wall_ms (col 5) and
#        rows_per_sec_instant (col 6) are per-batch, not cumulative.
#      * RSS sampled from /proc/PID/status every interval (real trend,
#        not one peak at exit).
#      * Verification via FINALCOUNT sentinel + VERIFY_END sentinel;
#        verify_status is 'verified' / 'mismatch(e=X,g=Y)' / 'unreadable'
#        / 'timeout' / 'process_died' / 'not_verified'.
#      * stdbuf -oL where available.
#      * sqlite writes to a file-backed DB with WAL + busy_timeout;
#        lavina is memory-only (MemoryStorage) but writes DO accumulate
#        within the single live process.
#      * cleanup trap, KEEP_WORKLOADS, WORKLOAD_DIR layout.
#
# ============================================================================
# v2 — what was wrong with v1 and how v2 fixes it
# ============================================================================
#
# v1 behavior (WRONG):
#   For each second of $DURATION:
#     1. Append a new batch of BATCH INSERT rows to a growing file
#        `work_sql` (which already contains CREATE TABLE + all previous
#        batches).
#     2. Run `engine < work_sql` — a brand-new process that reloads the
#        whole workload from scratch, including CREATE TABLE and every
#        prior batch.
#     3. Report `cumulative_rows / wall_ms` as "rows_per_sec_instant".
#
#   Consequences of v1:
#     * The engine is restarted at every sample. Nothing is "sustained" —
#       each sample is a full reload. State does not persist.
#     * "Instant" rows/sec is actually a cumulative average over the
#       growing workload, not an instantaneous rate. It flattens toward
#       the per-batch steady-state only as N grows.
#     * RSS is only captured as Maximum resident set size at process exit
#       — one number per sample, not a trend. The claim "RSS growth > 10%
#       over ${DURATION}s = probable leak" is based on comparing this one
#       peak to the first sample's peak. For an in-memory engine that
#       grows with the row count, that "growth" is EXPECTED, not a leak.
#     * sqlite3 was invoked without a file argument, so each "sustained"
#       sqlite run was actually memory-only and vanished at exit. The
#       sqlite numbers in the report therefore did not measure sqlite
#       durability at all.
#     * No verification that the batches actually landed. A workload
#       that silently stopped after the first INSERT would have looked
#       "fast".
#
# v2 behavior (CORRECT):
#   For each engine:
#     1. Start ONE long-lived process via bash `coproc`, connected to the
#        harness through a pair of pipes:
#           - sqlite: file-backed DB with WAL + busy_timeout. Batches are
#             durable; state persists across the entire run.
#           - lavina public reference: MemoryStorage only (see bench_limits.sh). The
#             process stays alive, so writes DO accumulate inside it —
#             shared_storage=no documents that nothing is durable across
#             process exit.
#        stdbuf -oL forces line-buffered stdout (when available) so that
#        sentinel markers appear promptly regardless of the engine's
#        internal buffering.
#     2. Send PRAGMAs (sqlite) + CREATE TABLE, wait for SETUP marker.
#     3. Loop for $DURATION seconds:
#           - Generate batch of BATCH rows
#           - Record t0, send batch + unique `BATCH_<N>_DONE` sentinel
#           - Block until the sentinel appears on stdout
#           - Record t1, read RSS from /proc/PID/status (not /usr/bin/time)
#           - Emit: second, cumulative_rows, rss_mb, delta_ms, delta_rps
#     4. Send SELECT 'FINALCOUNT', COUNT(*) FROM bench; + VERIFY_END,
#        parse the count, compare to expected, record verify_status.
#     5. Send EOF, wait for clean exit (kill if hung), remove DB files.
#
#   Consequences of v2:
#     * wall_ms (col 5) and rows_per_sec_instant (col 6) are now per-
#       interval DELTAS, not cumulative averages. This is the whole
#       point of a sustained test.
#     * RSS is sampled from /proc every second: real trend, not one peak.
#     * sqlite has persistent state across batches (file-backed, WAL).
#     * lavina accumulates in memory within one process (correct).
#     * verify_status confirms the batches actually landed.
#     * No wall-for-CPU substitution anywhere — CPU is not measured here;
#       this script is about sustained WALL throughput and RSS trend.
#
# ============================================================================
# Output schemas
# ============================================================================
#
#   Detailed ($OUT, unchanged from v2, 10 columns):
#       engine, second, cumulative_rows, rss_mb, wall_ms,
#       rows_per_sec_instant, verdict, batch_size, shared_storage,
#       verify_status
#
#   Sidecar (${OUT%.tsv}.summary.tsv, NEW in v3, 5 columns — matches §4):
#       engine, rows, wall_ms, throughput_ops_s, verdict
#
#   Columns 1-7 of $OUT keep the SAME NAMES AND POSITIONS as v1/v2, so
#   any external consumer that reads $1/$3/$4/$6/$7 continues to work.
#   The SEMANTICS of $5 (wall_ms) and $6 (rows_per_sec_instant) are
#   delta metrics (this was the v2 fix).
#
#   The last $OUT row per engine has second = DURATION + 1,
#   rows_per_sec_instant = "—", wall_ms = total elapsed ms for the whole
#   run, verdict = PASS/FAIL, and verify_status in the last column.
#
#   Sidecar $rows = total rows that landed; sidecar $wall_ms = total
#   elapsed ms; sidecar $throughput_ops_s = rows * 1000 / wall_ms.
#
# ============================================================================
# Verdict values (per $OUT sample)
# ============================================================================
#   PASS        — sample completed, RSS below limit.
#   RSS_LIMIT   — RSS ≥ RSS_LIMIT_MB at this sample.
#   FAIL        — final row only: verify_status != verified.
#
# verify_status values ($OUT final row only):
#   verified           — SELECT COUNT(*) == cumulative_rows.
#   mismatch(e=X,g=Y)  — counts differ; workload incomplete or lost writes.
#   unreadable         — could not parse COUNT(*) output.
#   timeout            — a batch marker was not seen within BATCH_TIMEOUT.
#   process_died       — engine exited before the batch marker appeared.
#   not_verified       — verification was not attempted (should not happen).
#
# Sidecar verdict values:
#   PASS        — verify_status == verified.
#   VERIFY_FAIL — verify_status in {mismatch*, unreadable, not_verified}.
#   TIMEOUT     — a batch marker timed out.
#   FAIL        — process died before a batch marker appeared.
# ============================================================================

set -euo pipefail

if [[ -f "$HOME/.cargo/env" ]]; then source "$HOME/.cargo/env"; fi
export PATH="$HOME/.local/bin:$HOME/.turso:$PATH"

DURATION="${DURATION:-30}"
BATCH="${BATCH:-100}"
BATCH_TIMEOUT="${BATCH_TIMEOUT:-60}"
SETUP_TIMEOUT="${SETUP_TIMEOUT:-60}"
VERIFY_TIMEOUT="${VERIFY_TIMEOUT:-30}"
RSS_LIMIT_MB="${RSS_LIMIT_MB:-1000}"
OUT="${OUT:-./bench_sustained.tsv}"
WORKLOAD_DIR="${WORKLOAD_DIR:-./bench_workloads}"
KEEP_WORKLOADS="${KEEP_WORKLOADS:-0}"

# Sidecar path: same directory and basename as $OUT, `.summary.tsv` suffix.
# If OUT does not end in `.tsv`, append `.summary.tsv` to the whole name.
if [[ "$OUT" == *.tsv ]]; then
    SIDECAR="${OUT%.tsv}.summary.tsv"
else
    SIDECAR="${OUT}.summary.tsv"
fi

mkdir -p "$WORKLOAD_DIR"
TURSO_BIN="${TURSO_BIN:-turso}"
LAVINA_BIN="${LAVINA_BIN:-./target/release/lavina}"
SQLITE_BIN="${SQLITE_BIN:-sqlite3}"

HAVE_STDBUF=0
command -v stdbuf >/dev/null 2>&1 && HAVE_STDBUF=1

cleanup() {
    (( BASHPID == $$ )) || return 0
    if (( KEEP_WORKLOADS == 0 )); then
        rm -f "$WORKLOAD_DIR"/sustained_* 2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# ===========================================================================
# Workload generation
# ===========================================================================

# One batch = one multi-row INSERT statement. Multi-row INSERT keeps the
# statement count low so per-interval overhead is dominated by rows, not
# by round trips.
gen_batch() {
    local batch=$1 offset=$2
    echo "INSERT INTO bench (id, k, c) VALUES "
    local first=1 j
    for (( j=1; j<=batch; j++ )); do
        local id=$(( offset + j ))
        (( first )) || printf ", "
        printf "(%d, %d, 'r%d')" "$id" "$id" "$id"
        first=0
    done
    echo ";"
}

engine_setup_sql() {
    local engine=$1
    case "$engine" in
        sqlite)
            echo "PRAGMA journal_mode=WAL;"
            echo "PRAGMA synchronous=NORMAL;"
            echo "PRAGMA busy_timeout=10000;"
            ;;
    esac
    echo "CREATE TABLE bench (id INT NOT NULL, k INT NOT NULL, c TEXT);"
}

# ===========================================================================
# Markers and helpers
# ===========================================================================

# Wait for `marker` to appear on a line read from file descriptor $fd.
# Process liveness is checked every iteration; a dead process aborts.
#
# Returns: 0 = found, 1 = timeout, 2 = process died.
#
# Implementation notes:
#   * `read -t 1` blocks up to 1 second per iteration. We loop until
#     either the marker is seen, the process is gone, or the overall
#     timeout expires.
#   * Lines that do not contain the marker are discarded — they are
#     engine status messages / prompts, not data we need. This drains
#     the pipe so a chatty engine cannot block on a full buffer.
#   * If the engine is silent, `read -t 1` returns 1 each second; we
#     simply retry. This is the intended path for engines that do not
#     print a prompt.
wait_for_marker() {
    local marker=$1
    local fd=$2
    local pid=$3
    local timeout=$4
    local start_ts=$(date +%s)
    local line
    while true; do
        if ! kill -0 "$pid" 2>/dev/null; then
            return 2
        fi
        if IFS= read -r -t 1 line <&"$fd" 2>/dev/null; then
            if [[ "$line" == *"$marker"* ]]; then
                return 0
            fi
        fi
        if (( $(date +%s) - start_ts >= timeout )); then
            return 1
        fi
    done
}

# Read VmRSS for a PID and return it in MB. Returns 0 if unreadable.
proc_rss_mb() {
    local pid=$1
    if [[ -r "/proc/$pid/status" ]]; then
        local kb
        kb=$(awk '/^VmRSS:/ {print $2; exit}' "/proc/$pid/status" 2>/dev/null || echo 0)
        echo $(( ${kb:-0} / 1024 ))
    else
        echo 0
    fi
}

# Clean shutdown of a coproc:
#   1. Close its stdin so it sees EOF.
#   2. Wait up to 5s for it to exit naturally (sqlite flushes WAL on
#      clean exit — we do NOT want to SIGKILL before that).
#   3. If still alive, SIGTERM, wait 0.5s, SIGKILL.
#   4. wait to reap the zombie.
#
# Reads global ENGINE array (created by `coproc ENGINE {...}`).
shutdown_coproc() {
    local pid=$1
    # shellcheck disable=SC2188
    exec {ENGINE[1]}>&- 2>/dev/null || true
    local wait_start=$(date +%s)
    while kill -0 "$pid" 2>/dev/null && (( $(date +%s) - wait_start < 5 )); do
        sleep 0.1
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null || true
        sleep 0.5
        kill -KILL "$pid" 2>/dev/null || true
    fi
    wait "$pid" 2>/dev/null || true
}

# ===========================================================================
# Main per-engine routine
# ===========================================================================

run_sustained() {
    local engine=$1
    local bin=$2
    local dbfile=$3

    local shared="no"
    [[ -n "$dbfile" ]] && shared="yes"

    echo "─── engine=$engine duration=${DURATION}s batch=$BATCH shared_storage=$shared ───"

    # Launch via coproc. stdbuf -oL forces line-buffered stdout where
    # available, so sentinels show up immediately instead of waiting for
    # a 4 KiB block to fill. exec replaces the subshell so $ENGINE_PID
    # points at the engine binary itself.
    if (( HAVE_STDBUF == 1 )); then
        if [[ -n "$dbfile" ]]; then
            coproc ENGINE { exec stdbuf -oL "$bin" "$dbfile"; }
        else
            coproc ENGINE { exec stdbuf -oL "$bin"; }
        fi
    else
        if [[ -n "$dbfile" ]]; then
            coproc ENGINE { exec "$bin" "$dbfile"; }
        else
            coproc ENGINE { exec "$bin"; }
        fi
    fi
    local pid=$ENGINE_PID

    # --- setup phase ------------------------------------------------------
    {
        engine_setup_sql "$engine"
        echo "SELECT 'SETUP_MARKER';"
    } >&"${ENGINE[1]}"

    local rc=0
    wait_for_marker "SETUP_MARKER" "${ENGINE[0]}" "$pid" "$SETUP_TIMEOUT" || rc=$?
    if (( rc != 0 )); then
        echo "  ✗ setup failed (rc=$rc)" >&2
        shutdown_coproc "$pid"
        return 1
    fi

    # --- batch loop -------------------------------------------------------
    local total_rows=0
    local offset=0
    local start_ts=$(date +%s%N)
    local second=0
    local failure=""

    while (( second < DURATION )); do
        second=$(( second + 1 ))

        local batch_sql
        batch_sql=$(mktemp)
        gen_batch "$BATCH" "$offset" > "$batch_sql"

        local t0=$(date +%s%N)
        cat "$batch_sql" >&"${ENGINE[1]}"
        echo "SELECT 'BATCH_${second}_DONE';" >&"${ENGINE[1]}"
        rm -f "$batch_sql"

        local brc=0
        wait_for_marker "BATCH_${second}_DONE" "${ENGINE[0]}" "$pid" "$BATCH_TIMEOUT" || brc=$?

        if (( brc != 0 )); then
            echo "  ✗ batch $second failed (rc=$brc)" >&2
            if (( brc == 1 )); then
                failure="timeout"
            else
                failure="process_died"
            fi
            break
        fi

        local t1=$(date +%s%N)
        local delta_ms=$(( (t1 - t0) / 1000000 ))

        offset=$(( offset + BATCH ))
        total_rows=$(( total_rows + BATCH ))

        local rss_mb
        rss_mb=$(proc_rss_mb "$pid")

        local rps="—"
        if (( delta_ms > 0 )); then
            rps=$(awk -v n="$BATCH" -v ms="$delta_ms" 'BEGIN{ printf "%.0f", n*1000/ms }')
        fi

        local verdict="PASS"
        (( rss_mb >= RSS_LIMIT_MB )) && verdict="RSS_LIMIT"

        printf "%s\t%d\t%d\t%d\t%d\t%s\t%s\t%d\t%s\tsampling\n" \
            "$engine" "$second" "$total_rows" "$rss_mb" "$delta_ms" "$rps" \
            "$verdict" "$BATCH" "$shared" >> "$OUT"
    done

    # --- verification phase ----------------------------------------------
    local verify_status="not_verified"
    local final_verdict="PASS"

    if [[ -z "$failure" ]]; then
        echo "SELECT 'FINALCOUNT', COUNT(*) FROM bench;" >&"${ENGINE[1]}"
        echo "SELECT 'VERIFY_END';" >&"${ENGINE[1]}"

        local final_count=""
        local verify_start=$(date +%s)
        local line
        while true; do
            if ! kill -0 "$pid" 2>/dev/null; then
                break
            fi
            if IFS= read -r -t 1 line <&"${ENGINE[0]}" 2>/dev/null; then
                if [[ "$line" == *"FINALCOUNT"* ]]; then
                    final_count=$(echo "$line" | grep -oE '[0-9]+' | tail -1)
                fi
                if [[ "$line" == *"VERIFY_END"* ]]; then
                    break
                fi
            fi
            if (( $(date +%s) - verify_start >= VERIFY_TIMEOUT )); then
                break
            fi
        done

        if [[ "$final_count" == "$total_rows" ]]; then
            verify_status="verified"
        elif [[ -n "$final_count" ]]; then
            verify_status="mismatch(expected=$total_rows,got=$final_count)"
            final_verdict="FAIL"
        else
            verify_status="unreadable"
            final_verdict="FAIL"
        fi
    else
        verify_status="$failure"
        final_verdict="FAIL"
    fi

    # --- final summary row -----------------------------------------------
    local total_ms=$(( ($(date +%s%N) - start_ts) / 1000000 ))
    local final_rss
    final_rss=$(proc_rss_mb "$pid")

    printf "%s\t%d\t%d\t%d\t%d\t%s\t%s\t%d\t%s\t%s\n" \
        "$engine" "$(( second + 1 ))" "$total_rows" "$final_rss" "$total_ms" "—" \
        "$final_verdict" "$BATCH" "$shared" "$verify_status" >> "$OUT"

    # --- sidecar row (run_all.sh §4 schema) ------------------------------
    # One row per engine. `rows` = rows that actually landed, `wall_ms` =
    # total elapsed, `throughput_ops_s` = rows*1000/wall_ms, `verdict` =
    # §4-compatible verdict derived from verify_status.
    local sidecar_verdict="PASS"
    case "$verify_status" in
        verified)      sidecar_verdict="PASS" ;;
        timeout)       sidecar_verdict="TIMEOUT" ;;
        process_died)  sidecar_verdict="FAIL" ;;
        mismatch*)     sidecar_verdict="VERIFY_FAIL" ;;
        unreadable)    sidecar_verdict="VERIFY_FAIL" ;;
        not_verified)  sidecar_verdict="VERIFY_FAIL" ;;
        *)             sidecar_verdict="FAIL" ;;
    esac

    local sidecar_rps=0
    if (( total_ms > 0 && total_rows > 0 )); then
        sidecar_rps=$(awk -v n="$total_rows" -v ms="$total_ms" \
            'BEGIN{ printf "%d", n*1000/ms }')
    fi

    printf "%s\t%d\t%d\t%d\t%s\n" \
        "$engine" "$total_rows" "$total_ms" "$sidecar_rps" "$sidecar_verdict" \
        >> "$SIDECAR"

    shutdown_coproc "$pid"
    return 0
}

# ===========================================================================
# Main
# ===========================================================================

echo -e "engine\tsecond\tcumulative_rows\trss_mb\twall_ms\trows_per_sec_instant\tverdict\tbatch_size\tshared_storage\tverify_status" > "$OUT"
echo -e "engine\trows\twall_ms\tthroughput_ops_s\tverdict" > "$SIDECAR"

for e in lavina sqlite turso; do
    case "$e" in
        lavina) bin="$LAVINA_BIN"; dbfile="" ;;
        sqlite) bin="$SQLITE_BIN"; dbfile="$WORKLOAD_DIR/sustained_sqlite_${DURATION}s.db" ;;
        turso)  bin="$TURSO_BIN";  dbfile="$WORKLOAD_DIR/sustained_turso_${DURATION}s.db" ;;
    esac

    if ! command -v "$bin" >/dev/null 2>&1 && [[ ! -x "$bin" ]]; then
        echo "skip: $e not found ($bin)" >&2
        continue
    fi

    if [[ -n "$dbfile" ]]; then
        rm -f "$dbfile" "${dbfile}-wal" "${dbfile}-shm" 2>/dev/null || true
    fi

    run_sustained "$e" "$bin" "$dbfile" || true

    if [[ -n "$dbfile" ]]; then
        rm -f "$dbfile" "${dbfile}-wal" "${dbfile}-shm" 2>/dev/null || true
    fi
done

echo ""
echo "→ $OUT          (detailed, 10 columns — for human analysis)"
echo "→ $SIDECAR      (5 columns, matches run_all.sh §4 — for compute_winners)"
echo ""
echo "Notes:"
echo "  * ONE long-lived engine process per run, driven via bash coproc."
echo "    Batches are sent incrementally over stdin; the engine is NOT"
echo "    restarted between samples. This is the whole point of a"
echo "    sustained test: state must persist across intervals."
echo ""
echo "  * Column semantics in $OUT:"
echo "      wall_ms            (col 5) = wall time for THIS batch only."
echo "      rows_per_sec_instant (col 6) = batch_size / wall_ms * 1000,"
echo "                                   i.e. delta rows per second for"
echo "                                   this interval."
echo "    The final row per engine has second = DURATION + 1, wall_ms ="
echo "    total elapsed ms for the whole run, and rows_per_sec_instant ="
echo "    '—'. Aggregate throughput for the run is in the SIDECAR, not"
echo "    in the detailed file."
echo ""
echo "  * RSS is sampled from /proc/PID/status at every interval — a real"
echo "    trend, not a single Maximum resident set size from /usr/bin/time."
echo "    For an in-memory engine (lavina public reference), RSS SHOULD grow with row"
echo "    count: that is expected, not a leak. A leak would show RSS still"
echo "    growing after rows stop increasing."
echo ""
echo "  * shared_storage=yes (sqlite): file-backed DB with WAL and"
echo "    busy_timeout. Batches are durable; state persists for the whole"
echo "    run. shared_storage=no (lavina public reference) reflects the documented"
echo "    public reference limitation — MemoryStorage only, nothing survives process"
echo "    exit — but within this single session writes do accumulate,"
echo "    which is what the sustained curve measures."
echo ""
echo "  * verify_status is set on the $OUT final row (second = DURATION +"
echo "    1). 'verified' means SELECT COUNT(*) matched cumulative_rows."
echo "    Anything else (mismatch / timeout / process_died / unreadable)"
echo "    means the run should be treated as FAIL in downstream reports."
echo ""
echo "  * stdbuf -oL forces line-buffered stdout where available, so"
echo "    sentinels appear promptly. Without it, some engines block-buffer"
echo "    output and the first sentinel would only be seen at process exit."
echo ""
echo "  * Sentinel format: after each batch the harness writes"
echo "        SELECT 'BATCH_<N>_DONE';"
echo "    and blocks until that string appears on stdout. This works for"
echo "    any engine that emits the literal marker, regardless of prompt"
echo "    or result formatting."
echo ""
echo "  * Batch marker lines and setup/verification marker lines are"
echo "    discarded by the reader; only the parsed FINALCOUNT value is"
echo "    extracted for verification."
echo ""
echo "  * WORKFLOW: run_all.sh's dynamic report (§14 compute_winners)"
echo "    reads evidence/bench_sustained.tsv expecting the 5-column schema"
echo "    (engine, rows, wall_ms, throughput_ops_s, verdict). The detailed"
echo "    $OUT file is NOT that schema, so do not copy it into evidence/"
echo "    directly. Use the sidecar instead:"
echo ""
echo "        cp $SIDECAR evidence/bench_sustained.tsv"
echo ""
echo "    Or just run ./run_all.sh — its §4 inline measurement already"
echo "    produces evidence/bench_sustained.tsv in the correct format, and"
echo "    this standalone script is only needed for a longer / more"
echo "    rigorous sustained write test (e.g. DURATION=300 BATCH=1000)."
echo ""
echo "  * Sidecar verdict mapping (from verify_status):"
echo "      verified      → PASS"
echo "      timeout       → TIMEOUT"
echo "      process_died  → FAIL"
echo "      mismatch*     → VERIFY_FAIL"
echo "      unreadable    → VERIFY_FAIL"
echo "      not_verified  → VERIFY_FAIL"
echo "      other         → FAIL"
echo ""
echo "  * Workload SQL files and the sqlite DB are removed on exit;"
echo "    KEEP_WORKLOADS=1 keeps them for inspection."