// src/sql/ddl.rs — MVP: transaction & lock primitives.
//
// Provides:
//   * TableLockManager          — per-table async RwLock registry
//   * TransactionManager        — simple tx tracking (no MVCC, no WAL)
//   * Transaction / TransactionStatus
//   * SavepointUndoOp           — undo log entry for ROLLBACK TO SAVEPOINT
//   * collect_constraint_index_specs — PK/UNIQUE → index (name, columns)
//
// Re-exports:
//   * ConstraintManager (from crate::sql::constraints)
//
// Everything MVCC/WAL/optimizer/DdlExecutor belongs to the commercial
// (enterprise) edition and is intentionally absent here.

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

use dashmap::DashMap;
use parking_lot::RwLock as PlRwLock;
use tokio::sync::{OwnedRwLockReadGuard, OwnedRwLockWriteGuard, RwLock as AsyncRwLock};
use tracing::debug;

use crate::error::{LavinaError, Result};
use crate::sql::ast::{ColumnConstraint, ColumnDef, IsolationLevel, TableConstraint, Value};

pub use crate::sql::constraints::ConstraintManager;

// ---------------------------------------------------------------------------
// TableLockManager
// ---------------------------------------------------------------------------

pub struct TableLockManager {
    locks: PlRwLock<HashMap<String, Arc<AsyncRwLock<()>>>>,
}

impl TableLockManager {
    pub fn new() -> Self {
        Self {
            locks: PlRwLock::new(HashMap::new()),
        }
    }

    pub fn get(&self, table: &str) -> Arc<AsyncRwLock<()>> {
        if let Some(l) = self.locks.read().get(table) {
            return l.clone();
        }
        let mut guard = self.locks.write();
        guard
            .entry(table.to_string())
            .or_insert_with(|| Arc::new(AsyncRwLock::new(())))
            .clone()
    }

    pub async fn acquire_write(&self, table: &str) -> OwnedRwLockWriteGuard<()> {
        self.get(table).write_owned().await
    }

    pub async fn acquire_read(&self, table: &str) -> OwnedRwLockReadGuard<()> {
        self.get(table).read_owned().await
    }

    pub fn len(&self) -> usize {
        self.locks.read().len()
    }

    pub fn is_empty(&self) -> bool {
        self.locks.read().is_empty()
    }
}

impl Default for TableLockManager {
    fn default() -> Self {
        Self::new()
    }
}

impl std::fmt::Debug for TableLockManager {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("TableLockManager")
            .field("tables", &self.locks.read().len())
            .finish()
    }
}

// ---------------------------------------------------------------------------
// Transaction
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TransactionStatus {
    Active,
    Committed,
    RolledBack,
}

#[derive(Debug, Clone)]
pub struct Transaction {
    pub id: u64,
    pub isolation_level: IsolationLevel,
    pub status: TransactionStatus,
}

impl Transaction {
    pub fn new(id: u64, isolation_level: IsolationLevel) -> Self {
        Self {
            id,
            isolation_level,
            status: TransactionStatus::Active,
        }
    }

    pub fn is_active(&self) -> bool {
        self.status == TransactionStatus::Active
    }
}

// ---------------------------------------------------------------------------
// Savepoint
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub enum SavepointUndoOp {
    Insert {
        table: String,
        row_id: u64,
    },
    Update {
        table: String,
        row_id: u64,
        old_row: Vec<Value>,
    },
    Delete {
        table: String,
        row_id: u64,
        old_row: Vec<Value>,
    },
}

// ---------------------------------------------------------------------------
// TransactionManager
// ---------------------------------------------------------------------------

pub struct TransactionManager {
    next_id: Arc<AtomicU64>,
    transactions: DashMap<u64, Transaction>,
    active: Arc<PlRwLock<Vec<u64>>>,
    savepoints: DashMap<String, u64>,
    savepoint_order: Arc<PlRwLock<Vec<String>>>,
    savepoint_undo: DashMap<String, Vec<SavepointUndoOp>>,
}

impl TransactionManager {
    pub fn new() -> Self {
        Self {
            next_id: Arc::new(AtomicU64::new(1)),
            transactions: DashMap::new(),
            active: Arc::new(PlRwLock::new(Vec::new())),
            savepoints: DashMap::new(),
            savepoint_order: Arc::new(PlRwLock::new(Vec::new())),
            savepoint_undo: DashMap::new(),
        }
    }

