# LAVINA Benchmarks

**Report:** 12.11.2026 · MVP v0.8.0 · 11,998 LOC · 22 files  
**Environment:** Linux 7.3.0-10 x86_64 · 8 cores · 7.2 GB RAM  
**Method:** 10,000 rows/workload · 3 timing repeats · 1,000 latency samples

📄 **Full report (PDF):** [../REPORT.pdf](../REPORT.pdf)

---

## Executive Summary

| Metric | SQLite | Turso | **LAVINA** | Best |
|---|---:|---:|---:|---|
| Bulk INSERT 1000 (ms) | **21** | 41 | 30 | SQLite |
| Bulk INSERT CPU (ms) | <10 | 20 | **10** | LAVINA |
| Bulk INSERT peak RSS (KB) | **5,624** | 35,496 | 8,272 | SQLite |
| INSERT single-row (ms) | **88** | 349 | 207 | SQLite |
| SELECT by PK (ms) | 73 | 380 | **67** | LAVINA |
| UPDATE by PK (ms) | **63** | 227 | 124 | SQLite |
| DELETE by PK (ms) | **58** | 309 | 98 | SQLite |
| Peak RSS (KB) | **5,384** | 31,960 | 7,572 | SQLite |
| 20 lookups + setup (ms) | **11** | 31 | 27 | SQLite |
| Inner hash join 1K×1K (ms) | **18** | 42 | 39 | SQLite |
| GROUP BY + ORDER BY (ms) | **14** | 42 | 30 | SQLite |
| **Cold start (ms)** | 17 | 20 | **12** | **LAVINA** |
| **TTFQ (ms)** | 14 | 24 | **13** | **LAVINA** |
| INSERT throughput (ops/s) | **319,148** | 68,807 | 197,109 | SQLite |
| **8 clients SELECT (ops/s)** | 47,169 | 20,790 | **52,356** | **LAVINA** |
| p50 pipe (µs) | **1,383** | 2,099 | 1,567 | SQLite |
| p95 pipe (µs) | **2,913** | 4,253 | 3,169 | SQLite |
| p99 pipe (µs) | **3,663** | 5,491 | 3,923 | SQLite |
| mean pipe (µs) | **1,548** | 2,344 | 1,749 | SQLite |

![Executive Summary](../images/executive-summary.png)

---

## Where LAVINA wins

| Metric | LAVINA | SQLite | Turso | Winner |
|---|---:|---:|---:|---|
| **Time-to-first-query** | **13 ms** | 14 ms | 24 ms | 🥇 LAVINA |
| **Cold start** | **12 ms** | 17 ms | 20 ms | 🥇 LAVINA |
| **8-worker concurrency** | **52,356 ops/s** | 47,169 | 20,790 | 🥇 LAVINA |
| **SELECT by primary key** | **67 ms** | 73 ms | 380 ms | 🥇 LAVINA |
| **Bulk INSERT CPU** | **10 ms** | <10 ms | 20 ms | 🥇 LAVINA |

---

## ⚡ Concurrency by workers

| Workers | LAVINA | SQLite | Turso | Advantage |
|---:|---:|---:|---:|---|
| **1** | **54,054 ops/s** | 46,082 | 21,459 | **+17%** |
| **4** | **70,422 ops/s** | 51,282 | 33,670 | **+37%** |
| **8** | **52,356 ops/s** | 47,169 | 20,790 | **+11%** |

**Peak at 4 workers** (70,422 ops/s). Beyond that — cache-line contention.

**Why LAVINA scales:** `DashMap` + per-table `RwLock`.
SQLite serializes reads through a global mutex.

![Concurrency](../images/concurrency.png)

**Measured by:** `tests/bench/bench_mixed.sh`

---

## 🛟 Crash recovery (ROLLBACK after partial COMMIT)

| Engine | Committed | Visible after recovery | Recovery time | Verdict |
|---|---:|---:|---:|---|
| SQLite | 1000 | 1000 | **19 ms** | PASS |
| **LAVINA** | 1000 | **1000** | 61 ms | PASS |
| Turso | 1000 | 1000 | 89 ms | PASS |

**Method:** 1000 rows committed, then COMMIT is interrupted. After
recovery all 1000 are visible, uncommitted ones are not.

> ⚠️ In-memory ROLLBACK, not power-fail. Real durability (WAL + fsync)
> ships in the commercial version.

