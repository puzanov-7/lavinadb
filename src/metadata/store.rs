// src/metadata/store.rs
//
// MVP: только MetadataStore trait, MemoryMetadataStore и TableMetadata.
// PersistentMetadataStore, TableStats, ColumnStats, Histogram,
// learned model, auto_detect_reservable — удалены (см. план MVP P1).

use std::collections::HashMap;
use std::time::{SystemTime, UNIX_EPOCH};

use parking_lot::RwLock;
use serde::{Deserialize, Serialize};

use crate::sql::ast::{ColumnDef, TableConstraint};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TableMetadata {
    pub name: String,
    pub columns: Vec<ColumnDef>,
    pub row_count: u64,
    pub created_at: u64,
    pub updated_at: u64,
}

impl TableMetadata {
    pub fn new(name: String, columns: Vec<ColumnDef>) -> Self {
        let now = now_secs();
        Self {
            name,
            columns,
            row_count: 0,
            created_at: now,
            updated_at: now,
        }
    }
}

#[async_trait::async_trait]
pub trait MetadataStore: Send + Sync {
    async fn create_table(&self, name: &str, columns: &[ColumnDef]) -> Result<(), String>;

    async fn create_table_with_constraints(
        &self,
        name: &str,
        columns: &[ColumnDef],
        constraints: &[TableConstraint],
    ) -> Result<(), String> {
        let _ = constraints;
        self.create_table(name, columns).await
    }

    async fn drop_table(&self, name: &str) -> Result<(), String>;

    async fn table_exists(&self, name: &str) -> Result<bool, String>;

    async fn list_tables(&self) -> Result<Vec<String>, String>;

    async fn get_column_defs(&self, name: &str) -> Result<Vec<ColumnDef>, String>;

    async fn get_table_metadata(&self, name: &str) -> Result<Option<TableMetadata>, String>;

    async fn update_row_count(&self, name: &str, count: u64) -> Result<(), String>;
}

#[derive(Default)]
struct MemoryInner {
    tables: HashMap<String, TableMetadata>,
    constraints: HashMap<String, Vec<TableConstraint>>,
}

pub struct MemoryMetadataStore {
    inner: RwLock<MemoryInner>,
}

impl MemoryMetadataStore {
    pub fn new() -> Self {
        Self {
            inner: RwLock::new(MemoryInner::default()),
        }
    }
}

impl Default for MemoryMetadataStore {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait::async_trait]
impl MetadataStore for MemoryMetadataStore {
    async fn create_table(&self, name: &str, columns: &[ColumnDef]) -> Result<(), String> {
        self.create_table_with_constraints(name, columns, &[]).await
    }

    async fn create_table_with_constraints(
        &self,
        name: &str,
        columns: &[ColumnDef],
        constraints: &[TableConstraint],
    ) -> Result<(), String> {
        let mut g = self.inner.write();
        if g.tables.contains_key(name) {
            return Err(format!("Table '{}' already exists", name));
        }
        g.tables.insert(
            name.to_string(),
            TableMetadata::new(name.to_string(), columns.to_vec()),
        );
        g.constraints.insert(name.to_string(), constraints.to_vec());
        Ok(())
    }

    async fn drop_table(&self, name: &str) -> Result<(), String> {
        let mut g = self.inner.write();
        g.tables.remove(name);
        g.constraints.remove(name);
        Ok(())
    }

    async fn table_exists(&self, name: &str) -> Result<bool, String> {
        Ok(self.inner.read().tables.contains_key(name))
    }

    async fn list_tables(&self) -> Result<Vec<String>, String> {
        Ok(self.inner.read().tables.keys().cloned().collect())
    }

    async fn get_column_defs(&self, name: &str) -> Result<Vec<ColumnDef>, String> {
        self.inner
            .read()
            .tables
            .get(name)
            .map(|m| m.columns.clone())
            .ok_or_else(|| format!("Table '{}' not found", name))
    }

    async fn get_table_metadata(&self, name: &str) -> Result<Option<TableMetadata>, String> {
        Ok(self.inner.read().tables.get(name).cloned())
    }

    async fn update_row_count(&self, name: &str, count: u64) -> Result<(), String> {
        let mut g = self.inner.write();
        if let Some(m) = g.tables.get_mut(name) {
            m.row_count = count;
            m.updated_at = now_secs();
        }
        Ok(())
    }
}

#[inline]
fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}