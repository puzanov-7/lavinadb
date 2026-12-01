<div align="center">

<img src="docs/images/logo-256.png" alt="LAVINA" width="140" />

# LAVINA

### Первая встраиваемая SQL-СУБД на 100% безопасном Rust
### без C-зависимостей и unsafe-блоков

**The first embedded SQL database written entirely in safe Rust — zero C dependencies, zero unsafe blocks.**

[![Rust](https://img.shields.io/badge/Rust-1.75%2B-000000?logo=rust&logoColor=white)](https://www.rust-lang.org)
[![unsafe: 0](https://img.shields.io/badge/unsafe-0-brightgreen)](#-%D0%B1%D0%B5%D0%B7%D0%BE%D0%BF%D0%B0%D1%81%D0%BD%D0%BE%D1%81%D1%82%D1%8C)
[![C deps: 0](https://img.shields.io/badge/C_dependencies-0-brightgreen)](#-безопасность)
[![LOC](https://img.shields.io/badge/LOC-11_998-blue)]()
[![License](https://img.shields.io/badge/License-Proprietary-red)](LICENSE)

[🌐 www.lavinadb.com](https://www.lavinadb.com) ·
[🏢 Собственник: квантъ.рф](https://квантъ.рф) ·
[📄 Отчёт об оценке (PDF)](docs/REPORT.pdf) ·
[🇬🇧 English](README.en.md)

</div>

---

## 🇷🇺 Русский

### Что такое LAVINA

**LAVINA** — встраиваемый SQL-движок, написанный **с нуля на безопасном Rust**.

Никаких C/C++ библиотек. Ноль `unsafe`-блоков. 11 998 строк кода
в 22 файлах — всё ядро: лексер, парсер, исполнитель, транзакции,
B-tree индексы, трёхзначная логика.

**Это не обёртка над SQLite.** Это собственная реализация SQL-движка,
которую можно прочитать, проверить и скомпилировать.

### Три режима (дорожная карта)

| Режим | Статус | Что даёт |
|---|---|---|
| **In-memory** | ✅ **В этом репозитории** | Максимальная скорость, мгновенный старт |
| **Гибрид RAM + диск** | 🔒 **Коммерческая (beta)** | WAL + fsync, durability, snapshot |
| **HTAP** | 🔒 **Коммерческая (beta)** | OLTP + OLAP в одном движке |

### Что в этом репозитории

Это **референсная реализация in-memory ядра** — «технический
пресс-релиз», чтобы разработчики могли:

- Изучить архитектуру SQL-движка с нуля
- Проверить бенчмарки независимо
- Убедиться в честности цифр

📄 **Полный отчёт об оценке:** [docs/REPORT.pdf](docs/REPORT.pdf)
— все 20 метрик, включая те, где LAVINA проигрывает.

### Где LAVINA сильна

| Метрика | LAVINA | SQLite | Turso |
|---|---:|---:|---:|
| **Time-to-first-query** | **13 ms** | 14 ms | 24 ms |
| **8-worker concurrency** | **52 356 ops/s** | 47 169 | 20 790 |
| **Peak RSS (vs Turso)** | **4.22× меньше** | — | — |
| **Sustained INSERT (vs Turso)** | **2.86× выше** | 319 148 | 68 807 |
| **Cold start** | **12 ms** | 17 ms | 20 ms |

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

### 🔒 Коммерческая версия (beta)

In-memory ядро — это только начало. Полный продукт включает:

| Модуль | Что даёт |
|---|---|
| 💾 **WAL + fsync** | ACID-durability, power-fail safety |
| 💾 **Snapshot** | Мгновенное восстановление состояния |
| ⚡ **Гибрид RAM + диск** | Горячее в памяти, холодное на диске |
| 🔀 **Мульти-писатель (MVCC)** | Параллельная запись без блокировок |
| 📊 **HTAP** | OLTP + OLAP в одном движке |
| 🏢 **Полная поддержка 1С** | Склейка таблиц, типы данных 1С |
| 🔍 **FULLTEXT** | Морфология RU/EN, ранжирование BM25 |
| 🔌 **UDF + плагины** | Пользовательские функции, custom storage |

**Статус:** закрытая бета — по договору с KVANTT LLC.
📧 [cp@lavinadb.com](mailto:cp@lavinadb.com) · 🌐 [www.lavinadb.com](https://www.lavinadb.com)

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

### 🚀 Быстрый старт

```bash
git clone https://github.com/KVANTT/lavinadb.git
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

### 📊 Бенчмарки

Полный отчёт: [docs/REPORT.pdf](docs/REPORT.pdf)

Воспроизвести:

```bash
N=10000 REPEATS=3 LATENCY_QUERIES=1000 SUSTAINED_ROWS=150000 ./run_all.sh
```

### 📁 Структура

```
lavinadb/
├── src/                    # 22 файла, 11 998 строк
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
├── examples/               # примеры использования
├── bench_*.sh              # скрипты бенчмарков
├── prove_not_fork.sh       # аудит «не форк»
├── LICENSE                 # проприетарная (EN + RU)
└── README.md               # этот файл
```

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

**Коммерческая лицензия:** [cp@lavinadb.com](mailto:cp@lavinadb.com)

### 📞 Контакты

| | |
|---|---|
| 🌐 **Сайт продукта** | [www.lavinadb.com](https://www.lavinadb.com) |
| 📧 **Электронная почта** | [cp@lavinadb.com](mailto:cp@lavinadb.com) |
| 🏢 **Собственник** | [квантъ.рф](https://квантъ.рф) · ООО «КВАНТТ» |
| 👤 **Автор** | Пузанов Андрей Анатольевич |

---

## 🇬🇧 English

### What is LAVINA

**LAVINA** is an embedded SQL engine written **from scratch in safe Rust**.

No C/C++ libraries. Zero `unsafe` blocks. 11,998 lines of code across
22 files — the entire kernel: lexer, parser, executor, transactions,
B-tree indexes, three-valued logic.

**This is not a SQLite wrapper.** It is a genuine SQL engine implementation
you can read, audit, and compile yourself.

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

| Metric | LAVINA | SQLite | Turso |
|---|---:|---:|---:|
| **Time-to-first-query** | **13 ms** | 14 ms | 24 ms |
| **8-worker concurrency** | **52,356 ops/s** | 47,169 | 20,790 |
| **Peak RSS (vs Turso)** | **4.22× lower** | — | — |
| **Sustained INSERT (vs Turso)** | **2.86× higher** | 319,148 | 68,807 |
| **Cold start** | **12 ms** | 17 ms | 20 ms |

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

### 🚀 Quick start

```bash
git clone https://github.com/KVANTT/lavinadb.git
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

### 📊 Benchmarks

Full report: [docs/REPORT.pdf](docs/REPORT.pdf)

Reproduce:

```bash
N=10000 REPEATS=3 LATENCY_QUERIES=1000 SUSTAINED_ROWS=150000 ./run_all.sh
```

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

### 📞 Contacts

| | |
|---|---|
| 🌐 **Product website** | [www.lavinadb.com](https://www.lavinadb.com) |
| 📧 **Email** | [cp@lavinadb.com](mailto:cp@lavinadb.com) |
| 🏢 **Owner** | [квантъ.рф](https://квантъ.рф) · KVANTT LLC |
| 👤 **Author** | Puzanov Andrey Anatolyevich |

---

<div align="center">

© 2026 KVANTT LLC (ООО «КВАНТТ»)
ИНН 5024262519 · ОГРН 1265000044748

**LAVINA** — embedded SQL engine in safe Rust

</div>