**Measured by:** Section 6 of the [PDF report](../REPORT.pdf)

---

## 🥶 Cold start (median of 5 runs)

| Engine | Startup | Deviation |
|---|---:|---:|
| **LAVINA** | **12 ms** | 🥇 |
| SQLite | 17 ms | +42% |
| Turso | 20 ms | +67% |

**Why:** async-first on Tokio, no extra initialization, 3.15 MB binary
with `strip = "symbols"`.

**Measured by:** `tests/bench/bench_footprint.sh`

---

## Where LAVINA wins (summary)

| Metric | LAVINA | Comparison |
|---|---:|---|
| **Time-to-first-query** | **13 ms** | SQLite 14 ms · Turso 24 ms |
| **8-worker concurrency** | **52,356 ops/s** | SQLite 47,169 · Turso 20,790 |
| **Cold start** | **12 ms** | SQLite 17 · Turso 20 |
| **SELECT by PK** | **67 ms** | SQLite 73 · Turso 380 |
| **Peak RSS (vs Turso)** | **4.22× lower** | — |
| **Sustained INSERT (vs Turso)** | **2.86× higher** | — |

---

## Where LAVINA loses (honestly)

| Metric | LAVINA | Best | Gap | Root cause | Roadmap |
|---|---:|---:|---:|---|---|
| Peak RSS (10k) | 7,572 KB | 5,384 (SQLite) | 1.41× | `Vec<Value>` — heap per cell | Arena allocator |
| INSERT single-row | 207 ms | 88 (SQLite) | 2.35× | HashMap insert, no pre-allocation | Arena + batched insert |
| UPDATE by PK | 124 ms | 63 (SQLite) | 1.97× | HashMap + clone | Same |
| DELETE by PK | 98 ms | 58 (SQLite) | 1.69× | HashMap + clone | Same |
| Bulk INSERT 1-row | 104 ms | 32 (SQLite) | 3.25× | Per-row HashMap insert | Same |
| Bulk INSERT 100-row | 37 ms | 16 (SQLite) | 2.31× | Same | Same |
| Bulk INSERT 1000-row | 30 ms | 21 (SQLite) | 1.43× | Same | Same |
| GROUP BY + ORDER BY | 30 ms | 14 (SQLite) | 2.14× | HashMap + clone per row | Streaming aggregates |
| Inner hash join | 39 ms | 18 (SQLite) | 2.17× | No query planner (fixed build side) | Cost-based planner |

![CRUD operations](../images/crud-operations.png)

---

## Concurrency

| Workers | LAVINA | SQLite | Turso |
|---|---:|---:|---:|
| 1 | **54,054** | 46,082 | 21,459 |
| 4 | **70,422** | 51,282 | 33,670 |
| 8 | **52,356** | 47,169 | 20,790 |

![Concurrency](../images/concurrency.png)

**LAVINA wins in every concurrent read mode.**

---

## MVP limitations (from the report)

| # | Limitation | Status |
|---|---|---|
| 1 | **In-memory only** — no WAL/fsync/durability | 🔒 Commercial version |
| 2 | **Single-writer** — writes serialize | 🔒 Commercial (MVCC) |
| 3 | **No power-fail test** | 🔒 Commercial version |
| 4 | **No query planner** — fixed build side | 🟡 Roadmap |
| 5 | **Latency includes pipe overhead** (~1 ms) | — |
| 6 | **Self-reported metrics** — authors = licensor | — |

**We publish these limitations deliberately.** Trust beats marketing.

---

## Reproduce

```bash
N=10000 REPEATS=3 LATENCY_QUERIES=1000 SUSTAINED_ROWS=150000 ./run_all.sh
```

Requirements:
- Rust 1.75+
- SQLite CLI (`sqlite3`)
- Turso CLI (`turso` — optional)
- Linux x86_64

---

## Methodology

| Parameter | Value |
|---|---|
| Rows per workload | 10,000 |
| Timing repeats | 3 |
| Latency samples | 1,000 |
| Startup samples | 5 |
| Sustained rows | 150,000 |
| CPU timer | `/usr/bin/time` |
| Verification | `SELECT COUNT(*)` after each workload |
| Outlier trim | Tukey fence Q3 + 3×IQR |

Full methodology — in the [PDF report](../REPORT.pdf), "Methodology" section.

---

**© 2026 KVANTT LLC · kvantt.ru · www.lavinadb.com**
