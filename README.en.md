<div align="center">

<img src="docs/images/logo-256.png" alt="LAVINA" width="120" />

# LAVINA

### The first embedded SQL database written entirely in safe Rust
### with zero C dependencies and zero unsafe blocks

[![Rust](https://img.shields.io/badge/Rust-1.75%2B-000000?logo=rust&logoColor=white)](https://www.rust-lang.org)
[![unsafe: 0](https://img.shields.io/badge/unsafe-0-brightgreen)](#-safety)
[![C deps: 0](https://img.shields.io/badge/C_dependencies-0-brightgreen)](#-safety)
[![LOC](https://img.shields.io/badge/LOC-12_000-blue)]()
[![License](https://img.shields.io/badge/License-Proprietary-red)](LICENSE)
[![Docker](https://img.shields.io/badge/ghcr.io-lavinadb-2496ED?logo=docker&logoColor=white)](https://github.com/puzanov-7/lavinadb/pkgs/container/lavinadb)

[🌐 www.lavinadb.com](https://www.lavinadb.com) ·
[🏢 Owner: квантъ.рф](https://квантъ.рф) ·
[📄 Evaluation report (PDF)](docs/REPORT.pdf) ·
[🇷🇺 Русский](README.md)

</div>

---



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
| **Hybrid RAM + disk** | 🔒 **Commercial (beta)** | WAL + fsync, durability, snapshot |
| **HTAP** | 🔒 **Commercial (beta)** | OLTP + OLAP in one engine |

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

### 🔒 Commercial version (beta)

The in-memory kernel is only the beginning. The full product includes:

| Module | What it brings |
|---|---|
| 💾 **WAL + fsync** | ACID durability, power-fail safety |
| 💾 **Snapshot** | Instant state recovery |
| ⚡ **Hybrid RAM + disk** | Hot data in memory, cold on disk |
| 🔀 **Multi-writer (MVCC)** | Lock-free concurrent writes |
| 📊 **HTAP** | OLTP + OLAP in one engine |
| 🏢 **Full 1C support** | Table joins, 1C data types |
| 🔍 **FULLTEXT** | RU/EN morphology, BM25 ranking |
| 🔌 **UDF + plugins** | User functions, custom storage |

**Status:** closed beta — by agreement with KVANTT LLC.
📧 [cp@lavinadb.com](mailto:cp@lavinadb.com) · 🌐 [www.lavinadb.com](https://www.lavinadb.com)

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

**Requirements:** Rust 1.75+ ([rustup.rs](https://rustup.rs))

```bash
git clone https://github.com/puzanov-7/lavinadb.git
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

Prebuilt image: **[ghcr.io/puzanov-7/lavinadb](https://github.com/puzanov-7/lavinadb/pkgs/container/lavinadb)**

```bash
# Start REPL
docker run --rm -it ghcr.io/puzanov-7/lavinadb:0.8.0

# Execute SQL from stdin
echo "SELECT 1;" | docker run --rm -i ghcr.io/puzanov-7/lavinadb:0.8.0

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

**Commercial licensing:** [cp@lavinadb.com](mailto:cp@lavinadb.com)

---

### 📞 Contacts

| | |
|---|---|
| 🌐 **Product website** | [www.lavinadb.com](https://www.lavinadb.com) |
| 📧 **Email** | [cp@lavinadb.com](mailto:cp@lavinadb.com) |
| 🏢 **Owner** | [квантъ.рф](https://квантъ.рф) · KVANTT LLC |
| 👤 **Author** | Puzanov Andrey Anatolyevich |
| 🐙 **GitHub** | [puzanov-7/lavinadb](https://github.com/puzanov-7/lavinadb) |

---

<div align="center">

© 2026 KVANTT LLC (ООО «КВАНТТ»)
ИНН 5024262519 · ОГРН 1265000044748

**LAVINA** — embedded SQL engine in safe Rust

</div>

---

<div align="center">

© 2026 KVANTT LLC
INN 5024262519 · OGRN 1265000044748

**LAVINA** — embedded SQL engine in safe Rust

</div>
