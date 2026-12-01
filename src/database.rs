use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::Arc;

use tracing::info;

use crate::config::LavinaConfig;
use crate::disk::btree_index::IndexManager;
use crate::disk::MemoryStorage;
use crate::error::{LavinaError, Result};
use crate::metadata::MemoryMetadataStore;
use crate::sql::ast::{BeginStmt, CommitStmt, IsolationLevel, RollbackStmt, Statement, Value};
use crate::sql::executor::with_current_params;
use crate::sql::prepared::substitute_statement_public;
use crate::sql::{Executor, Parser, ResultSet, Row};
use crate::types::{shared_metadata, shared_storage, SharedMetadata, SharedStorage};

#[derive(Debug, Clone, Default)]
pub struct DatabaseStats {
    pub changes: i64,
    pub last_insert_rowid: i64,
    pub is_healthy: bool,
    pub is_in_memory: bool,
}

pub type DbStats = DatabaseStats;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OpenMode {
    InMemory,
}

#[inline]
pub(crate) fn parse_affected(result: &[Row]) -> (i64, i64) {
    if result.is_empty() {
        return (0, -1);
    }

    if result.len() == 1 && result[0].len() == 1 {
        if let Value::String(s) = &result[0][0] {
            if let Some(rest) = s.trim().strip_prefix("INSERT 0 ") {
                if let Ok(n) = rest.trim().parse::<i64>() {
                    return (n, -1);
                }
            }
            if let Some(rest) = s.trim().strip_prefix("UPDATE ") {
                if let Ok(n) = rest.trim().parse::<i64>() {
                    return (n, -1);
                }
            }
            if let Some(rest) = s.trim().strip_prefix("DELETE ") {
                if let Ok(n) = rest.trim().parse::<i64>() {
                    return (n, -1);
                }
            }
        }
    }

    let last_id = match result[result.len() - 1].first() {
        Some(Value::Integer(i)) => *i,
        _ => -1,
    };

    (result.len() as i64, last_id)
}

pub struct Database {
    storage: SharedStorage,
    metadata: SharedMetadata,
    executor: Arc<Executor>,
    is_in_memory: bool,
    shutdown_flag: Arc<AtomicBool>,
    is_healthy_flag: Arc<AtomicBool>,
    changes: Arc<AtomicI64>,
    last_insert_rowid: Arc<AtomicI64>,
}

impl Database {
    pub async fn open_in_memory() -> Result<Self> {
        let cfg = LavinaConfig::from_env();
        cfg.validate().map_err(LavinaError::Config)?;

        let storage: SharedStorage = shared_storage(MemoryStorage::new());
        let metadata: SharedMetadata = shared_metadata(MemoryMetadataStore::new());
        let index_manager = IndexManager::new();

        let executor = Arc::new(Executor::new(
            storage.clone(),
            metadata.clone(),
            index_manager,
        ));

        info!("Database opened (in-memory)");

        Ok(Self {
            storage,
            metadata,
            executor,
            is_in_memory: true,
            shutdown_flag: Arc::new(AtomicBool::new(false)),
            is_healthy_flag: Arc::new(AtomicBool::new(true)),
            changes: Arc::new(AtomicI64::new(0)),
            last_insert_rowid: Arc::new(AtomicI64::new(0)),
        })
    }

    pub fn storage(&self) -> &SharedStorage {
        &self.storage
    }

    pub fn metadata(&self) -> &SharedMetadata {
        &self.metadata
    }

    pub fn executor(&self) -> &Arc<Executor> {
        &self.executor
    }

    pub fn is_in_memory(&self) -> bool {
        self.is_in_memory
    }

    pub fn changes(&self) -> i64 {
        self.changes.load(Ordering::Acquire)
    }

    pub fn last_insert_rowid(&self) -> i64 {
        self.last_insert_rowid.load(Ordering::Acquire)
    }

    pub fn session(&self) -> Session {
        Session::new(
            Arc::new(self.executor.new_session()),
            self.changes.clone(),
            self.last_insert_rowid.clone(),
        )
    }

    pub async fn execute(&self, sql: &str) -> Result<ResultSet> {
        let mut parser = Parser::new(sql);
        let stmt = parser.parse_statement().map_err(LavinaError::Parse)?;
        let result = self.executor.execute(&stmt).await?;
        self.update_counters(&result);
        Ok(result)
    }

