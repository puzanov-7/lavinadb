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
#  Оркестратор CRUD
# ───────────────────────────────────────────────────────────────────────────
#  Запускает все CRUD-сценарии и печатает сравнение с лучшим конкурентом.
#  Выводит: для каждой пары (scenario, n) — кто лучший и отношение Lavina.
#  Читать: ratio > 1 — Lavina быстрее; < 1 — медленнее.
#  Запуск:  LAVINA_BIN=... ./bench_runner.sh
# ───────────────────────────────────────────────────────────────────────────


# bench_runner.sh — run all CRUD scenarios and emit comparison vs best competitor.

set -euo pipefail

N_LIST="${N_LIST:-1000 10000 100000}"
OUT_DIR="${OUT_DIR:-./bench_results}"

mkdir -p "$OUT_DIR"

for N in $N_LIST; do
    echo ""
    echo "═══════════ N = $N ═══════════"
    N=$N OUT="$OUT_DIR/crud_${N}.tsv" ./bench_crud.sh
done

# summary: for each (scenario, n), find best engine and lavina's ratio
{
    echo -e "n\tscenario\tbest_engine\tbest_ops\tlavina_ops\tratio_lavina_vs_best"
    for N in $N_LIST; do
        awk -F'\t' -v n="$N" '
            NR==1 { next }
            {
                key = $2
                if (!(key in best) || $7+0 > best[key]) {
                    best[key] = $7+0
                    who[key]  = $1
                }
                if ($1 == "lavina") lavina[key] = $7+0
            }
            END {
                for (k in best) {
                    r = (lavina[k] > 0) ? best[k]/lavina[k] : 0
                    printf "%s\t%s\t%s\t%.1f\t%.1f\t%.1fx\n", \
                        n, k, who[k], best[k], lavina[k]+0, r
                }
            }' "$OUT_DIR/crud_${N}.tsv"
    done
} > "$OUT_DIR/summary.tsv"

echo ""
echo "═══════════ SUMMARY ═══════════"
column -t -s $'\t' "$OUT_DIR/summary.tsv"
echo ""
echo "→ $OUT_DIR/summary.tsv"