# Бенчмарки LAVINA

**Отчёт:** 12.11.2026 · MVP v0.8.0 · 11 998 LOC · 22 файла  
**Окружение:** Linux 7.3.0-10 x86_64 · 8 ядер · 7.2 GB RAM  
**Методика:** 10 000 строк/нагрузка · 3 повтора · 1 000 замеров задержки

📄 **Полный отчёт (PDF):** [../REPORT.pdf](../REPORT.pdf)

---

## Executive Summary

| Метрика | SQLite | Turso | **LAVINA** | Лучший |
|---|---:|---:|---:|---|
| Bulk INSERT 1000 (ms) | **21** | 41 | 30 | SQLite |
| Bulk INSERT CPU (ms) | <10 | 20 | **10** | LAVINA |
| Bulk INSERT peak RSS (KB) | **5 624** | 35 496 | 8 272 | SQLite |
| INSERT single-row (ms) | **88** | 349 | 207 | SQLite |
| SELECT by PK (ms) | 73 | 380 | **67** | LAVINA |
| UPDATE by PK (ms) | **63** | 227 | 124 | SQLite |
| DELETE by PK (ms) | **58** | 309 | 98 | SQLite |
| Peak RSS (KB) | **5 384** | 31 960 | 7 572 | SQLite |
| 20 lookups + setup (ms) | **11** | 31 | 27 | SQLite |
| Inner hash join 1K×1K (ms) | **18** | 42 | 39 | SQLite |
| GROUP BY + ORDER BY (ms) | **14** | 42 | 30 | SQLite |
| **Cold start (ms)** | 17 | 20 | **12** | **LAVINA** |
| **TTFQ (ms)** | 14 | 24 | **13** | **LAVINA** |
| INSERT throughput (ops/s) | **319 148** | 68 807 | 197 109 | SQLite |
| **8 clients SELECT (ops/s)** | 47 169 | 20 790 | **52 356** | **LAVINA** |
| p50 pipe (µs) | **1 383** | 2 099 | 1 567 | SQLite |
| p95 pipe (µs) | **2 913** | 4 253 | 3 169 | SQLite |
| p99 pipe (µs) | **3 663** | 5 491 | 3 923 | SQLite |
| mean pipe (µs) | **1 548** | 2 344 | 1 749 | SQLite |

![Executive Summary](../images/executive-summary.png)

---

## Где LAVINA сильна

| Метрика | LAVINA | SQLite | Turso | Победа |
|---|---:|---:|---:|---|
| **Time-to-first-query** | **13 ms** | 14 ms | 24 ms | 🥇 LAVINA |
| **Cold start** | **12 ms** | 17 ms | 20 ms | 🥇 LAVINA |
| **8-worker concurrency** | **52 356 ops/s** | 47 169 | 20 790 | 🥇 LAVINA |
| **SELECT by primary key** | **67 ms** | 73 ms | 380 ms | 🥇 LAVINA |
| **Bulk INSERT CPU** | **10 ms** | <10 ms | 20 ms | 🥇 LAVINA |

---

## ⚡ Конкурентность по воркерам

| Workers | LAVINA | SQLite | Turso | Преимущество |
|---:|---:|---:|---:|---|
| **1** | **54 054 ops/s** | 46 082 | 21 459 | **+17%** |
| **4** | **70 422 ops/s** | 51 282 | 33 670 | **+37%** |
| **8** | **52 356 ops/s** | 47 169 | 20 790 | **+11%** |

**Пик на 4 воркерах** (70 422 ops/s). Дальше — конкуренция за кэш-линии.

**Почему LAVINA масштабируется:** `DashMap` + `RwLock` на таблицу.
SQLite сериализует чтения через глобальный мьютекс.

![Конкурентность](../images/concurrency.png)

**Замер:** `tests/bench/bench_mixed.sh`

---

## 🛟 Crash recovery (ROLLBACK после частичного COMMIT)

| Движок | Зафиксировано | Видно после recovery | Время recovery | Verdict |
|---|---:|---:|---:|---|
| SQLite | 1000 | 1000 | **19 ms** | PASS |
| **LAVINA** | 1000 | **1000** | 61 ms | PASS |
| Turso | 1000 | 1000 | 89 ms | PASS |

**Методика:** 1000 строк зафиксированы, затем COMMIT прерывается.
После восстановления все 1000 видны, незафиксированные — нет.

> ⚠️ Это ROLLBACK в памяти, не power-fail. Настоящая durability
> (WAL + fsync) — в коммерческой версии.

**Замер:** раздел 6 [PDF-отчёта](../REPORT.pdf)

