# LAVINA Roadmap

**Current version:** 0.8.0 (MVP, in-memory only)  
**Commercial version:** closed beta

---

## Done (in this repository)

| Module | What's implemented |
|---|---|
| ✅ **Lexer** | SQL tokenization, `$1`/`:name`/`?`/`@name` parameters |
| ✅ **Parser** | Recursive descent, AST for DML and DDL |
| ✅ **Executor** | SELECT/INSERT/UPDATE/DELETE, JOIN, GROUP BY, ORDER BY |
| ✅ **Conditions** | WHERE, HAVING, AND/OR/NOT |
| ✅ **Aggregates** | COUNT, SUM, AVG, MIN, MAX |
| ✅ **Functions** | String, numeric, date |
| ✅ **Three-valued logic** | SQL NULL semantics |
| ✅ **Constraints** | PRIMARY KEY, UNIQUE, NOT NULL |
| ✅ **B-tree indexes** | Single and composite |
| ✅ **Transactions** | BEGIN/COMMIT/ROLLBACK (single-writer) |
| ✅ **Prepared statements** | Parameterized queries |
| ✅ **Storage** | In-memory (`MemoryStorage`) |

---

## Public roadmap

Work community/team does on the open part:

| Priority | Task | Expected effect |
|---|---|---|
| 🔴 High | Arena allocator | Peak RSS −30% |
| 🔴 High | Batched insert | INSERT single-row 2× faster |
| 🟡 Medium | Streaming aggregates | GROUP BY 2× faster |
| 🟡 Medium | Cost-based query planner | JOIN 2× faster |
| 🟢 Low | Prepared plan cache v2 | Fewer recompilations |
| 🟢 Low | Physical plan visualization | Query debugging |

---

## 🔒 Commercial version (closed beta)

Modules available **only under commercial license**:

### 💾 Storage and durability

| Module | What it brings |
|---|---|
| **WAL (Write-Ahead Log)** | Atomic writes, fsync |
| **Snapshot** | Instant state recovery |
| **Page files** | On-disk pages with cache |
| **Hybrid RAM + disk** | Hot data in memory, cold on disk |
| **Power-fail safety** | Durability after kill -9 |
| **Checkpoint** | Periodic persistence |

### ⚡ Concurrency

| Module | What it brings |
|---|---|
| **MVCC** | Multi-Version Concurrency Control |
| **Multi-writer** | Lock-free concurrent writes |
| **Snapshot isolation** | Transaction isolation |
| **Serializable** | Serializable isolation level |
| **Reader-writer separation** | Reads don't block writes |

### 📊 HTAP

| Module | What it brings |
|---|---|
| **HTAP engine** | OLTP + OLAP in one |
| **Columnar indexes** | Fast analytics |
| **Vectorized executor** | SIMD processing |
| **Streaming aggregates** | No materialization |
| **Parallel scan** | Multi-core analytics |

### 🏢 1C support

| Module | What it brings |
|---|---|
| **1C:Enterprise compatibility** | Full 1C DB support |
| **1C data types** | References, composite types |
| **Table joins** | JOIN optimization for 1C schemas |
| **1C indexes** | Platform index support |
| **1C transactions** | Compatible semantics |

### 🔍 Full-text search

| Module | What it brings |
|---|---|
| **FULLTEXT indexes** | Inverted index |
| **RU/EN morphology** | Stemming, lemmatization |
| **BM25 ranking** | Relevance scoring |
| **Phrase search** | Phrase matching |
| **Fuzzy search** | Approximate matching |

### 🔌 Extensibility

| Module | What it brings |
|---|---|
| **UDF** | User-defined functions (Rust, WASM) |
| **Plugins** | Custom storage, custom indexes |
| **Scripting layer** | Logic without rebuild |
| **Extension API** | Stable ABI |

---

## How to get access

| | |
|---|---|
| 📧 **Email** | [cp@lavinadb.com](mailto:cp@lavinadb.com) |
| 🌐 **Website** | [www.lavinadb.com](https://www.lavinadb.com) |
| 🏢 **Owner** | [квантъ.рф](https://квантъ.рф) |

**Status:** closed beta. Commercial license by individual agreement.

---

**© 2026 KVANTT LLC · kvantt.ru · www.lavinadb.com**
