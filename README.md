<div align="center">

<img src="docs/images/logo-256.png" alt="LAVINA" width="120" />

# LAVINA

### LAVINA — встраиваемое ядро + гибридная серверная СУБД на 100% безопасном Rust
### без C-зависимостей и unsafe-блоков

**LAVINA — embedded kernel + hybrid server database written entirely in safe Rust — zero C dependencies, zero unsafe blocks.**

[![Rust](https://img.shields.io/badge/Rust-1.85%2B-000000?logo=rust&logoColor=white)](https://www.rust-lang.org)
[![unsafe: 0](https://img.shields.io/badge/unsafe-0-brightgreen)](#-безопасность--safety)
[![C deps: 0](https://img.shields.io/badge/C_dependencies-0-brightgreen)](#-безопасность--safety)
[![LOC](https://img.shields.io/badge/LOC-12_000-blue)]()
[![License](https://img.shields.io/badge/License-Proprietary-red)](LICENSE)
[![Docker](https://img.shields.io/badge/ghcr.io-lavina-enterprise-2496ED?logo=docker&logoColor=white)](https://github.com/puzanov-7/lavina-enterprise/pkgs/container/lavina-enterprise)

[🌐 www.квантъ.рф](https://www.квантъ.рф) ·
[🏢 Собственник / Owner: квантъ.рф](https://квантъ.рф) ·
[📄 Отчёт / Report (PDF)](docs/REPORT.pdf) ·
[🇬🇧 English below](#-english)

</div>

---

## 🇷🇺 Русский

### Что такое LAVINA

**LAVINA** — встраиваемый SQL-движок, написанный **с нуля на безопасном Rust**.

Никаких C/C++ библиотек. Ноль `unsafe`-блоков. ~12 000 строк кода
в 22 файлах — всё ядро: лексер, парсер, исполнитель, транзакции,
B-tree индексы, трёхзначная логика.

**Это не обёртка над SQLite.** Это собственная реализация SQL-движка,
которую можно прочитать, проверить и скомпилировать.

---

### 🟢 LAVINA уже работает в продакшене

| Проект | Описание | Ссылка |
|---|---|---|
| **GRETA** | Аналитическая платформа финансовых рынков на Python (Dash + Plotly). LAVINA используется как серверное хранилище: OHLCV, новости, метрики моделей, прогнозы | **[gsign.duckdns.org](https://gsign.duckdns.org/)** |

**GRETA** — ансамбль из 10 ML-моделей для прогнозирования золота (XAU/USDT)
и биткоина (BTC/USDT). Python-сервер обращается к LAVINA по HTTP-протоколу,
хранит все аналитические данные и результаты прогнозов.

> Это не демо-стенд — работающий продукт с живыми данными с бирж,
> 200+ новостными источниками и картой здоровья моделей.

Код GRETA (открытая часть): [github.com/puzanov-7/greta](https://github.com/puzanov-7/greta)

---

### Три режима (дорожная карта)

| Режим | Статус | Что даёт |
|---|---|---|
| **In-memory** | ✅ **В этом репозитории** | Максимальная скорость, мгновенный старт |
| **Гибрид RAM + диск** | 🔒 **Enterprise** | WAL + fsync, durability, snapshot |
| **HTAP** | 🔒 **Enterprise** | OLTP + OLAP в одном движке |

### Что в этом репозитории

Это **референсная реализация in-memory ядра** — «технический
пресс-релиз», чтобы разработчики могли:

- Изучить архитектуру SQL-движка с нуля
- Проверить бенчмарки независимо
- Убедиться в честности цифр

📄 **Полный отчёт об оценке:** [docs/REPORT.pdf](docs/REPORT.pdf)
— все 20 метрик, включая те, где LAVINA проигрывает.

### Где LAVINA сильна

| Метрика | LAVINA | SQLite | Turso | Победа |
|---|---:|---:|---:|---|
| **Time-to-first-query** | **13 ms** | 14 ms | 24 ms | 🥇 LAVINA |
| **Cold start** | **12 ms** | 17 ms | 20 ms | 🥇 LAVINA |
| **8-worker concurrency** | **52 356 ops/s** | 47 169 | 20 790 | 🥇 LAVINA |
| **SELECT by primary key** | **67 ms** | 73 ms | 380 ms | 🥇 LAVINA |
| **Bulk INSERT CPU** | **10 ms** | <10 ms | 20 ms | 🥇 LAVINA |
| **Peak RSS (vs Turso)** | 7 572 KB | 5 384 KB | 31 960 KB | 🥈 −4.22× |
| **Sustained INSERT (vs Turso)** | 197 109 ops/s | 319 148 | 68 807 | 🥈 +2.86× |

---

### ⚡ Конкурентность: чем больше ядер — тем лучше LAVINA

Ключевое преимущество LAVINA — **масштабирование чтения по ядрам**.
SQLite сериализует чтения через глобальный мьютекс; LAVINA использует
`DashMap` + `RwLock` на таблицу.

| Workers | LAVINA | SQLite | Turso | Преимущество |
|---:|---:|---:|---:|---|
| **1** | **54 054 ops/s** | 46 082 | 21 459 | **+17%** к SQLite |
| **4** | **70 422 ops/s** | 51 282 | 33 670 | **+37%** к SQLite |
| **8** | **52 356 ops/s** | 47 169 | 20 790 | **+11%** к SQLite |

> Пик — на **4 воркерах** (70 422 ops/s): дальше начинается конкуренция
> за кэш-линии. Turso отстаёт в **2.5×** на 8 воркерах.

**Замер:** `tests/bench/bench_mixed.sh`, point SELECT, 8 одновременных клиентов.

---

### 🛟 Crash recovery: откат незавершённой транзакции

| Движок | Зафиксировано | Видно после recovery | Время recovery | Verdict |
|---|---:|---:|---:|---|
| SQLite | 1000 | 1000 | **19 ms** | ✅ PASS |
| **LAVINA** | 1000 | **1000** | 61 ms | ✅ PASS |
| Turso | 1000 | 1000 | 89 ms | ✅ PASS |

**Что проверяется:** 1000 строк зафиксированы, затем частичный COMMIT
прерывается. После восстановления все 1000 строк должны быть видны,
незафиксированные — нет.

> ⚠️ Это **ROLLBACK в памяти**, а не power-fail. Настоящая durability
> (WAL + fsync) — в коммерческой версии.

**Замер:** раздел 6 отчёта [docs/REPORT.pdf](docs/REPORT.pdf).

---

### 🥶 Cold start: медиана 5 запусков

| Движок | Startup (медиана) | Отклонение |
|---|---:|---:|
| **LAVINA** | **12 ms** | 🥇 лучшая |
| SQLite | 17 ms | +42% |
| Turso | 20 ms | +67% |

**Почему:** async-first архитектура на Tokio, без лишней инициализации,
бинарник 3.15 MB со `strip = "symbols"`.

> Cold start критичен для CLI-инструментов и embedded-приложений:
> пользователь не должен ждать инициализации хранилища.

**Замер:** `tests/bench/bench_footprint.sh`, 5 пустых stdin-прогонов.

---

### Где SQLite сильнее (честно)

| Метрика | LAVINA | SQLite | Gap |
|---|---:|---:|---:|
| INSERT single-row | 207 ms | 88 ms | 2.35× |
| UPDATE by PK | 124 ms | 63 ms | 1.97× |
| DELETE by PK | 98 ms | 58 ms | 1.69× |
| GROUP BY + ORDER BY | 30 ms | 14 ms | 2.14× |
| Inner hash join | 39 ms | 18 ms | 2.17× |
| Peak RSS (10k rows) | 7 572 KB | 5 384 KB | 1.41× |

**Мы публикуем это специально.** Доверие важнее маркетинга.

> Дорожная карта по каждому проигрышу — в [docs/ru/BENCHMARKS.md](docs/ru/BENCHMARKS.md).

---

### 🔒 Коммерческая версия — LAVINA 1.0.0 Enterprise

**Гибридная серверная СУБД**, работающая в production с декабря 2026 года.
Обслуживает аналитическую платформу ГРЭТА: 20 796 прогнозов, 278 ledger-транзакций, ~240 RPS на чтение.

**В отличие от reference-ядра в этом репозитории, Enterprise-версия — это полноценный сервер:**

| Модуль | Что делает |
|---|---|
| **Гибридный HTAP** | OLTP + OLAP в одном движке, без ETL |
| **WAL + per-request fsync** | `execute_durable()` — RPO = 0 для финансовых операций |
| **Snapshot + checkpoint** | Восстановление за секунды, защита от потери строк |
| **Дисковое хранение** | Page-based storage, горячее/холодное с кэшем в RAM |
| **ACID через компенсирующие транзакции** | double-entry ledger, per-user мьютексы, фоновая сверка |
| **Репликация** | Потоковая через OpLog (WAL-стриминг) |
| **Бэкапы** | Полные + инкрементальные с gzip-компрессией |
| **Шифрование PII** | AES-GCM, персональные данные в отдельном модуле |
| **Лицензирование** | Offline-проверка Ed25519-подписью |
| **Rate limiting** | Token bucket per-IP и per-user |
| **BI-модуль** | Дашборды, тренды, когорты, воронки |
| **Analytics** | Встроенные агрегации и временные ряды |
| **SSE + WebSocket** | Real-time push и стриминг логов |

📧 [llc-kvantt@yandex.ru](mailto:llc-kvantt@yandex.ru) · 🌐 [www.квантъ.рф](https://www.квантъ.рф)


---|---|
| 💾 **WAL + fsync** | ACID-durability, power-fail safety |
| 💾 **Snapshot** | Мгновенное восстановление состояния |
| ⚡ **Гибрид RAM + диск** | Горячее в памяти, холодное на диске |
| 🔀 **Мульти-писатель (MVCC)** | Параллельная запись без блокировок |
| 📊 **HTAP** | OLTP + OLAP в одном движке |
| 🏢 **Полная поддержка 1С** | Склейка таблиц, типы данных 1С |
| 🔍 **FULLTEXT** | Морфология RU/EN, ранжирование BM25 |
| 🔌 **UDF + плагины** | Пользовательские функции, custom storage |

**Статус:** закрытая бета — по договору с KVANTT LLC.
📧 [cp@квантъ.рф](mailto:cp@квантъ.рф) · 🌐 [www.квантъ.рф](https://www.квантъ.рф)

---

### 🛡 Безопасность

| Проверка | Результат |
|---|---|
| `unsafe`-блоков в `src/` | **0** |
| C/C++ SQL-зависимостей | **0** (`rusqlite`, `duckdb`, `sqlx` отсутствуют) |
| Слинкованных C SQL-библиотек | **0** (только `libc`, `libm`, `libgcc_s`) |
| `-sys` crates | **0** (в Rust-коде) |

Проверить самому:

```bash
grep -rn "unsafe" src/                    # → пустой вывод
./prove_not_fork.sh                       # полный аудит
ldd target/release/lavina                 # → только libc/libm/libgcc_s
```

---

### 🚀 Быстрый старт

**Требования:** Rust 1.85+ ([rustup.rs](https://rustup.rs))

```bash
git clone https://github.com/puzanov-7/lavina-enterprise.git
cd lavinadb

cargo build --release
./target/release/lavina
```

**REPL:**

```sql
CREATE TABLE users (id INT PRIMARY KEY, name TEXT, age INT);
INSERT INTO users VALUES (1, 'Анна', 34), (2, 'Борис', 29);
SELECT name, age FROM users WHERE age > 30;
```

**Вывод:**

```
Table 'users' created
(1 rows)
INSERT 0 2
(1 rows)
Анна | 34
(1 rows)
```

**Примеры:**

```bash
cargo run --release --example basic    # таблица + INSERT + SELECT
cargo run --release --example crud     # UPDATE + DELETE + агрегаты
cargo run --release --example txn      # COMMIT + ROLLBACK
```

**Поддерживаемые типы данных:**

| Тип | Алиасы |
|---|---|
| Целые | `INT`, `INTEGER`, `BIGINT`, `SMALLINT` |
| Дробные | `FLOAT`, `REAL`, `DOUBLE`, `NUMERIC`, `DECIMAL` |
| Строки | `TEXT`, `VARCHAR`, `CHAR`, `STRING` |
| Логические | `BOOL`, `BOOLEAN` |
| NULL | `NULL` |

---

### 🐳 Docker

Готовый образ: **[ghcr.io/puzanov-7/lavina-enterprise](https://github.com/puzanov-7/lavina-enterprise/pkgs/container/lavina-enterprise)**

```bash
# Запустить REPL
docker run --rm -it ghcr.io/puzanov-7/lavina-enterprise:0.8.0

# Выполнить SQL из stdin
echo "SELECT 1;" | docker run --rm -i ghcr.io/puzanov-7/lavina-enterprise:0.8.0

# Собрать локально
docker build -t lavina:0.8.0 .
docker run --rm -it lavina:0.8.0
```

| Параметр | Значение |
|---|---|
| **Тег** | `0.8.0`, `latest` |
| **Размер** | 88.5 MB |
| **Базовый образ** | `rust:1-slim` → `debian:bookworm-slim` |
| **Пользователь** | `lavina` (UID 1000, non-root) |
| **Healthcheck** | `SELECT 1` каждые 30 с |

---

### 📊 Бенчмарки и тесты

Полный отчёт: [docs/REPORT.pdf](docs/REPORT.pdf)

**Документация тестов:** [tests/README.md](tests/README.md)

```bash
cd tests/bench

export LAVINA_BIN="$PWD/../../target/release/lavina"
export SQLITE_BIN="$(command -v sqlite3)"

# Все тесты (≈20 мин)
N=10000 REPEATS=3 LATENCY_QUERIES=1000 SUSTAINED_ROWS=150000 ./run_all.sh

# Или по отдельности
./bench_ttfq.sh      # time-to-first-query
./bench_bulk.sh      # массовая вставка
./bench_limits.sh    # матрица возможностей
./prove_not_fork.sh  # аудит «не форк»
```

**16 тестов · 18 скриптов · 20+ метрик** — все с водяным знаком
правообладателя и сравнивают с SQLite/Turso.

---

### 📁 Структура

```
lavinadb/
├── src/                    # 22 файла, ~12 000 строк
│   ├── lib.rs              # публичный API
│   ├── main.rs             # CLI + REPL
│   ├── database.rs         # Database, Session
│   ├── config.rs           # конфигурация
│   ├── error.rs            # LavinaError
│   ├── types.rs            # SharedStorage
│   ├── disk/
│   │   ├── btree_index.rs  # B-tree индексы
│   │   └── storage.rs      # Storage trait, MemoryStorage
│   ├── metadata/           # MetadataStore
│   └── sql/
│       ├── ast.rs          # Statement, Expr, Value
│       ├── tokens.rs       # TokenKind
│       ├── lexer.rs        # токенизация
│       ├── parser.rs       # recursive descent
│       ├── ddl.rs          # CREATE/DROP TABLE/INDEX
│       ├── executor.rs     # план выполнения
│       ├── functions.rs    # функции и агрегаты
│       ├── constraints.rs  # PK, UNIQUE, NOT NULL
│       ├── logic_3vl.rs    # 3VL (NULL-семантика)
│       └── prepared.rs     # prepared statements
├── docs/
│   ├── REPORT.pdf          # ⭐ отчёт об оценке
│   ├── ru/                 # документация (русский)
│   ├── en/                 # документация (английский)
│   └── images/             # логотип, скриншоты бенчмарков
├── examples/               # basic, crud, txn
├── tests/
│   ├── README.md           # документация тестов (RU + EN)
│   └── bench/              # 18 скриптов тестов
├── bench_*.sh              # скрипты бенчмарков (корень)
├── prove_not_fork.sh       # аудит «не форк»
├── LICENSE                 # проприетарная (EN + RU)
└── README.md               # этот файл
```

---

### 📜 Лицензия

**Проприетарная — только для ознакомления и оценки.**

```
Copyright (c) 2026 KVANTT LLC (ООО «КВАНТТ»)
ИНН 5024262519 · ОГРН 1265000044748
Author: Пузанов Андрей Анатольевич (Puzanov Andrey Anatolyevich)
```

Разрешено: читать, изучать, компилировать и запускать локально,
использовать в академических и исследовательских целях.

Запрещено: копировать, распространять, сублицензировать, продавать,
сдавать в аренду, модифицировать для распространения, коммерческое
использование, production-развёртывание, SaaS.

**Коммерческая лицензия:** [cp@квантъ.рф](mailto:cp@квантъ.рф)

---

### 📞 Контакты

| | |
|---|---|
| 🌐 **Сайт продукта** | [www.квантъ.рф](https://www.квантъ.рф) |
| 📧 **Электронная почта** | [cp@квантъ.рф](mailto:cp@квантъ.рф) |
| 🏢 **Собственник** | [квантъ.рф](https://квантъ.рф) · ООО «КВАНТТ» |
| 👤 **Автор** | Пузанов Андрей Анатольевич |
| 🐙 **GitHub** | [puzanov-7/lavina-enterprise](https://github.com/puzanov-7/lavina-enterprise) |

---

## 🇬🇧 English

### What is LAVINA

**LAVINA** is an embedded SQL engine written **from scratch in safe Rust**.

No C/C++ libraries. Zero `unsafe` blocks. ~12,000 lines of code across
22 files — the entire kernel: lexer, parser, executor, transactions,
B-tree indexes, three-valued logic.

**This is not a SQLite wrapper.** It is a genuine SQL engine implementation
you can read, audit, and compile yourself.

---

### 🟢 LAVINA is already running in production

| Project | Description | Link |
|---|---|---|
| **GRETA** | Financial market analytics platform in Python (Dash + Plotly). LAVINA is used as the server-side store: OHLCV, news, model metrics, forecasts | **[gsign.duckdns.org](https://gsign.duckdns.org/)** |

**GRETA** is an ensemble of 10 ML models for forecasting gold (XAU/USDT) and
bitcoin (BTC/USDT). The Python server talks to LAVINA over HTTP, storing all
analytics data and forecast results.

> This is not a demo stand — a working product with live exchange data,
> 200+ news sources, and a model health map.

GRETA source (public part): [github.com/puzanov-7/greta](https://github.com/puzanov-7/greta)

---

### Three modes (roadmap)

| Mode | Status | What it brings |
|---|---|---|
| **In-memory** | ✅ **This repository** | Maximum speed, instant start |
| **Hybrid RAM + disk** | 🔒 **Enterprise** | WAL + fsync, durability, snapshot |
| **HTAP** | 🔒 **Enterprise** | OLTP + OLAP in one engine |

### What's in this repository

This is a **reference implementation of the in-memory kernel** — a
"technical press release" so developers can:

- Study SQL engine architecture from scratch
- Independently verify benchmarks
- Confirm the honesty of the numbers

📄 **Full evaluation report:** [docs/REPORT.pdf](docs/REPORT.pdf)
— all 20 metrics, including those where LAVINA loses.

### Where LAVINA wins

| Metric | LAVINA | SQLite | Turso | Winner |
|---|---:|---:|---:|---|
| **Time-to-first-query** | **13 ms** | 14 ms | 24 ms | 🥇 LAVINA |
| **Cold start** | **12 ms** | 17 ms | 20 ms | 🥇 LAVINA |
| **8-worker concurrency** | **52,356 ops/s** | 47,169 | 20,790 | 🥇 LAVINA |
| **SELECT by primary key** | **67 ms** | 73 ms | 380 ms | 🥇 LAVINA |
| **Bulk INSERT CPU** | **10 ms** | <10 ms | 20 ms | 🥇 LAVINA |
| **Peak RSS (vs Turso)** | 7,572 KB | 5,384 KB | 31,960 KB | 🥈 −4.22× |
| **Sustained INSERT (vs Turso)** | 197,109 ops/s | 319,148 | 68,807 | 🥈 +2.86× |

---

### ⚡ Concurrency: more cores = better LAVINA

LAVINA's key advantage — **read scaling across cores**.
SQLite serializes reads through a global mutex; LAVINA uses
`DashMap` + per-table `RwLock`.

| Workers | LAVINA | SQLite | Turso | Advantage |
|---:|---:|---:|---:|---|
| **1** | **54,054 ops/s** | 46,082 | 21,459 | **+17%** vs SQLite |
| **4** | **70,422 ops/s** | 51,282 | 33,670 | **+37%** vs SQLite |
| **8** | **52,356 ops/s** | 47,169 | 20,790 | **+11%** vs SQLite |

> Peak at **4 workers** (70,422 ops/s): beyond that cache-line
> contention starts. Turso trails **2.5×** behind at 8 workers.

**Measured by:** `tests/bench/bench_mixed.sh`, point SELECT, 8 concurrent clients.

---

### 🛟 Crash recovery: rolling back an uncommitted transaction

| Engine | Committed | Visible after recovery | Recovery time | Verdict |
|---|---:|---:|---:|---|
| SQLite | 1000 | 1000 | **19 ms** | ✅ PASS |
| **LAVINA** | 1000 | **1000** | 61 ms | ✅ PASS |
| Turso | 1000 | 1000 | 89 ms | ✅ PASS |

**What is tested:** 1000 rows committed, then a partial COMMIT is
interrupted. After recovery all 1000 rows must be visible, uncommitted
ones must not.

> ⚠️ This is an **in-memory ROLLBACK**, not power-fail. Real durability
> (WAL + fsync) ships in the commercial version.

**Measured by:** Section 6 of the [PDF report](docs/REPORT.pdf).

---

### 🥶 Cold start: median of 5 runs

| Engine | Startup (median) | Deviation |
|---|---:|---:|
| **LAVINA** | **12 ms** | 🥇 best |
| SQLite | 17 ms | +42% |
| Turso | 20 ms | +67% |

**Why:** async-first architecture on Tokio, no extra initialization,
3.15 MB binary with `strip = "symbols"`.

> Cold start matters for CLI tools and embedded apps: the user should
> not wait for storage initialization.

**Measured by:** `tests/bench/bench_footprint.sh`, 5 empty-stdin runs.

---

### Where SQLite wins (honestly)

| Metric | LAVINA | SQLite | Gap |
|---|---:|---:|---:|
| INSERT single-row | 207 ms | 88 ms | 2.35× |
| UPDATE by PK | 124 ms | 63 ms | 1.97× |
| DELETE by PK | 98 ms | 58 ms | 1.69× |
| GROUP BY + ORDER BY | 30 ms | 14 ms | 2.14× |
| Inner hash join | 39 ms | 18 ms | 2.17× |
| Peak RSS (10k rows) | 7,572 KB | 5,384 KB | 1.41× |

**We publish this deliberately.** Trust beats marketing.

> Per-metric roadmap is in [docs/en/BENCHMARKS.md](docs/en/BENCHMARKS.md).

---

### 🔒 Enterprise version — LAVINA 1.0.0 Enterprise

**Hybrid server-side database**, in production since December 2026.
Powers the GRETA analytics platform: 20,796 predictions, 278 ledger transactions, ~240 RPS reads.

**Unlike the reference kernel in this repo, Enterprise is a full server:**

| Module | Purpose |
|---|---|
| **Hybrid HTAP** | OLTP + OLAP in one engine, no ETL |
| **WAL + per-request fsync** | `execute_durable()` — RPO = 0 for financial ops |
| **Snapshot + checkpoint** | Fast recovery, no lost rows |
| **Disk storage** | Page-based, hot/cold with RAM cache |
| **ACID via compensating txs** | double-entry ledger, per-user mutexes, background audit |
| **Replication** | Streaming via OpLog (WAL streaming) |
| **Backups** | Full + incremental with gzip |
| **PII encryption** | AES-GCM, isolated module |
| **Licensing** | Offline Ed25519-verified |
| **Rate limiting** | Token bucket per-IP / per-user |
| **BI module** | Dashboards, trends, cohorts, funnels |
| **Analytics** | Built-in aggregations and time series |
| **SSE + WebSocket** | Real-time push and log streaming |

📧 [llc-kvantt@yandex.ru](mailto:llc-kvantt@yandex.ru) · 🌐 [www.квантъ.рф](https://www.квантъ.рф)

---

---|---|
| 💾 **WAL + fsync** | ACID durability, power-fail safety |
| 💾 **Snapshot** | Instant state recovery |
| ⚡ **Hybrid RAM + disk** | Hot data in memory, cold on disk |
| 🔀 **Multi-writer (MVCC)** | Lock-free concurrent writes |
| 📊 **HTAP** | OLTP + OLAP in one engine |
| 🏢 **Full 1C support** | Table joins, 1C data types |
| 🔍 **FULLTEXT** | RU/EN morphology, BM25 ranking |
| 🔌 **UDF + plugins** | User functions, custom storage |

**Status:** closed beta — by agreement with KVANTT LLC.
📧 [cp@квантъ.рф](mailto:cp@квантъ.рф) · 🌐 [www.квантъ.рф](https://www.квантъ.рф)

---

### 🛡 Safety

| Check | Result |
|---|---|
| `unsafe` blocks in `src/` | **0** |
| C/C++ SQL dependencies | **0** (`rusqlite`, `duckdb`, `sqlx` absent) |
| Linked C SQL libraries | **0** (only `libc`, `libm`, `libgcc_s`) |
| `-sys` crates | **0** (in Rust code) |

Verify yourself:

```bash
grep -rn "unsafe" src/                    # → empty output
./prove_not_fork.sh                       # full audit
ldd target/release/lavina                 # → only libc/libm/libgcc_s
```

---

### 🚀 Quick start

**Requirements:** Rust 1.85+ ([rustup.rs](https://rustup.rs))

```bash
git clone https://github.com/puzanov-7/lavina-enterprise.git
cd lavinadb

cargo build --release
./target/release/lavina
```

**REPL:**

```sql
CREATE TABLE users (id INT PRIMARY KEY, name TEXT, age INT);
INSERT INTO users VALUES (1, 'Anna', 34), (2, 'Boris', 29);
SELECT name, age FROM users WHERE age > 30;
```

**Output:**

```
Table 'users' created
(1 rows)
INSERT 0 2
(1 rows)
Anna | 34
(1 rows)
```

**Examples:**

```bash
cargo run --release --example basic    # table + INSERT + SELECT
cargo run --release --example crud     # UPDATE + DELETE + aggregates
cargo run --release --example txn      # COMMIT + ROLLBACK
```

**Supported data types:**

| Type | Aliases |
|---|---|
| Integers | `INT`, `INTEGER`, `BIGINT`, `SMALLINT` |
| Floats | `FLOAT`, `REAL`, `DOUBLE`, `NUMERIC`, `DECIMAL` |
| Strings | `TEXT`, `VARCHAR`, `CHAR`, `STRING` |
| Booleans | `BOOL`, `BOOLEAN` |
| Null | `NULL` |

---

### 🐳 Docker

Prebuilt image: **[ghcr.io/puzanov-7/lavina-enterprise](https://github.com/puzanov-7/lavina-enterprise/pkgs/container/lavina-enterprise)**

```bash
# Start REPL
docker run --rm -it ghcr.io/puzanov-7/lavina-enterprise:0.8.0

# Execute SQL from stdin
echo "SELECT 1;" | docker run --rm -i ghcr.io/puzanov-7/lavina-enterprise:0.8.0

# Build locally
docker build -t lavina:0.8.0 .
docker run --rm -it lavina:0.8.0
```

| Parameter | Value |
|---|---|
| **Tags** | `0.8.0`, `latest` |
| **Size** | 88.5 MB |
| **Base** | `rust:1-slim` → `debian:bookworm-slim` |
| **User** | `lavina` (UID 1000, non-root) |
| **Healthcheck** | `SELECT 1` every 30 s |

---

### 📊 Benchmarks & tests

Full report: [docs/REPORT.pdf](docs/REPORT.pdf)

**Test documentation:** [tests/README.md](tests/README.md)

```bash
cd tests/bench

export LAVINA_BIN="$PWD/../../target/release/lavina"
export SQLITE_BIN="$(command -v sqlite3)"

# All tests (~20 min)
N=10000 REPEATS=3 LATENCY_QUERIES=1000 SUSTAINED_ROWS=150000 ./run_all.sh

# Or individually
./bench_ttfq.sh      # time-to-first-query
./bench_bulk.sh      # bulk insert
./bench_limits.sh    # feature matrix
./prove_not_fork.sh  # "not a fork" audit
```

**16 tests · 18 scripts · 20+ metrics** — all carrying the copyright
holder's watermark and comparing against SQLite/Turso.

---

### 📁 Structure

```
lavinadb/
├── src/                    # 22 files, ~12,000 lines
│   ├── lib.rs              # public API
│   ├── main.rs             # CLI + REPL
│   ├── database.rs         # Database, Session
│   ├── config.rs           # configuration
│   ├── error.rs            # LavinaError
│   ├── types.rs            # SharedStorage
│   ├── disk/
│   │   ├── btree_index.rs  # B-tree indexes
│   │   └── storage.rs      # Storage trait, MemoryStorage
│   ├── metadata/           # MetadataStore
│   └── sql/
│       ├── ast.rs          # Statement, Expr, Value
│       ├── tokens.rs       # TokenKind
│       ├── lexer.rs        # tokenization
│       ├── parser.rs       # recursive descent
│       ├── ddl.rs          # CREATE/DROP TABLE/INDEX
│       ├── executor.rs     # execution pipeline
│       ├── functions.rs    # functions and aggregates
│       ├── constraints.rs  # PK, UNIQUE, NOT NULL
│       ├── logic_3vl.rs    # 3VL (NULL semantics)
│       └── prepared.rs     # prepared statements
├── docs/
│   ├── REPORT.pdf          # ⭐ evaluation report
│   ├── ru/                 # documentation (Russian)
│   ├── en/                 # documentation (English)
│   └── images/             # logo, benchmark screenshots
├── examples/               # basic, crud, txn
├── tests/
│   ├── README.md           # test documentation (RU + EN)
│   └── bench/              # 18 test scripts
├── bench_*.sh              # benchmark scripts (root)
├── prove_not_fork.sh       # "not a fork" audit
├── LICENSE                 # proprietary (EN + RU)
└── README.md               # this file
```

---

### 📜 License

**Proprietary — evaluation only.**

```
Copyright (c) 2026 KVANTT LLC
INN 5024262519 · OGRN 1265000044748
Author: Puzanov Andrey Anatolyevich
```

You may read, study, compile and run locally, use in academic or research
settings. You may NOT copy, distribute, sublicense, sell, rent, modify for
distribution, use commercially, deploy in production, or offer as SaaS.

**Commercial licensing:** [cp@квантъ.рф](mailto:cp@квантъ.рф)

---

### 📞 Contacts

| | |
|---|---|
| 🌐 **Product website** | [www.квантъ.рф](https://www.квантъ.рф) |
| 📧 **Email** | [cp@квантъ.рф](mailto:cp@квантъ.рф) |
| 🏢 **Owner** | [квантъ.рф](https://квантъ.рф) · KVANTT LLC |
| 👤 **Author** | Puzanov Andrey Anatolyevich |
| 🐙 **GitHub** | [puzanov-7/lavina-enterprise](https://github.com/puzanov-7/lavina-enterprise) |

---

<div align="center">

© 2026 KVANTT LLC (ООО «КВАНТТ»)
ИНН 5024262519 · ОГРН 1265000044748

**LAVINA** — embedded SQL engine in safe Rust

</div>