    pub fn with_shared_tx_counter(mut self, counter: Arc<AtomicU64>) -> Self {
        self.next_id = counter;
        self
    }

    pub fn tx_counter_arc(&self) -> Arc<AtomicU64> {
        self.next_id.clone()
    }

    pub async fn begin_transaction(&self, isolation_level: IsolationLevel) -> Result<u64> {
        let id = self.next_id.fetch_add(1, Ordering::AcqRel);
        let tx = Transaction::new(id, isolation_level);
        self.transactions.insert(id, tx);
        self.active.write().push(id);
        debug!("Transaction {} started", id);
        Ok(id)
    }

    pub async fn commit_transaction(&self, id: u64) -> Result<()> {
        let is_active = {
            let tx = self.transactions.get(&id).ok_or_else(|| {
                LavinaError::Transaction(format!("Transaction {} not found", id))
            })?;
            tx.is_active()
        };
        if !is_active {
            return Err(LavinaError::Transaction(format!(
                "Transaction {} is not active",
                id
            )));
        }
        if let Some(mut tx) = self.transactions.get_mut(&id) {
            tx.status = TransactionStatus::Committed;
        }
        self.active.write().retain(|&t| t != id);
        self.transactions.remove(&id);
        self.drop_savepoints_for_tx(id);
        debug!("Transaction {} committed", id);
        Ok(())
    }

    pub async fn rollback_transaction(&self, id: u64) -> Result<()> {
        let is_active = {
            let tx = self.transactions.get(&id).ok_or_else(|| {
                LavinaError::Transaction(format!("Transaction {} not found", id))
            })?;
            tx.is_active()
        };
        if !is_active {
            return Err(LavinaError::Transaction(format!(
                "Transaction {} is not active",
                id
            )));
        }
        if let Some(mut tx) = self.transactions.get_mut(&id) {
            tx.status = TransactionStatus::RolledBack;
        }
        self.active.write().retain(|&t| t != id);
        self.transactions.remove(&id);
        self.drop_savepoints_for_tx(id);
        debug!("Transaction {} rolled back", id);
        Ok(())
    }

    pub fn get_current_tx_id(&self) -> Option<u64> {
        self.active.read().last().copied()
    }

    pub fn get_transaction(&self, id: u64) -> Option<Transaction> {
        self.transactions.get(&id).map(|r| r.clone())
    }

    pub fn is_transaction_active(&self, id: u64) -> bool {
        self.active.read().contains(&id)
    }

    pub fn get_active_transactions(&self) -> Vec<u64> {
        self.active.read().clone()
    }

    pub fn create_savepoint(&self, name: &str) -> Result<()> {
        let tx_id = self
            .active
            .read()
            .last()
            .copied()
            .ok_or_else(|| LavinaError::Transaction("No active transaction".to_string()))?;

        let to_drop: Vec<String> = {
            let mut order = self.savepoint_order.write();
            match order.iter().position(|s| s == name) {
                Some(pos) => order.drain(pos..).collect(),
                None => Vec::new(),
            }
        };

        for s in &to_drop {
            self.savepoints.remove(s);
            self.savepoint_undo.remove(s);
        }

        self.savepoints.insert(name.to_string(), tx_id);
        self.savepoint_order.write().push(name.to_string());
        self.savepoint_undo.insert(name.to_string(), Vec::new());

        debug!("Savepoint '{}' created in tx {}", name, tx_id);
        Ok(())
    }

    pub fn release_savepoint(&self, name: &str) -> Result<()> {
        if !self.savepoints.contains_key(name) {
            return Err(LavinaError::Transaction(format!(
                "Savepoint '{}' not found",
                name
            )));
        }

        let to_drop: Vec<String> = {
            let mut order = self.savepoint_order.write();
            let pos = order.iter().position(|s| s == name).unwrap_or(0);
            order.split_off(pos)
        };

        let parent: Option<String> = self.savepoint_order.read().last().cloned();

        let mut merged: Vec<SavepointUndoOp> = Vec::new();
        for s in &to_drop {
            if let Some((_, log)) = self.savepoint_undo.remove(s) {
                merged.extend(log);
            }
            self.savepoints.remove(s);
        }

        if let Some(parent_name) = parent {
            if !merged.is_empty() {
                match self.savepoint_undo.get_mut(&parent_name) {
                    Some(mut log) => log.extend(merged),
                    None => {
                        self.savepoint_undo.insert(parent_name, merged);
                    }
                }
            }
        }

        debug!("Savepoint '{}' released", name);
        Ok(())
    }

