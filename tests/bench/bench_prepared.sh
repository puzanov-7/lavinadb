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
#  Prepared statements
# ───────────────────────────────────────────────────────────────────────────
#  Проверяет: подготовленные вставки против unprepared.
#  Замеряет: us_per_insert для каждого режима.
#  Ограничение: REPL публичной сборки не поддерживает PREPARE-биндинг.
#  Читать: prepared должен быть быстрее; иначе — не оптимизировано.
#  Запуск:  LAVINA_BIN=... ./bench_prepared.sh
# ───────────────────────────────────────────────────────────────────────────


set -euo pipefail
if [[ -f "$HOME/.cargo/env" ]]; then source "$HOME/.cargo/env"; fi
export PATH="$HOME/.local/bin:$HOME/.turso:$PATH"

N="${N:-10000}"
REPEATS="${REPEATS:-3}"
OUT="${OUT:-./bench_prepared.tsv}"
WORKLOAD_DIR="${WORKLOAD_DIR:-./bench_workloads}"
KEEP_WORKLOADS="${KEEP_WORKLOADS:-0}"
mkdir -p "$WORKLOAD_DIR"
LAVINA_BIN="${LAVINA_BIN:-./target/release/lavina}"
SQLITE_BIN="${SQLITE_BIN:-sqlite3}"

HAVE_TIME=0
if command -v /usr/bin/time >/dev/null 2>&1 && /usr/bin/time -v true >/dev/null 2>&1; then HAVE_TIME=1; fi

cleanup() {
    (( BASHPID == $$ )) || return 0
    if (( KEEP_WORKLOADS == 0 )); then
        rm -f "$WORKLOAD_DIR"/prep_*.sql 2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

gen_unprep() {
    local n=$1
    echo "CREATE TABLE bench (id INT NOT NULL, v INT NOT NULL);"
    local i
    for (( i=1; i<=n; i++ )); do
        echo "INSERT INTO bench (id, v) VALUES ($i, $i);"
    done
}

run_once() {
    local bin=$1 sql=$2
    local out err tfile t0 t1 wall_ms rc=0
    out=$(mktemp); err=$(mktemp); tfile=$(mktemp)
    t0=$(date +%s%N)
    if (( HAVE_TIME == 1 )); then
        timeout 600 /usr/bin/time -v -o "$tfile" "$bin" < "$sql" > "$out" 2> "$err" || rc=$?
    else
        : > "$tfile"; timeout 600 "$bin" < "$sql" > "$out" 2> "$err" || rc=$?
    fi
    t1=$(date +%s%N); wall_ms=$(( (t1 - t0) / 1000000 ))
    local cpu_ms=0
    if (( HAVE_TIME == 1 )); then
        local u s
        u=$(grep -a "User time" "$tfile" | awk -F': ' '{print $2}' | head -1)
        s=$(grep -a "System time" "$tfile" | awk -F': ' '{print $2}' | head -1)
        cpu_ms=$(awk -v u="$u" -v s="$s" 'BEGIN{printf "%d", (u+s)*1000}' 2>/dev/null || echo 0)
    fi
    (( cpu_ms == 0 )) && cpu_ms=$wall_ms
    local errors
    errors=$(grep -a -c -E "Execution error|Parse error|Error:" "$out" "$err" 2>/dev/null || true)
    errors=$(printf '%s\n' "$errors" | awk -F: '{s+=$NF} END {print s+0}')
    local v="PASS"
    (( rc == 124 )) && v="TIMEOUT"
    (( rc != 0 && rc != 124 )) && v="FAIL"
    (( errors > 0 )) && v="FAIL"
    printf "%d\t%d\t%s\n" "$wall_ms" "$cpu_ms" "$v"
    rm -f "$out" "$err" "$tfile"
}

run_med() {
    local bin=$1 sql=$2
    local walls=() cpus=() v_agg="PASS"
    local r
    for (( r=1; r<=REPEATS; r++ )); do
        local w c v
        IFS=$'\t' read -r w c v < <(run_once "$bin" "$sql")
        walls+=("$w"); cpus+=("$c"); [[ "$v" != "PASS" ]] && v_agg="$v"
    done
    local mw mc
    mw=$(printf '%s\n' "${walls[@]}" | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}')
    mc=$(printf '%s\n' "${cpus[@]}" | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}')
    printf "%d\t%d\t%s\n" "$mw" "$mc" "$v_agg"
}

echo -e "engine\tmode\tn\twall_ms\tcpu_ms\tus_per_insert\tverdict" > "$OUT"

# Only unprepared inserts are measurable via stdin.
# Prepared statement timing depends on engine CLI exposing PREPARE;
# see bench_limits.sh feature matrix. Lavina prepared path is API-only in public reference.

for e in lavina sqlite; do
    bin_var="${e^^}_BIN"
    bin="${!bin_var:-}"
    if ! command -v "$bin" >/dev/null 2>&1 && [[ ! -x "$bin" ]]; then
        echo "skip: $e not found ($bin)" >&2; continue
    fi
    sql="$WORKLOAD_DIR/prep_unprep_${e}_${N}.sql"
    gen_unprep "$N" > "$sql"
    echo "─── engine=$e mode=unprepared n=$N ───"
    IFS=$'\t' read -r w c v < <(run_med "$bin" "$sql")
    usi=$(awk -v c="$c" -v n="$N" 'BEGIN{ if(n>0) printf "%.1f", c*1000/n; else print 0 }')
    printf "%s\tunprepared\t%d\t%d\t%d\t%s\t%s\n" "$e" "$N" "$w" "$c" "$usi" "$v" | tee -a "$OUT"
    rm -f "$sql"
done

echo ""
echo "→ $OUT"
echo "  * Only unprepared inserts are measured via stdin."
echo "  * Prepared statement timing depends on engine CLI exposing PREPARE; see feature matrix."
echo "  * Lavina: prepared path is API-only in public reference — REPL has no bind command."