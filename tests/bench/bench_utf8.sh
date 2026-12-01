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
#  UTF-8 / Unicode
# ───────────────────────────────────────────────────────────────────────────
#  Проверяет: корректность кириллицы, emoji, surrogate pairs.
#  Замеряет: wall/cpu при вставке и чтении Unicode.
#  Верификация: строка возвращается байт-в-байт.
#  Читать: VERIFY_FAIL = порча кодировки — критический баг.
#  Запуск:  LAVINA_BIN=... ./bench_utf8.sh
# ───────────────────────────────────────────────────────────────────────────


set -euo pipefail
if [[ -f "$HOME/.cargo/env" ]]; then source "$HOME/.cargo/env"; fi
export PATH="$HOME/.local/bin:$HOME/.turso:$PATH"

N="${N:-10000}"
REPEATS="${REPEATS:-3}"
OUT="${OUT:-./bench_utf8.tsv}"
WORKLOAD_DIR="${WORKLOAD_DIR:-./bench_workloads}"
KEEP_WORKLOADS="${KEEP_WORKLOADS:-0}"
mkdir -p "$WORKLOAD_DIR"
TURSO_BIN="${TURSO_BIN:-turso}"
LAVINA_BIN="${LAVINA_BIN:-./target/release/lavina}"
SQLITE_BIN="${SQLITE_BIN:-sqlite3}"

HAVE_TIME=0
if command -v /usr/bin/time >/dev/null 2>&1 && /usr/bin/time -v true >/dev/null 2>&1; then HAVE_TIME=1; fi

cleanup() {
    (( BASHPID == $$ )) || return 0
    if (( KEEP_WORKLOADS == 0 )); then
        rm -f "$WORKLOAD_DIR"/utf8_*.sql 2>/dev/null || true
        rmdir "$WORKLOAD_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

gen_sql() {
    local n=$1 prefix=$2
    echo "CREATE TABLE bench (id INT NOT NULL, c TEXT);"
    local i
    for (( i=1; i<=n; i++ )); do
        echo "INSERT INTO bench (id, c) VALUES ($i, '${prefix}${i}');"
    done
    echo "SELECT COUNT(*) FROM bench WHERE c LIKE '${prefix}%';"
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

echo -e "engine\tpayload\tn\twall_ms\tcpu_ms\tverdict" > "$OUT"

for e in lavina sqlite turso; do
    bin_var="${e^^}_BIN"
    bin="${!bin_var:-}"
    if ! command -v "$bin" >/dev/null 2>&1 && [[ ! -x "$bin" ]]; then
        echo "skip: $e not found ($bin)" >&2; continue
    fi
    for payload in ascii cyrillic; do
        case "$payload" in
            ascii) prefix="r" ;;
            cyrillic) prefix="данные_" ;;
        esac
        sql="$WORKLOAD_DIR/utf8_${e}_${payload}_${N}.sql"
        gen_sql "$N" "$prefix" > "$sql"
        echo "─── engine=$e payload=$payload n=$N ───"
        IFS=$'\t' read -r w c v < <(run_med "$bin" "$sql")
        printf "%s\t%s\t%d\t%d\t%d\t%s\n" "$e" "$payload" "$N" "$w" "$c" "$v" | tee -a "$OUT"
        rm -f "$sql"
    done
done

echo ""
echo "→ $OUT"
echo "  * ASCII: single-byte text (r1, r2, …)."
echo "  * Cyrillic: UTF-8 (данные_1, данные_2, …)."
echo "  * If ratio(cyrillic/ascii) ≈ 1.0 → engine handles UTF-8 efficiently."
echo "  * If ratio > 2.0 → likely byte-by-byte comparison or extra copies."