    pub fn rollback_to_savepoint_ops(&self, name: &str) -> Result<Vec<SavepointUndoOp>> {
        if !self.savepoints.contains_key(name) {
            return Err(LavinaError::Transaction(format!(
                "Savepoint '{}' not found",
                name
            )));
        }

        let to_undo: Vec<String> = {
            let mut order = self.savepoint_order.write();
            let pos = order.iter().position(|s| s == name).ok_or_else(|| {
                LavinaError::Transaction(format!("Savepoint '{}' not found in order", name))
            })?;
            order.drain(pos..).collect()
        };

        let mut ops: Vec<SavepointUndoOp> = Vec::new();
        for sp_name in to_undo.iter().rev() {
            if let Some((_, log)) = self.savepoint_undo.remove(sp_name) {
                for op in log.into_iter().rev() {
                    ops.push(op);
                }
            }
        }

        for sp_name in &to_undo {
            if sp_name != name {
                self.savepoints.remove(sp_name);
            }
        }

        self.savepoint_order.write().push(name.to_string());
        self.savepoint_undo.insert(name.to_string(), Vec::new());

        debug!(
            "ROLLBACK TO SAVEPOINT '{}': {} undo op(s)",
            name,
            ops.len()
        );
        Ok(ops)
    }

    pub fn has_active_savepoint(&self) -> bool {
        !self.savepoint_order.read().is_empty()
    }

    pub fn current_savepoint_name(&self) -> Option<String> {
        self.savepoint_order.read().last().cloned()
    }

    pub fn record_undo(&self, op: SavepointUndoOp) {
        let name = match self.savepoint_order.read().last().cloned() {
            Some(n) => n,
            None => return,
        };
        match self.savepoint_undo.get_mut(&name) {
            Some(mut log) => log.push(op),
            None => {
                self.savepoint_undo.insert(name, vec![op]);
            }
        }
    }

    pub fn list_savepoints(&self) -> Vec<String> {
        self.savepoint_order.read().clone()
    }

    pub fn transactions_len(&self) -> usize {
        self.transactions.len()
    }

    pub fn cleanup(&self) {
        let to_remove: Vec<u64> = self
            .transactions
            .iter()
            .filter(|r| !r.value().is_active())
            .map(|r| *r.key())
            .collect();
        for id in to_remove {
            self.transactions.remove(&id);
        }

        let active: Vec<u64> = self.transactions.iter().map(|r| *r.key()).collect();
        *self.active.write() = active;

        self.savepoints.clear();
        self.savepoint_order.write().clear();
        self.savepoint_undo.clear();
    }

    fn drop_savepoints_for_tx(&self, tx_id: u64) {
        let names: Vec<String> = self
            .savepoints
            .iter()
            .filter(|r| *r.value() == tx_id)
            .map(|r| r.key().clone())
            .collect();
        for name in &names {
            self.savepoints.remove(name);
            self.savepoint_undo.remove(name);
        }
        self.savepoint_order
            .write()
            .retain(|n| self.savepoints.contains_key(n));
    }
}

impl Default for TransactionManager {
    fn default() -> Self {
        Self::new()
    }
}

impl std::fmt::Debug for TransactionManager {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("TransactionManager")
            .field("active", &self.active.read().len())
            .field("savepoints", &self.savepoint_order.read().len())
            .finish()
    }
}

// ---------------------------------------------------------------------------
// Constraint index specs
// ---------------------------------------------------------------------------