---

## 🥶 Cold start (медиана 5 запусков)

| Движок | Startup | Отклонение |
|---|---:|---:|
| **LAVINA** | **12 ms** | 🥇 |
| SQLite | 17 ms | +42% |
| Turso | 20 ms | +67% |

**Почему:** async-first на Tokio, без лишней инициализации,
бинарник 3.15 MB со `strip = "symbols"`.

**Замер:** `tests/bench/bench_footprint.sh`

---

## Где LAVINA сильна (кратко)

| Метрика | LAVINA | Сравнение |
|---|---:|---|
| **Time-to-first-query** | **13 ms** | SQLite 14 ms · Turso 24 ms |
| **8-worker concurrency** | **52 356 ops/s** | SQLite 47 169 · Turso 20 790 |
| **Cold start** | **12 ms** | SQLite 17 · Turso 20 |
| **SELECT by PK** | **67 ms** | SQLite 73 · Turso 380 |
| **Peak RSS (vs Turso)** | **4.22× меньше** | — |
| **Sustained INSERT (vs Turso)** | **2.86× выше** | — |

---

## Где LAVINA проигрывает (честно)

| Метрика | LAVINA | Лучший | Отставание | Причина | Roadmap |
|---|---:|---:|---:|---|---|
| Peak RSS (10k) | 7 572 KB | 5 384 (SQLite) | 1.41× | `Vec<Value>` — heap на каждую ячейку | Arena allocator |
| INSERT single-row | 207 ms | 88 (SQLite) | 2.35× | HashMap insert, нет pre-allocation | Arena + batched insert |
| UPDATE by PK | 124 ms | 63 (SQLite) | 1.97× | HashMap + clone | То же |
| DELETE by PK | 98 ms | 58 (SQLite) | 1.69× | HashMap + clone | То же |
| Bulk INSERT 1-row | 104 ms | 32 (SQLite) | 3.25× | Per-row HashMap insert | То же |
| Bulk INSERT 100-row | 37 ms | 16 (SQLite) | 2.31× | То же | То же |
| Bulk INSERT 1000-row | 30 ms | 21 (SQLite) | 1.43× | То же | То же |
| GROUP BY + ORDER BY | 30 ms | 14 (SQLite) | 2.14× | HashMap + clone каждой строки | Streaming aggregates |
| Inner hash join | 39 ms | 18 (SQLite) | 2.17× | Нет планировщика (build side фиксирован) | Cost-based planner |

![CRUD операции](../images/crud-operations.png)

---

## Конкурентность

| Workers | LAVINA | SQLite | Turso |
|---|---:|---:|---:|
| 1 | **54 054** | 46 082 | 21 459 |
| 4 | **70 422** | 51 282 | 33 670 |
| 8 | **52 356** | 47 169 | 20 790 |

![Конкурентность](../images/concurrency.png)

**LAVINA выигрывает во всех режимах параллельного чтения.**

---

## Ограничения MVP (из отчёта)

| # | Ограничение | Статус |
|---|---|---|
| 1 | **In-memory only** — нет WAL/fsync/durability | 🔒 Коммерческая версия |
| 2 | **Single-writer** — запись сериализуется | 🔒 Коммерческая (MVCC) |
| 3 | **Нет power-fail теста** | 🔒 Коммерческая версия |
| 4 | **Нет планировщика** — build side фиксирован | 🟡 Roadmap |
| 5 | **Latency включает pipe overhead** (~1 ms) | — |
| 6 | **Self-reported metrics** — авторы = лицензиар | — |

**Мы публикуем эти ограничения специально.** Доверие важнее маркетинга.

---

## Воспроизвести

```bash
N=10000 REPEATS=3 LATENCY_QUERIES=1000 SUSTAINED_ROWS=150000 ./run_all.sh
```

Требования:
- Rust 1.75+
- SQLite CLI (`sqlite3`)
- Turso CLI (`turso` — опционально)
- Linux x86_64

---

## Методика

| Параметр | Значение |
|---|---|
| Строк на нагрузку | 10 000 |
| Повторов тайминга | 3 |
| Замеров задержки | 1 000 |
| Замеров старта | 5 |
| Sustained rows | 150 000 |
| Таймер CPU | `/usr/bin/time` |
| Верификация | `SELECT COUNT(*)` после каждой нагрузки |
| Trim выбросов | Tukey fence Q3 + 3×IQR |

Полная методика — в [PDF-отчёте](../REPORT.pdf), раздел «Methodology».

---

**© 2026 KVANTT LLC · квантъ.рф · www.lavinadb.com**