    pub async fn execute_statement(&self, stmt: &Statement) -> Result<ResultSet> {
        let result = self.executor.execute(stmt).await?;
        self.update_counters(&result);
        Ok(result)
    }

    pub async fn query(&self, sql: &str) -> Result<ResultSet> {
        self.execute(sql).await
    }

    pub async fn execute_multi(&self, sql: &str) -> Result<Vec<ResultSet>> {
        let mut parser = Parser::new(sql);
        let stmts = parser.parse_statements().map_err(LavinaError::Parse)?;
        let mut results = Vec::with_capacity(stmts.len());
        for stmt in stmts {
            let result = self.executor.execute(&stmt).await?;
            self.update_counters(&result);
            results.push(result);
        }
        Ok(results)
    }

    pub async fn query_with_params(&self, sql: &str, params: &[Value]) -> Result<ResultSet> {
        let mut parser = Parser::new(sql);
        let mut stmt = parser.parse_statement().map_err(LavinaError::Parse)?;
        substitute_statement_public(&mut stmt);
        let result = with_current_params(params.to_vec(), self.executor.execute(&stmt)).await?;
        self.update_counters(&result);
        Ok(result)
    }

    pub async fn prepare(&self, name: &str, sql: &str) -> Result<()> {
        self.executor
            .prepared_manager()
            .prepare_with_name_sql(name, sql, &[])
            .await
            .map_err(LavinaError::Prepared)?;
        Ok(())
    }

    pub async fn execute_prepared(&self, name: &str, params: &[Value]) -> Result<ResultSet> {
        self.executor
            .prepared_manager()
            .execute_prepared(self.executor.as_ref(), name, params)
            .await
    }

    pub async fn deallocate(&self, name: &str) -> Result<()> {
        self.executor
            .prepared_manager()
            .deallocate(name)
            .await
            .map_err(LavinaError::Prepared)?;
        Ok(())
    }

    pub async fn stats(&self) -> DatabaseStats {
        DatabaseStats {
            changes: self.changes(),
            last_insert_rowid: self.last_insert_rowid(),
            is_healthy: self.is_healthy().await,
            is_in_memory: self.is_in_memory,
        }
    }

    pub async fn is_healthy(&self) -> bool {
        self.is_healthy_flag.load(Ordering::Acquire)
    }

    pub async fn shutdown(&self) -> Result<()> {
        if self.shutdown_flag.swap(true, Ordering::AcqRel) {
            return Ok(());
        }

        self.is_healthy_flag.store(false, Ordering::Release);
        info!("Database shutdown complete");
        Ok(())
    }

    fn update_counters(&self, result: &ResultSet) {
        let (changes, last_id) = parse_affected(result);
        self.changes.store(changes, Ordering::Release);
        if last_id >= 0 {
            self.last_insert_rowid.store(last_id, Ordering::Release);
        }
    }
}

impl std::fmt::Debug for Database {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Database")
            .field("is_in_memory", &self.is_in_memory)
            .field("healthy", &self.is_healthy_flag.load(Ordering::Relaxed))
            .field("changes", &self.changes.load(Ordering::Relaxed))
            .field("last_insert_rowid", &self.last_insert_rowid.load(Ordering::Relaxed))
            .finish()
    }
}

impl Drop for Database {
    fn drop(&mut self) {
        self.shutdown_flag.store(true, Ordering::Release);
        self.is_healthy_flag.store(false, Ordering::Release);
    }
}

pub struct Session {
    executor: Arc<Executor>,
    changes: Arc<AtomicI64>,
    last_insert_rowid: Arc<AtomicI64>,
    closed: bool,
}

impl Session {
    fn new(
        executor: Arc<Executor>,
        changes: Arc<AtomicI64>,
        last_insert_rowid: Arc<AtomicI64>,
    ) -> Self {
        Self {
            executor,
            changes,
            last_insert_rowid,
            closed: false,
        }
    }

    pub fn executor(&self) -> &Arc<Executor> {
        &self.executor
    }

    pub async fn begin(&self) -> Result<()> {
        self.executor
            .execute(&Statement::Begin(BeginStmt {
                isolation_level: IsolationLevel::ReadCommitted,
                read_only: false,
                deferrable: false,
            }))
            .await?;
        Ok(())
    }

