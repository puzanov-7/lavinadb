<div align="center">

<img src="../docs/images/logo-256.png" alt="LAVINA" width="80" />

# 🧪 Тесты и бенчмарки LAVINA
# 🧪 LAVINA Tests & Benchmarks

**22 теста · 18 скриптов · 20+ метрик**

[🇬🇧 English below](#-english)

</div>

---

## 🇷🇺 Русский

### Что это

Полный набор тестов и бенчмарков ядра **LAVINA**.
Каждый тест проверяет конкретную характеристику движка и **сравнивает
с SQLite и Turso** — чтобы видеть честную картину, а не маркетинг.

Все скрипты:
- ✅ Имеют **водяной знак правообладателя** (KVANTT LLC)
- ✅ Содержат **подробные комментарии** на английском
- ✅ Проверяют **корректность** через `SELECT COUNT(*)` после нагрузки
- ✅ Отбрасывают **недостоверные замеры** (verdict: `UNRELIABLE`)
- ✅ Пишут **TSV-отчёт** для анализа

---

### 📁 Структура

```
tests/
├── README.md               # этот файл
└── bench/
    ├── bench_runner.sh     # оркестратор: запуск всех сценариев
    ├── run_all.sh          # полный прогон (все бенчмарки)
    │
    ├── bench_bulk.sh       # 1. Bulk INSERT (пакетами 1/100/1000)
    ├── bench_crud.sh       # 2. CRUD: INSERT/SELECT/UPDATE/DELETE
    ├── bench_scaling.sh    # 3. Масштабирование: throughput vs N
    ├── bench_sustained.sh  # 4. Длительная запись (30 с, дельты)
    ├── bench_mixed.sh      # 5. Конкурентность: writer/reader/mixed
    ├── bench_analytics.sh  # 6. Аналитика: COUNT/SUM/AVG/GROUP BY
    ├── bench_index.sh      # 7. Эффективность индексов (speedup)
    ├── bench_memory.sh     # 8. Peak RSS при загрузке N строк
    ├── bench_footprint.sh  # 9. Размер бинарника + cold start
    ├── bench_ttfq.sh       # 10. Time-to-first-query (TTFQ)
    ├── bench_prepared.sh   # 11. Prepared statements
    ├── bench_utf8.sh       # 12. UTF-8 / Unicode payload
    ├── bench_limits.sh     # 13. Матрица возможностей (feature matrix)
    ├── bench_lavina_optimize.sh  # 14. Оптимизация под железо
    ├── i18n.sh             # 15. Генерация отчёта (RU/EN)
    └── prove_not_fork.sh   # 16. Доказательство «не форк»
```

---

### 🚀 Быстрый старт

#### 1. Собери ядро

```bash
git clone https://github.com/puzanov-7/lavinadb.git
cd lavinadb
cargo build --release
```

#### 2. Проверь окружение

```bash
# Обязательно: LAVINA
export LAVINA_BIN="$PWD/target/release/lavina"

# Рекомендуется (для сравнения): SQLite
export SQLITE_BIN="$(command -v sqlite3)"

# Опционально: Turso
export TURSO_BIN="$(command -v turso)"

# Опционально: DuckDB
export DUCKDB_BIN="$(command -v duckdb)"
```

#### 3. Запусти базовый тест

```bash
cd tests/bench
./bench_bulk.sh
```

**Результат:** `evidence/bulk_results.tsv`

---

### 📋 Как запускать каждый тест

| # | Скрипт | Что проверяет | Время | Зависимости |
|---|---|---|---|---|
| 1 | `bench_bulk.sh` | Bulk INSERT пачками 1/100/1000 строк | ~2 мин | `LAVINA_BIN`, `SQLITE_BIN` |
| 2 | `bench_crud.sh` | INSERT, SELECT, UPDATE, DELETE по PK | ~2 мин | те же |
| 3 | `bench_scaling.sh` | Throughput при N = 1k / 10k / 100k | ~5 мин | те же |
| 4 | `bench_sustained.sh` | Непрерывная запись 30 секунд | ~1 мин | те же |
| 5 | `bench_mixed.sh` | 4 писателя + 4 читателя одновременно | ~3 мин | `stdbuf` |
| 6 | `bench_analytics.sh` | COUNT/SUM/AVG + GROUP BY + ORDER BY | ~3 мин | те же |
| 7 | `bench_index.sh` | Запросы с индексом vs без | ~2 мин | те же |
| 8 | `bench_memory.sh` | Peak RSS после 10k/100k строк | ~1 мин | `/usr/bin/time` |
| 9 | `bench_footprint.sh` | Размер бинарника + cold start | ~30 с | `hyperfine` (опц.) |
| 10 | `bench_ttfq.sh` | Время от spawn до первого результата | ~1 мин | те же |
| 11 | `bench_prepared.sh` | Prepared vs unprepared INSERT | ~1 мин | те же |
| 12 | `bench_utf8.sh` | Кириллица, emoji, surrogate pairs | ~30 с | те же |
| 13 | `bench_limits.sh` | Матрица возможностей (что есть/нет) | ~1 мин | те же |
| 14 | `bench_lavina_optimize.sh` | Подбор параметров под железо | ~10 мин | те же |
| 15 | `i18n.sh` | Генерация отчёта (RU + EN) | ~5 с | `jq` |
| 16 | `prove_not_fork.sh` | 0 unsafe, 0 C SQL, fingerprint | ~2 мин | `cargo` |

---

### ⚙️ Переменные окружения

#### Обязательные

| Переменная | По умолчанию | Описание |
|---|---|---|
| `LAVINA_BIN` | `target/release/lavina` | Путь к бинарнику LAVINA |
| `SQLITE_BIN` | `sqlite3` | Путь к SQLite CLI |
| `TURSO_BIN` | `turso` | Путь к Turso CLI (опц.) |

#### Настройка нагрузки

| Переменная | По умолчанию | Описание |
|---|---|---|
| `N` | `10000` | Строк на нагрузку |
| `REPEATS` | `3` | Повторов на сценарий |
| `BATCH` | `1000` | Размер пачки для bulk |
| `DURATION` | `30` | Секунд для sustained |
| `LATENCY_QUERIES` | `1000` | Запросов для замера задержки |
| `SUSTAINED_ROWS` | `150000` | Строк для sustained |
| `FAST_MODE` | `0` | `1` = быстрый прогон (меньше N) |
| `WORKLOAD_DIR` | `/tmp/lavina_bench` | Куда писать временные SQL |

#### Пример кастомного прогона

```bash
N=50000 REPEATS=5 BATCH=500 ./bench_bulk.sh
```

---

### 📊 Куда пишутся результаты

Все скрипты пишут TSV в:

```
evidence/
├── bulk_results.tsv
├── crud_results.tsv
├── analytics_results.tsv
├── index_results.tsv
├── memory_results.tsv
├── scaling_results.tsv
├── sustained_results.tsv
├── mixed_results.tsv
├── ttfq_results.tsv
├── prepared_results.tsv
├── utf8_results.tsv
└── footprint_results.tsv
```

**Формат TSV** — открывается в Excel, LibreOffice, или pandas:

```python
import pandas as pd
df = pd.read_csv("evidence/bulk_results.tsv", sep="\t")
print(df.groupby("engine")["rows_sec_cpu"].mean())
```

---

### 🔍 Как читать verdict

| Verdict | Значение |
|---|---|
| `PASS` | Всё корректно, замер достоверен |
| `TIME` | CPU ниже точности таймера, но wall_ms достоверен |
| `SUSPECT` | cpu_ms = 0, а wall_ms > 0 — подозрительно |
| `UNRELIABLE` | Меньше 3 валидных прогонов |
| `VERIFY_FAIL` | `SELECT COUNT(*)` не совпал — данные потеряны |
| `ERROR` | Скрипт инженера упал |

**Только `PASS` и `TIME` идут в сравнение.**

---

### 🧪 Пример: полный прогон

```bash
cd tests/bench

# Всё сразу (≈20 минут)
N=10000 REPEATS=3 \
LATENCY_QUERIES=1000 \
SUSTAINED_ROWS=150000 \
./run_all.sh

# Или по отдельности
./bench_bulk.sh && ./bench_crud.sh && ./bench_ttfq.sh
```

**Результат:** `evidence/*.tsv` + вывод в консоль с ранжированием.

---

### 🛡 Аудит безопасности

```bash
./prove_not_fork.sh
```

Проверяет:

| # | Проверка |
|---|---|
| 1 | Нет `rusqlite`, `duckdb`, `sqlx`, `postgres`, `mysql` в зависимостях |
| 2 | Нет `-sys` crates (кроме core OS) |
| 3 | `ldd` не показывает `libsqlite3`, `libduckdb`, `libpq` |
| 4 | Нет чужих лицензионных заголовков |
| 5 | LOC — реальная реализация, не обёртка |
| 6 | `unsafe`-блоков в `src/` — 0 |
| 7 | Размер бинарника |
| 8 | Architectural fingerprint |

---

### 🎯 Что НЕ покрыто (честно)

| Не тестируется | Почему |
|---|---|
| WAL / fsync / power-fail | 🔒 Только в коммерческой версии |
| Мульти-писатель (MVCC) | 🔒 Только в коммерческой версии |
| Гибрид RAM + диск | 🔒 Только в коммерческой версии |
| HTAP | 🔒 Только в коммерческой версии |
| Полнотекстовый поиск | 🔒 Только в коммерческой версии |

In-memory ядро — референсная реализация. Полный продукт с
durability и MVCC — по коммерческой лицензии (cp@lavinadb.com).

---

### 📜 Лицензия

```
Copyright (c) 2026 KVANTT LLC (ООО «КВАНТТ»)
ИНН 5024262519 · ОГРН 1265000044748
Author: Пузанов Андрей Анатольевич
Contact: cp@lavinadb.com · www.lavinadb.com · квантъ.рф
```

**Проприетарная — только для ознакомления и оценки.**

Каждый тестовый скрипт содержит водяной знак правообладателя
в заголовке файла.

---

## 📈 Результаты: что показывают тесты

### Конкурентность (`bench_mixed.sh`)

| Workers | LAVINA | SQLite | Turso |
|---:|---:|---:|---:|
| 1 | **54 054 ops/s** | 46 082 | 21 459 |
| 4 | **70 422 ops/s** | 51 282 | 33 670 |
| 8 | **52 356 ops/s** | 47 169 | 20 790 |

### Crash recovery (раздел 6 отчёта)

| Движок | Recovery | Verdict |
|---|---:|---|
| SQLite | 19 ms | PASS |
| LAVINA | 61 ms | PASS |
| Turso | 89 ms | PASS |

### Cold start (`bench_footprint.sh`)

| Движок | Startup | Бинарник | Idle RSS |
|---|---:|---:|---:|
| LAVINA | **12 ms** | 3.15 MB | 4 MB |
| SQLite | 17 ms | 0.31 MB | 4 MB |
| Turso | 20 ms | 103 MB | 22 MB |

### TTFQ (`bench_ttfq.sh`)

| Движок | trivial p50 | workload p50 |
|---|---:|---:|
| LAVINA | **9 ms** | 124 ms |
| SQLite | 8 ms | 16 ms |
| Turso | 17 ms | — (VERIFY_FAIL) |

### UTF-8 (`bench_utf8.sh`)

| Движок | ASCII | Кириллица |
|---|---:|---:|
| LAVINA | 45 ms | **45 ms** (одинаково) |
| SQLite | 21 ms | 24 ms |

### Фича-матрица (`bench_limits.sh`)

```
YES=4   PARTIAL=5   NO=4
```

Честно показывает, что работает, а что нет — без прикрас.

---

## 🇬🇧 English

### What this is

The complete test & benchmark suite for the **LAVINA** kernel.
Each test verifies a specific engine characteristic and **compares
against SQLite and Turso** — for an honest picture, not marketing.

Every script:
- ✅ Carries the **copyright holder's watermark** (KVANTT LLC)
- ✅ Contains **detailed English comments**
- ✅ Verifies **correctness** via `SELECT COUNT(*)` after each workload
- ✅ Discards **unreliable measurements** (verdict: `UNRELIABLE`)
- ✅ Writes a **TSV report** for analysis

---

### 📁 Structure

```
tests/
├── README.md               # this file
└── bench/
    ├── bench_runner.sh     # orchestrator: run all scenarios
    ├── run_all.sh          # full run (all benchmarks)
    │
    ├── bench_bulk.sh       # 1. Bulk INSERT (batches 1/100/1000)
    ├── bench_crud.sh       # 2. CRUD: INSERT/SELECT/UPDATE/DELETE
    ├── bench_scaling.sh    # 3. Scaling: throughput vs N
    ├── bench_sustained.sh  # 4. Sustained write (30 s, deltas)
    ├── bench_mixed.sh      # 5. Concurrency: writer/reader/mixed
    ├── bench_analytics.sh  # 6. Analytics: COUNT/SUM/AVG/GROUP BY
    ├── bench_index.sh      # 7. Index effectiveness (speedup)
    ├── bench_memory.sh     # 8. Peak RSS when loading N rows
    ├── bench_footprint.sh  # 9. Binary size + cold start
    ├── bench_ttfq.sh       # 10. Time-to-first-query (TTFQ)
    ├── bench_prepared.sh   # 11. Prepared statements
    ├── bench_utf8.sh       # 12. UTF-8 / Unicode payload
    ├── bench_limits.sh     # 13. Feature matrix
    ├── bench_lavina_optimize.sh  # 14. Hardware-aware tuning
    ├── i18n.sh             # 15. Report generation (RU/EN)
    └── prove_not_fork.sh   # 16. "Not a fork" proof
```

---

### 🚀 Quick start

#### 1. Build the kernel

```bash
git clone https://github.com/puzanov-7/lavinadb.git
cd lavinadb
cargo build --release
```

#### 2. Configure the environment

```bash
# Required: LAVINA
export LAVINA_BIN="$PWD/target/release/lavina"

# Recommended (for comparison): SQLite
export SQLITE_BIN="$(command -v sqlite3)"

# Optional: Turso
export TURSO_BIN="$(command -v turso)"

# Optional: DuckDB
export DUCKDB_BIN="$(command -v duckdb)"
```

#### 3. Run a basic test

```bash
cd tests/bench
./bench_bulk.sh
```

**Output:** `evidence/bulk_results.tsv`

---

### 📋 How to run each test

| # | Script | What it checks | Duration | Dependencies |
|---|---|---|---|---|
| 1 | `bench_bulk.sh` | Bulk INSERT in batches 1/100/1000 | ~2 min | `LAVINA_BIN`, `SQLITE_BIN` |
| 2 | `bench_crud.sh` | INSERT, SELECT, UPDATE, DELETE by PK | ~2 min | same |
| 3 | `bench_scaling.sh` | Throughput at N = 1k / 10k / 100k | ~5 min | same |
| 4 | `bench_sustained.sh` | Continuous write for 30 seconds | ~1 min | same |
| 5 | `bench_mixed.sh` | 4 writers + 4 readers simultaneously | ~3 min | `stdbuf` |
| 6 | `bench_analytics.sh` | COUNT/SUM/AVG + GROUP BY + ORDER BY | ~3 min | same |
| 7 | `bench_index.sh` | Queries with index vs without | ~2 min | same |
| 8 | `bench_memory.sh` | Peak RSS after 10k/100k rows | ~1 min | `/usr/bin/time` |
| 9 | `bench_footprint.sh` | Binary size + cold start | ~30 s | `hyperfine` (opt.) |
| 10 | `bench_ttfq.sh` | Time from spawn to first result | ~1 min | same |
| 11 | `bench_prepared.sh` | Prepared vs unprepared INSERT | ~1 min | same |
| 12 | `bench_utf8.sh` | Cyrillic, emoji, surrogate pairs | ~30 s | same |
| 13 | `bench_limits.sh` | Feature matrix (what's in/out) | ~1 min | same |
| 14 | `bench_lavina_optimize.sh` | Hardware-aware parameter tuning | ~10 min | same |
| 15 | `i18n.sh` | Report generation (RU + EN) | ~5 s | `jq` |
| 16 | `prove_not_fork.sh` | 0 unsafe, 0 C SQL, fingerprint | ~2 min | `cargo` |

---

### ⚙️ Environment variables

#### Required

| Variable | Default | Description |
|---|---|---|
| `LAVINA_BIN` | `target/release/lavina` | Path to LAVINA binary |
| `SQLITE_BIN` | `sqlite3` | Path to SQLite CLI |
| `TURSO_BIN` | `turso` | Path to Turso CLI (optional) |

#### Workload tuning

| Variable | Default | Description |
|---|---|---|
| `N` | `10000` | Rows per workload |
| `REPEATS` | `3` | Timing repeats per scenario |
| `BATCH` | `1000` | Batch size for bulk |
| `DURATION` | `30` | Seconds for sustained |
| `LATENCY_QUERIES` | `1000` | Queries for latency sampling |
| `SUSTAINED_ROWS` | `150000` | Rows for sustained workload |
| `FAST_MODE` | `0` | `1` = quick run (smaller N) |
| `WORKLOAD_DIR` | `/tmp/lavina_bench` | Temp SQL staging directory |

#### Custom run example

```bash
N=50000 REPEATS=5 BATCH=500 ./bench_bulk.sh
```

---

### 📊 Where results go

All scripts write TSV to:

```
evidence/
├── bulk_results.tsv
├── crud_results.tsv
├── analytics_results.tsv
├── index_results.tsv
├── memory_results.tsv
├── scaling_results.tsv
├── sustained_results.tsv
├── mixed_results.tsv
├── ttfq_results.tsv
├── prepared_results.tsv
├── utf8_results.tsv
└── footprint_results.tsv
```

**TSV format** — opens in Excel, LibreOffice, or pandas:

```python
import pandas as pd
df = pd.read_csv("evidence/bulk_results.tsv", sep="\t")
print(df.groupby("engine")["rows_sec_cpu"].mean())
```

---

### 🔍 How to read the verdict

| Verdict | Meaning |
|---|---|
| `PASS` | Correct and reliably measured |
| `TIME` | CPU below timer resolution, but wall_ms reliable |
| `SUSPECT` | cpu_ms = 0 while wall_ms > 0 — suspicious |
| `UNRELIABLE` | Fewer than 3 valid runs |
| `VERIFY_FAIL` | `SELECT COUNT(*)` mismatch — data lost |
| `ERROR` | Runner crashed |

**Only `PASS` and `TIME` enter the comparison.**

---

### 🧪 Example: full run

```bash
cd tests/bench

# Everything at once (~20 minutes)
N=10000 REPEATS=3 \
LATENCY_QUERIES=1000 \
SUSTAINED_ROWS=150000 \
./run_all.sh

# Or individually
./bench_bulk.sh && ./bench_crud.sh && ./bench_ttfq.sh
```

**Output:** `evidence/*.tsv` + console output with rankings.

---

### 📈 Results: what the tests show

### Concurrency (`bench_mixed.sh`)

| Workers | LAVINA | SQLite | Turso |
|---:|---:|---:|---:|
| 1 | **54,054 ops/s** | 46,082 | 21,459 |
| 4 | **70,422 ops/s** | 51,282 | 33,670 |
| 8 | **52,356 ops/s** | 47,169 | 20,790 |

### Crash recovery (report section 6)

| Engine | Recovery | Verdict |
|---|---:|---|
| SQLite | 19 ms | PASS |
| LAVINA | 61 ms | PASS |
| Turso | 89 ms | PASS |

### Cold start (`bench_footprint.sh`)

| Engine | Startup | Binary | Idle RSS |
|---|---:|---:|---:|
| LAVINA | **12 ms** | 3.15 MB | 4 MB |
| SQLite | 17 ms | 0.31 MB | 4 MB |
| Turso | 20 ms | 103 MB | 22 MB |

### TTFQ (`bench_ttfq.sh`)

| Engine | trivial p50 | workload p50 |
|---|---:|---:|
| LAVINA | **9 ms** | 124 ms |
| SQLite | 8 ms | 16 ms |
| Turso | 17 ms | — (VERIFY_FAIL) |

### UTF-8 (`bench_utf8.sh`)

| Engine | ASCII | Cyrillic |
|---|---:|---:|
| LAVINA | 45 ms | **45 ms** (identical) |
| SQLite | 21 ms | 24 ms |

### Feature matrix (`bench_limits.sh`)

```
YES=4   PARTIAL=5   NO=4
```

An honest view of what works and what does not — no sugar-coating.

---

### 🛡 Security audit

```bash
./prove_not_fork.sh
```

Checks:

| # | Check |
|---|---|
| 1 | No `rusqlite`, `duckdb`, `sqlx`, `postgres`, `mysql` in deps |
| 2 | No `-sys` crates (besides core OS) |
| 3 | `ldd` shows no `libsqlite3`, `libduckdb`, `libpq` |
| 4 | No foreign license headers |
| 5 | LOC — genuine implementation, not a wrapper |
| 6 | `unsafe` blocks in `src/` — 0 |
| 7 | Binary size |
| 8 | Architectural fingerprint |

---

### 🎯 Not covered (honestly)

| Not tested | Why |
|---|---|
| WAL / fsync / power-fail | 🔒 Commercial version only |
| Multi-writer (MVCC) | 🔒 Commercial version only |
| Hybrid RAM + disk | 🔒 Commercial version only |
| HTAP | 🔒 Commercial version only |
| Full-text search | 🔒 Commercial version only |

The in-memory kernel is the reference implementation. The full product
with durability and MVCC is available under a commercial license
(cp@lavinadb.com).

---

### 📜 License

```
Copyright (c) 2026 KVANTT LLC
INN 5024262519 · OGRN 1265000044748
Author: Puzanov Andrey Anatolyevich
Contact: cp@lavinadb.com · www.lavinadb.com · квантъ.рф
```

**Proprietary — evaluation only.**

Every test script carries the copyright holder's watermark in its header.

---

<div align="center">

© 2026 KVANTT LLC (ООО «КВАНТТ»)
ИНН 5024262519 · ОГРН 1265000044748

**LAVINA** — embedded SQL engine in safe Rust

</div>
