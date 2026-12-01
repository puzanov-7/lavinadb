# LAVINA Kernel Architecture

**Version:** 0.8.0 (Reference Implementation)  
**Watermark:** v0.0 @ 12.11.2026  
**Size:** 11,998 LOC · 22 files · 0 unsafe blocks

---

## Principles

| Principle | Implementation |
|---|---|
| **Safety** | 0 `unsafe` blocks in `src/`, 0 C dependencies |
| **Modularity** | 8 independent subsystems |
| **Readability** | One file = one responsibility |
| **Determinism** | No hidden global state |

---

## Structure

```
src/
├── lib.rs                    public API (58 lines)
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
    ├── lexer.rs              lexer (827)
    ├── parser.rs             recursive descent (2,146)
    ├── ddl.rs                CREATE/DROP (717)
    ├── executor.rs           execution pipeline (2,189)
    ├── functions.rs          functions and aggregates (801)
    ├── constraints.rs        PK, UNIQUE, NOT NULL (225)
    ├── logic_3vl.rs          3VL (401)
    └── prepared.rs           prepared statements (863)
```

**Dependency direction** — strictly downward:

```
sql → disk → types → error
metadata → sql::ast
database → all
```

---

## Layers

### 1. Lexer (`sql/lexer.rs`)

Tokenizes SQL into `TokenKind`. Supports:
- Literals (numbers, strings, NULL)
- Identifiers (quoted and unquoted)
- Operators (`=`, `<>`, `<`, `>`, `<=`, `>=`, `+`, `-`, `*`, `/`)
- Keywords (SELECT, INSERT, UPDATE, DELETE, CREATE, DROP)
- Parameters: `$1`, `:name`, `?`, `@name`

### 2. Parser (`sql/parser.rs`)

Recursive descent. Produces AST:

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

### 3. Three-valued logic (`sql/logic_3vl.rs`)

SQL NULL semantics via `propagates_null(op)` — single source of truth:

| A | B | A AND B | A OR B |
|---|---|---|---|
| TRUE | NULL | NULL | TRUE |
| FALSE | NULL | FALSE | NULL |
| NULL | NULL | NULL | NULL |

### 4. Executor (`sql/executor.rs`)

Execution pipeline:
- Fused aggregates (SUM/AVG/MIN/MAX/COUNT without materialization)
- Hash join (build side is fixed — roadmap)
- B-tree index fast-paths
- Limit/offset pushdown

### 5. Storage (`disk/storage.rs`)

```rust
#[async_trait]
pub trait Storage: Send + Sync {
    async fn get(&self, row_id: RowId) -> Result<Option<Row>>;
    async fn put(&self, row: Row) -> Result<RowId>;
    async fn delete(&self, row_id: RowId) -> Result<bool>;
    async fn scan(&self, table: u32) -> Result<Vec<Row>>;
}
```

Public implementation — `MemoryStorage` (in-memory only).

### 6. B-tree indexes (`disk/btree_index.rs`)

Key is a canonicalized `Value`. Preserves `Eq`/`Ord`/`Hash`:
- `Float(NaN) == Float(NaN)`
- `Float(0.0) == Float(-0.0)`
- Total ordering without precision loss

### 7. Transactions (`database.rs`)

Undo log + single-writer:
- `BEGIN` → snapshot
- `ROLLBACK` → undo log replay
- `COMMIT` → drop undo log

**MVP limitation:** concurrent writes serialize on a global lock.

### 8. Prepared statements (`sql/prepared.rs`)

Parameter binding via task-local:
- `$1`, `:name`, `?`, `@name`
- Prepared plan cache

---

## Architectural performance

### Concurrency

| Layer | Mechanism | What it gives |
|---|---|---|
| Tables | `DashMap<u32, Arc<Table>>` | Sharded locks, no global mutex |
| Rows | `RwLock<HashMap<...>>` per table | Parallel reads, serialized writes |
| Pages | `Option<Arc<PageFile>>` | Shared file access without copying |

**Result:** 8 workers → **52,356 ops/s** (SQLite: 47,169, Turso: 20,790).
Peak at 4 workers: **70,422 ops/s**.

### Transactions

Undo log + single-writer. `ROLLBACK` reverts uncommitted changes in
**61 ms** for 1000 rows (SQLite: 19 ms, Turso: 89 ms).

### Cold start

Async-first on Tokio, no dotenv/tracing at startup:
**12 ms** median (SQLite: 17, Turso: 20).

### Where the bottlenecks are

| Issue | Cause | Roadmap |
|---|---|---|
| Peak RSS 1.41× SQLite | `Vec<Value>` — heap per cell | Arena allocator |
| Single-row INSERT 2.35× | Per-row HashMap insert | Batched insert |
| GROUP BY 2.14× | Hash map without pre-allocation | Streaming aggregates |

---

## What's NOT in the MVP

| Capability | Status |
|---|---|
| WAL + fsync (disk) | 🔒 Commercial version |
| Snapshot (recovery) | 🔒 Commercial version |
| Multi-writer (MVCC) | 🔒 Commercial version |
| HTAP (OLAP + OLTP) | 🔒 Commercial version |
| FULLTEXT search | 🔒 Commercial version |
| 1C compatibility | 🔒 Commercial version |
| Cost-based query planner | Roadmap (public) |
| Arena allocator | Roadmap (public) |

**Commercial licensing:** cp@lavinadb.com

---

## Safety verification

```bash
# 0 unsafe blocks
grep -rn "unsafe" src/

# 0 C SQL dependencies
grep -E "rusqlite|duckdb|sqlx|postgres|mysql" Cargo.lock

# 0 linked C SQL
ldd target/release/lavina

# Full audit
./prove_not_fork.sh
```

---

**© 2026 KVANTT LLC · kvantt.ru · www.lavinadb.com**