pub(crate) fn collect_constraint_index_specs(
    table: &str,
    columns: &[ColumnDef],
    constraints: &[TableConstraint],
) -> Vec<(String, Vec<String>)> {
    let mut specs: Vec<(String, Vec<String>)> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();

    for col in columns {
        for c in &col.constraints {
            let (name, cols) = match c {
                ColumnConstraint::PrimaryKey => (
                    format!("pk_{}_{}", table, col.name),
                    vec![col.name.clone()],
                ),
                ColumnConstraint::Unique => (
                    format!("uq_{}_{}", table, col.name),
                    vec![col.name.clone()],
                ),
                _ => continue,
            };
            if seen.insert(name.clone()) {
                specs.push((name, cols));
            }
        }
    }

    for c in constraints {
        let (name, cols) = match c {
            TableConstraint::PrimaryKey { name, columns } => (
                name.clone()
                    .unwrap_or_else(|| format!("pk_{}_{}", table, columns.join("_"))),
                columns.clone(),
            ),
            TableConstraint::Unique { name, columns } => (
                name.clone()
                    .unwrap_or_else(|| format!("uq_{}_{}", table, columns.join("_"))),
                columns.clone(),
            ),
            TableConstraint::Check { .. } => continue,
        };
        if seen.insert(name.clone()) {
            specs.push((name, cols));
        }
    }

    specs
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sql::ast::DataType;

    fn col(name: &str, constraints: Vec<ColumnConstraint>) -> ColumnDef {
        ColumnDef {
            name: name.to_string(),
            data_type: DataType::Int,
            constraints,
            nullable: true,
            default: None,
        }
    }

    #[test]
    fn test_table_lock_manager_get_same() {
        let m = TableLockManager::new();
        let a = m.get("t");
        let b = m.get("t");
        assert!(Arc::ptr_eq(&a, &b));
    }

    #[test]
    fn test_table_lock_manager_distinct_tables() {
        let m = TableLockManager::new();
        let a = m.get("t1");
        let b = m.get("t2");
        assert!(!Arc::ptr_eq(&a, &b));
        assert_eq!(m.len(), 2);
    }

    #[tokio::test]
    async fn test_tx_begin_commit() {
        let m = TransactionManager::new();
        let id = m
            .begin_transaction(IsolationLevel::ReadCommitted)
            .await
            .unwrap();
        assert_eq!(m.get_current_tx_id(), Some(id));
        assert!(m.is_transaction_active(id));
        m.commit_transaction(id).await.unwrap();
        assert!(!m.is_transaction_active(id));
        assert_eq!(m.get_current_tx_id(), None);
    }

    #[tokio::test]
    async fn test_tx_rollback() {
        let m = TransactionManager::new();
        let id = m
            .begin_transaction(IsolationLevel::Serializable)
            .await
            .unwrap();
        m.rollback_transaction(id).await.unwrap();
        assert!(!m.is_transaction_active(id));
    }

    #[tokio::test]
    async fn test_commit_unknown_tx() {
        let m = TransactionManager::new();
        assert!(m.commit_transaction(999).await.is_err());
    }

    #[tokio::test]
    async fn test_rollback_unknown_tx() {
        let m = TransactionManager::new();
        assert!(m.rollback_transaction(999).await.is_err());
    }

    #[tokio::test]
    async fn test_commit_twice_errors() {
        let m = TransactionManager::new();
        let id = m
            .begin_transaction(IsolationLevel::ReadCommitted)
            .await
            .unwrap();
        m.commit_transaction(id).await.unwrap();
        assert!(m.commit_transaction(id).await.is_err());
    }

    #[tokio::test]
    async fn test_savepoint_create_release() {
        let m = TransactionManager::new();
        let _id = m
            .begin_transaction(IsolationLevel::ReadCommitted)
            .await
            .unwrap();
        m.create_savepoint("s1").unwrap();
        assert!(m.has_active_savepoint());
        assert_eq!(m.current_savepoint_name().as_deref(), Some("s1"));
        m.release_savepoint("s1").unwrap();
        assert!(!m.has_active_savepoint());
    }

    #[tokio::test]
    async fn test_savepoint_rollback_ops() {
        let m = TransactionManager::new();
        let _id = m
            .begin_transaction(IsolationLevel::ReadCommitted)
            .await
            .unwrap();
        m.create_savepoint("s1").unwrap();
        m.record_undo(SavepointUndoOp::Insert {
            table: "t".into(),
            row_id: 1,
        });
        m.record_undo(SavepointUndoOp::Update {
            table: "t".into(),
            row_id: 1,
            old_row: vec![Value::Integer(0)],
        });
        let ops = m.rollback_to_savepoint_ops("s1").unwrap();
        assert_eq!(ops.len(), 2);
    }

    #[tokio::test]
    async fn test_no_active_tx_savepoint_fails() {
        let m = TransactionManager::new();
        assert!(m.create_savepoint("s1").is_err());
    }

    #[tokio::test]
    async fn test_release_unknown_savepoint_errors() {
        let m = TransactionManager::new();
        let _id = m
            .begin_transaction(IsolationLevel::ReadCommitted)
            .await
            .unwrap();
        assert!(m.release_savepoint("nope").is_err());
    }

    #[tokio::test]
    async fn test_savepoints_cleared_on_commit() {
        let m = TransactionManager::new();
        let id = m
            .begin_transaction(IsolationLevel::ReadCommitted)
            .await
            .unwrap();
        m.create_savepoint("s1").unwrap();
        m.commit_transaction(id).await.unwrap();
        assert!(!m.has_active_savepoint());
    }

    #[tokio::test]
    async fn test_shared_tx_counter() {
        let counter = Arc::new(AtomicU64::new(100));
        let m = TransactionManager::new().with_shared_tx_counter(counter.clone());
        let id = m
            .begin_transaction(IsolationLevel::ReadCommitted)
            .await
            .unwrap();
        assert_eq!(id, 100);
        assert_eq!(counter.load(Ordering::Acquire), 101);
    }

    #[test]
    fn test_collect_specs_column_pk() {
        let cols = vec![col("id", vec![ColumnConstraint::PrimaryKey])];
        let specs = collect_constraint_index_specs("t", &cols, &[]);
        assert_eq!(specs.len(), 1);
        assert_eq!(specs[0].0, "pk_t_id");
        assert_eq!(specs[0].1, vec!["id".to_string()]);
    }

    #[test]
    fn test_collect_specs_column_unique() {
        let cols = vec![col("email", vec![ColumnConstraint::Unique])];
        let specs = collect_constraint_index_specs("t", &cols, &[]);
        assert_eq!(specs.len(), 1);
        assert_eq!(specs[0].0, "uq_t_email");
    }

    #[test]
    fn test_collect_specs_table_pk() {
        let cols = vec![col("a", vec![]), col("b", vec![])];
        let constraints = vec![TableConstraint::PrimaryKey {
            name: None,
            columns: vec!["a".into(), "b".into()],
        }];
        let specs = collect_constraint_index_specs("t", &cols, &constraints);
        assert_eq!(specs.len(), 1);
        assert_eq!(specs[0].0, "pk_t_a_b");
        assert_eq!(specs[0].1, vec!["a".to_string(), "b".to_string()]);
    }

    #[test]
    fn test_collect_specs_table_unique_named() {
        let cols = vec![col("a", vec![])];
        let constraints = vec![TableConstraint::Unique {
            name: Some("uq_custom".into()),
            columns: vec!["a".into()],
        }];
        let specs = collect_constraint_index_specs("t", &cols, &constraints);
        assert_eq!(specs.len(), 1);
        assert_eq!(specs[0].0, "uq_custom");
    }

    #[test]
    fn test_collect_specs_dedup() {
        let cols = vec![col("id", vec![ColumnConstraint::PrimaryKey])];
        let constraints = vec![TableConstraint::PrimaryKey {
            name: Some("pk_t_id".into()),
            columns: vec!["id".into()],
        }];
        let specs = collect_constraint_index_specs("t", &cols, &constraints);
        assert_eq!(specs.len(), 1);
    }

    #[test]
    fn test_collect_specs_empty() {
        let cols = vec![col("x", vec![])];
        let specs = collect_constraint_index_specs("t", &cols, &[]);
        assert!(specs.is_empty());
    }

    #[test]
    fn test_collect_specs_check_ignored() {
        let cols = vec![col("x", vec![])];
        let constraints = vec![TableConstraint::Check {
            name: Some("c1".into()),
            expression: crate::sql::ast::Expr::Literal(crate::sql::ast::Literal::Boolean(true)),
        }];
        let specs = collect_constraint_index_specs("t", &cols, &constraints);
        assert!(specs.is_empty());
    }
}