    pub async fn begin_with_isolation(&self, level: IsolationLevel) -> Result<()> {
        self.executor
            .execute(&Statement::Begin(BeginStmt {
                isolation_level: level,
                read_only: false,
                deferrable: false,
            }))
            .await?;
        Ok(())
    }

    pub async fn begin_read_only(&self, level: IsolationLevel) -> Result<()> {
        self.executor
            .execute(&Statement::Begin(BeginStmt {
                isolation_level: level,
                read_only: true,
                deferrable: false,
            }))
            .await?;
        Ok(())
    }

    pub async fn commit(&self) -> Result<()> {
        self.executor
            .execute(&Statement::Commit(CommitStmt { chain: false }))
            .await?;
        Ok(())
    }

    pub async fn rollback(&self) -> Result<()> {
        self.executor
            .execute(&Statement::Rollback(RollbackStmt { chain: false }))
            .await?;
        Ok(())
    }

    pub async fn execute(&self, sql: &str) -> Result<ResultSet> {
        let mut parser = Parser::new(sql);
        let stmt = parser.parse_statement().map_err(LavinaError::Parse)?;
        let result = self.executor.execute(&stmt).await?;
        self.update_counters(&result);
        Ok(result)
    }

    pub async fn execute_statement(&self, stmt: &Statement) -> Result<ResultSet> {
        let result = self.executor.execute(stmt).await?;
        self.update_counters(&result);
        Ok(result)
    }

    pub async fn query(&self, sql: &str) -> Result<ResultSet> {
        self.execute(sql).await
    }

    pub async fn execute_multi(&self, sql: &str) -> Result<Vec<ResultSet>> {
        let mut parser = Parser::new(sql);
        let stmts = parser.parse_statements().map_err(LavinaError::Parse)?;
        let mut results = Vec::with_capacity(stmts.len());
        for stmt in stmts {
            let result = self.executor.execute(&stmt).await?;
            self.update_counters(&result);
            results.push(result);
        }
        Ok(results)
    }

    pub async fn query_with_params(&self, sql: &str, params: &[Value]) -> Result<ResultSet> {
        let mut parser = Parser::new(sql);
        let mut stmt = parser.parse_statement().map_err(LavinaError::Parse)?;
        substitute_statement_public(&mut stmt);
        let result = with_current_params(params.to_vec(), self.executor.execute(&stmt)).await?;
        self.update_counters(&result);
        Ok(result)
    }

    pub async fn prepare(&self, name: &str, sql: &str) -> Result<()> {
        self.executor
            .prepared_manager()
            .prepare_with_name_sql(name, sql, &[])
            .await
            .map_err(LavinaError::Prepared)?;
        Ok(())
    }

    pub async fn execute_prepared(&self, name: &str, params: &[Value]) -> Result<ResultSet> {
        self.executor
            .prepared_manager()
            .execute_prepared(self.executor.as_ref(), name, params)
            .await
    }

    pub async fn deallocate(&self, name: &str) -> Result<()> {
        self.executor
            .prepared_manager()
            .deallocate(name)
            .await
            .map_err(LavinaError::Prepared)?;
        Ok(())
    }

    pub async fn current_tx_id(&self) -> u64 {
        self.executor.get_current_tx_id().await
    }

    pub fn changes(&self) -> i64 {
        self.changes.load(Ordering::Acquire)
    }

    pub fn last_insert_rowid(&self) -> i64 {
        self.last_insert_rowid.load(Ordering::Acquire)
    }

    pub async fn close(mut self) -> Result<()> {
        if self.closed {
            return Ok(());
        }
        self.closed = true;

        if self.executor.get_current_tx_id().await != 0 {
            if let Err(e) = self
                .executor
                .execute(&Statement::Rollback(RollbackStmt { chain: false }))
                .await
            {
                tracing::debug!("Session::close: rollback failed: {}", e);
            }
        }

        Ok(())
    }

    fn update_counters(&self, result: &ResultSet) {
        let (changes, last_id) = parse_affected(result);
        self.changes.store(changes, Ordering::Release);
        if last_id >= 0 {
            self.last_insert_rowid.store(last_id, Ordering::Release);
        }
    }
}

impl std::fmt::Debug for Session {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Session")
            .field("closed", &self.closed)
            .field("changes", &self.changes.load(Ordering::Relaxed))
            .field("last_insert_rowid", &self.last_insert_rowid.load(Ordering::Relaxed))
            .finish()
    }
}