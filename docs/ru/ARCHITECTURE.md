# Архитектура ядра LAVINA

**Версия:** 0.8.0 (Reference Implementation)  
**Watermark:** v0.0 @ 12.11.2026  
**Объём:** 11 998 строк · 22 файла · 0 unsafe-блоков

---

## Принципы

| Принцип | Реализация |
|---|---|
| **Безопасность** | 0 `unsafe`-блоков в `src/`, 0 C-зависимостей |
| **Модульность** | 8 независимых подсистем |
| **Читаемость** | Один файл = одна ответственность |
| **Детерминизм** | Нет скрытых глобальных состояний |

---

## Структура

```
src/
├── lib.rs                    публичный API (58 строк)
├── main.rs                   CLI + REPL (328)
├── config.rs                 LavinaConfig (235)
├── database.rs               Database, Session (435)
├── error.rs                  LavinaError (227)
├── types.rs                  SharedStorage, Metadata (94)
│
├── disk/
│   ├── mod.rs                (34)
│   ├── storage.rs            Storage trait, MemoryStorage (621)
│   └── btree_index.rs        Index, IndexManager, BTree (559)
│
├── metadata/
│   ├── mod.rs                (54)
│   └── store.rs              MetadataStore (155)
│
└── sql/
    ├── mod.rs                (64)
    ├── ast.rs                Statement, Expr, Value (656)
    ├── tokens.rs             TokenKind (309)
    ├── lexer.rs              лексер (827)
    ├── parser.rs             recursive descent (2 146)
    ├── ddl.rs                CREATE/DROP (717)
    ├── executor.rs           план выполнения (2 189)
    ├── functions.rs          функции и агрегаты (801)
    ├── constraints.rs        PK, UNIQUE, NOT NULL (225)
    ├── logic_3vl.rs          3VL (401)
    └── prepared.rs           prepared statements (863)
```

**Направление зависимостей** — строго вниз:

```
sql → disk → types → error
metadata → sql::ast
database → всё
```

---

## Слои

### 1. Лексер (`sql/lexer.rs`)

Токенизация SQL в `TokenKind`. Поддерживает:
- Литералы (числа, строки, NULL)
- Идентификаторы (в кавычках и без)
- Операторы (`=`, `<>`, `<`, `>`, `<=`, `>=`, `+`, `-`, `*`, `/`)
- Ключевые слова (SELECT, INSERT, UPDATE, DELETE, CREATE, DROP)
- Параметры: `$1`, `:name`, `?`, `@name`

### 2. Парсер (`sql/parser.rs`)

Recursive-descent. Результат — AST:

```rust
pub enum Statement {
    Select(SelectStmt),
    Insert(InsertStmt),
    Update(UpdateStmt),
    Delete(DeleteStmt),
    CreateTable(CreateTableStmt),
    DropTable { name: String, if_exists: bool },
    CreateIndex(CreateIndexStmt),
    DropIndex { name: String, if_exists: bool },
}
```

### 3. Трёхзначная логика (`sql/logic_3vl.rs`)

Семантика SQL NULL через `propagates_null(op)` — единая точка правды:

| A | B | A AND B | A OR B |
|---|---|---|---|
| TRUE | NULL | NULL | TRUE |
| FALSE | NULL | FALSE | NULL |
| NULL | NULL | NULL | NULL |

### 4. Исполнитель (`sql/executor.rs`)

Конвейер выполнения:
- Fused aggregates (SUM/AVG/MIN/MAX/COUNT без материализации)
- Hash join (build side фиксирован — roadmap)
- B-tree index fast-paths
- Limit/offset pushdown

### 5. Хранилище (`disk/storage.rs`)

```rust
#[async_trait]
pub trait Storage: Send + Sync {
    async fn get(&self, row_id: RowId) -> Result<Option<Row>>;
    async fn put(&self, row: Row) -> Result<RowId>;
    async fn delete(&self, row_id: RowId) -> Result<bool>;
    async fn scan(&self, table: u32) -> Result<Vec<Row>>;
}
```

Публичная реализация — `MemoryStorage` (in-memory только).

### 6. B-tree индексы (`disk/btree_index.rs`)

Ключ — канонизированный `Value`. Обеспечивает `Eq`/`Ord`/`Hash`:
- `Float(NaN) == Float(NaN)`
- `Float(0.0) == Float(-0.0)`
- Total ordering без потери точности

### 7. Транзакции (`database.rs`)

Undo log + single-writer:
- `BEGIN` → snapshot
- `ROLLBACK` → откат по undo log
- `COMMIT` → сброс undo log

**Ограничение MVP:** конкурентная запись сериализуется глобальной блокировкой.

### 8. Prepared statements (`sql/prepared.rs`)

Биндинг параметров через task-local:
- `$1`, `:name`, `?`, `@name`
- Кэш подготовленных планов

---

## Производительность архитектуры

### Конкурентность

| Слой | Механизм | Что даёт |
|---|---|---|
| Таблицы | `DashMap<u32, Arc<Table>>` | Sharded-блокировки, нет глобального мьютекса |
| Строки | `RwLock<HashMap<...>>` на таблицу | Параллельное чтение, сериализованная запись |
| Страницы | `Option<Arc<PageFile>>` | Общий доступ к файлу без копирования |

**Результат:** 8 воркеров → **52 356 ops/s** (SQLite: 47 169, Turso: 20 790).
Пик — 4 воркера: **70 422 ops/s**.

### Транзакции

Undo log + single-writer. `ROLLBACK` откатывает незафиксированные
изменения за **61 ms** при 1000 строках (SQLite: 19 ms, Turso: 89 ms).

### Cold start

Async-first на Tokio, без dotenv/tracing при старте:
**12 ms** медиана (SQLite: 17, Turso: 20).

### Где узкие места

| Проблема | Причина | Roadmap |
|---|---|---|
| Peak RSS 1.41× SQLite | `Vec<Value>` — heap на ячейку | Arena allocator |
| Single-row INSERT 2.35× | Per-row HashMap insert | Batched insert |
| GROUP BY 2.14× | Hash map без pre-allocation | Streaming aggregates |

---

## Что НЕ входит в MVP

| Возможность | Статус |
|---|---|
| WAL + fsync (диск) | 🔒 Коммерческая версия |
| Snapshot (восстановление) | 🔒 Коммерческая версия |
| Мульти-писатель (MVCC) | 🔒 Коммерческая версия |
| HTAP (OLAP + OLTP) | 🔒 Коммерческая версия |
| FULLTEXT-поиск | 🔒 Коммерческая версия |
| 1С-совместимость | 🔒 Коммерческая версия |
| Планировщик на основе стоимости | Roadmap (публично) |
| Arena allocator | Roadmap (публично) |

**Коммерческая лицензия:** cp@lavinadb.com

---

## Проверка безопасности

```bash
# 0 unsafe-блоков
grep -rn "unsafe" src/

# 0 C SQL-зависимостей
grep -E "rusqlite|duckdb|sqlx|postgres|mysql" Cargo.lock

# 0 слинкованных C SQL
ldd target/release/lavina

# Полный аудит
./prove_not_fork.sh
```

---

**© 2026 KVANTT LLC · квантъ.рф · www.lavinadb.com**
