// src/disk/storage.rs — MVP: in-memory storage. No MVCC, no WAL, no counters.
//
// Trait is intentionally minimal: every method has a clear MVP meaning.
// MemoryStorage is a straight HashMap-based implementation.

use crate::sql::ast::{ColumnDef, Value};
use crate::sql::executor::Row;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use tokio::sync::RwLock;

#[async_trait::async_trait]
pub trait Storage: Send + Sync {
    async fn create_table(&self, name: &str, columns: &[ColumnDef]) -> Result<(), String>;
    async fn drop_table(&self, name: &str, if_exists: bool) -> Result<(), String>;
    async fn get_table_schema(&self, name: &str) -> Result<Vec<ColumnDef>, String>;
    async fn table_exists(&self, name: &str) -> Result<bool, String>;
    async fn list_tables(&self) -> Result<Vec<String>, String>;

    async fn scan_table(&self, name: &str) -> Result<Vec<Row>, String>;
    async fn scan_table_with_ids(&self, name: &str) -> Result<Vec<(u64, Row)>, String>;
    async fn count_rows(&self, name: &str) -> Result<usize, String>;
    async fn get_row_by_id(&self, table: &str, id: u64) -> Result<Option<Row>, String>;

    async fn insert_row_with_id(&self, table: &str, id: u64, row: Row) -> Result<(), String>;
    async fn update_row_by_id(&self, table: &str, id: u64, row: Row) -> Result<(), String>;
    async fn delete_row_by_id(&self, table: &str, id: u64) -> Result<(), String>;

    async fn insert_rows(&self, name: &str, rows: Vec<Row>) -> Result<(), String>;
    async fn insert_rows_returning_ids(
        &self,
        name: &str,
        rows: Vec<Row>,
    ) -> Result<Vec<u64>, String>;
    async fn update_rows_by_ids(
        &self,
        name: &str,
        pairs: &[(u64, Row)],
    ) -> Result<(), String>;
    async fn delete_rows_by_ids(&self, name: &str, ids: &[u64]) -> Result<(), String>;

    async fn update_rows(&self, name: &str, rows: Vec<Row>) -> Result<(), String>;
    async fn delete_rows(&self, name: &str, rows: Vec<Row>) -> Result<(), String>;
    async fn delete_all_rows(&self, name: &str) -> Result<(), String>;
    async fn delete_rows_where(
        &self,
        table: &str,
        predicate: Box<dyn for<'a> Fn(&'a [Value]) -> bool + Send + Sync>,
    ) -> Result<usize, String>;

    async fn get_next_id(&self, table: &str) -> Result<u64, String>;
}

#[derive(Clone, Default)]
pub struct MemoryStorage {
    schemas: Arc<RwLock<HashMap<String, Vec<ColumnDef>>>>,
    tables: Arc<RwLock<HashMap<String, HashMap<u64, Row>>>>,
    next_ids: Arc<RwLock<HashMap<String, u64>>>,
}

impl MemoryStorage {
    pub fn new() -> Self {
        Self::default()
    }

    fn validate_row(row: &Row, schema: &[ColumnDef]) -> Result<(), String> {
        if row.len() != schema.len() {
            return Err(format!(
                "Row has {} columns, schema expects {}",
                row.len(),
                schema.len()
            ));
        }
        for (i, col) in schema.iter().enumerate() {
            if !col.nullable && row[i].is_null() {
                return Err(format!("Column '{}' cannot be NULL", col.name));
            }
        }
        Ok(())
    }
}

#[async_trait::async_trait]
impl Storage for MemoryStorage {
    async fn create_table(&self, name: &str, columns: &[ColumnDef]) -> Result<(), String> {
        if self.table_exists(name).await? {
            return Err(format!("Table '{}' already exists", name));
        }
        self.schemas
            .write()
            .await
            .insert(name.to_string(), columns.to_vec());
        self.tables
            .write()
            .await
            .insert(name.to_string(), HashMap::new());
        self.next_ids.write().await.insert(name.to_string(), 1);
        Ok(())
    }

    async fn drop_table(&self, name: &str, if_exists: bool) -> Result<(), String> {
        if !self.table_exists(name).await? {
            if if_exists {
                return Ok(());
            }
            return Err(format!("Table '{}' does not exist", name));
        }
        self.schemas.write().await.remove(name);
        self.tables.write().await.remove(name);
        self.next_ids.write().await.remove(name);
        Ok(())
    }

    async fn get_table_schema(&self, name: &str) -> Result<Vec<ColumnDef>, String> {
        self.schemas
            .read()
            .await
            .get(name)
            .cloned()
            .ok_or_else(|| format!("Table '{}' not found", name))
    }

    async fn table_exists(&self, name: &str) -> Result<bool, String> {
        Ok(self.schemas.read().await.contains_key(name))
    }

    async fn list_tables(&self) -> Result<Vec<String>, String> {
        Ok(self.schemas.read().await.keys().cloned().collect())
    }

    async fn scan_table(&self, name: &str) -> Result<Vec<Row>, String> {
        let tables = self.tables.read().await;
        let map = tables
            .get(name)
            .ok_or_else(|| format!("Table '{}' not found", name))?;
        let mut ids: Vec<u64> = map.keys().copied().collect();
        ids.sort_unstable();
        Ok(ids.into_iter().map(|id| map[&id].clone()).collect())
    }

    async fn scan_table_with_ids(&self, name: &str) -> Result<Vec<(u64, Row)>, String> {
        let tables = self.tables.read().await;
        let map = tables
            .get(name)
            .ok_or_else(|| format!("Table '{}' not found", name))?;
        let mut ids: Vec<u64> = map.keys().copied().collect();
        ids.sort_unstable();
        Ok(ids
            .into_iter()
            .filter_map(|id| map.get(&id).cloned().map(|r| (id, r)))
            .collect())
    }

    async fn count_rows(&self, name: &str) -> Result<usize, String> {
        let tables = self.tables.read().await;
        let map = tables
            .get(name)
            .ok_or_else(|| format!("Table '{}' not found", name))?;
        Ok(map.len())
    }

    async fn get_row_by_id(&self, table: &str, id: u64) -> Result<Option<Row>, String> {
        let tables = self.tables.read().await;
        let map = tables
            .get(table)
            .ok_or_else(|| format!("Table '{}' not found", table))?;
        Ok(map.get(&id).cloned())
    }

    async fn insert_row_with_id(&self, table: &str, id: u64, row: Row) -> Result<(), String> {
        let schema = self.get_table_schema(table).await?;
        Self::validate_row(&row, &schema)?;
        {
            let mut tables = self.tables.write().await;
            let map = tables
                .get_mut(table)
                .ok_or_else(|| format!("Table '{}' not found", table))?;
            if map.contains_key(&id) {
                return Err(format!(
                    "Row with ID {} already exists in table '{}'",
                    id, table
                ));
            }
            map.insert(id, row);
        }
        let mut next_ids = self.next_ids.write().await;
        if let Some(cur) = next_ids.get_mut(table) {
            if id >= *cur {
                *cur = id + 1;
            }
        }
        Ok(())
    }

    async fn update_row_by_id(&self, table: &str, id: u64, row: Row) -> Result<(), String> {
        let schema = self.get_table_schema(table).await?;
        Self::validate_row(&row, &schema)?;
        let mut tables = self.tables.write().await;
        let map = tables
            .get_mut(table)
            .ok_or_else(|| format!("Table '{}' not found", table))?;
        if !map.contains_key(&id) {
            return Err(format!(
                "Row with ID {} not found in table '{}'",
                id, table
            ));
        }
        map.insert(id, row);
        Ok(())
    }

    async fn delete_row_by_id(&self, table: &str, id: u64) -> Result<(), String> {
        let mut tables = self.tables.write().await;
        let map = tables
            .get_mut(table)
            .ok_or_else(|| format!("Table '{}' not found", table))?;
        map.remove(&id);
        Ok(())
    }

    async fn insert_rows(&self, name: &str, rows: Vec<Row>) -> Result<(), String> {
        let schema = self.get_table_schema(name).await?;
        for row in &rows {
            Self::validate_row(row, &schema)?;
        }
        let mut tables = self.tables.write().await;
        let map = tables
            .get_mut(name)
            .ok_or_else(|| format!("Table '{}' not found", name))?;
        let mut next_ids = self.next_ids.write().await;
        let next_id = next_ids
            .get_mut(name)
            .ok_or_else(|| format!("Table '{}' not found", name))?;
        for row in rows {
            let id = *next_id;
            map.insert(id, row);
            *next_id += 1;
        }
        Ok(())
    }

    async fn insert_rows_returning_ids(
        &self,
        name: &str,
        rows: Vec<Row>,
    ) -> Result<Vec<u64>, String> {
        let schema = self.get_table_schema(name).await?;
        for row in &rows {
            Self::validate_row(row, &schema)?;
        }
        let mut tables = self.tables.write().await;
        let map = tables
            .get_mut(name)
            .ok_or_else(|| format!("Table '{}' not found", name))?;
        let mut next_ids = self.next_ids.write().await;
        let next_id = next_ids
            .get_mut(name)
            .ok_or_else(|| format!("Table '{}' not found", name))?;
        let mut assigned = Vec::with_capacity(rows.len());
        for row in rows {
            let id = *next_id;
            map.insert(id, row);
            *next_id += 1;
            assigned.push(id);
        }
        Ok(assigned)
    }

    async fn update_rows_by_ids(
        &self,
        name: &str,
        pairs: &[(u64, Row)],
    ) -> Result<(), String> {
        let schema = self.get_table_schema(name).await?;
        for (_, row) in pairs {
            Self::validate_row(row, &schema)?;
        }
        let mut tables = self.tables.write().await;
        let map = tables
            .get_mut(name)
            .ok_or_else(|| format!("Table '{}' not found", name))?;
        for (id, _) in pairs {
            if !map.contains_key(id) {
                return Err(format!(
                    "Row with ID {} not found in table '{}'",
                    id, name
                ));
            }
        }
        for (id, row) in pairs {
            map.insert(*id, row.clone());
        }
        Ok(())
    }

    async fn delete_rows_by_ids(&self, name: &str, ids: &[u64]) -> Result<(), String> {
        let mut tables = self.tables.write().await;
        let map = tables
            .get_mut(name)
            .ok_or_else(|| format!("Table '{}' not found", name))?;
        for id in ids {
            map.remove(id);
        }
        Ok(())
    }

    async fn update_rows(&self, name: &str, rows: Vec<Row>) -> Result<(), String> {
        let schema = self.get_table_schema(name).await?;
        for row in &rows {
            Self::validate_row(row, &schema)?;
        }
        {
            let mut tables = self.tables.write().await;
            let map = tables
                .get_mut(name)
                .ok_or_else(|| format!("Table '{}' not found", name))?;
            map.clear();
        }
        self.insert_rows(name, rows).await
    }

    async fn delete_rows(&self, name: &str, rows: Vec<Row>) -> Result<(), String> {
        if rows.is_empty() {
            return Ok(());
        }
        let to_delete: HashSet<Row> = rows.into_iter().collect();
        let mut tables = self.tables.write().await;
        let map = tables
            .get_mut(name)
            .ok_or_else(|| format!("Table '{}' not found", name))?;
        map.retain(|_, row| !to_delete.contains(row));
        Ok(())
    }

    async fn delete_all_rows(&self, name: &str) -> Result<(), String> {
        {
            let mut tables = self.tables.write().await;
            let map = tables
                .get_mut(name)
                .ok_or_else(|| format!("Table '{}' not found", name))?;
            map.clear();
        }
        let mut next_ids = self.next_ids.write().await;
        if let Some(next_id) = next_ids.get_mut(name) {
            *next_id = 1;
        }
        Ok(())
    }

    async fn delete_rows_where(
        &self,
        table: &str,
        predicate: Box<dyn for<'a> Fn(&'a [Value]) -> bool + Send + Sync>,
    ) -> Result<usize, String> {
        let mut tables = self.tables.write().await;
        let map = tables
            .get_mut(table)
            .ok_or_else(|| format!("Table '{}' not found", table))?;
        let before = map.len();
        map.retain(|_, row| !predicate(row.as_slice()));
        Ok(before - map.len())
    }

    async fn get_next_id(&self, table: &str) -> Result<u64, String> {
        let next_ids = self.next_ids.read().await;
        next_ids
            .get(table)
            .copied()
            .ok_or_else(|| format!("Table '{}' not found", table))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sql::ast::DataType;

    fn schema() -> Vec<ColumnDef> {
        vec![
            ColumnDef {
                name: "id".to_string(),
                data_type: DataType::Int,
                constraints: vec![],
                nullable: false,
                default: None,
            },
            ColumnDef {
                name: "name".to_string(),
                data_type: DataType::Text,
                constraints: vec![],
                nullable: true,
                default: None,
            },
        ]
    }

    fn row(id: i64, name: &str) -> Row {
        vec![Value::Integer(id), Value::String(name.to_string())]
    }

    #[tokio::test]
    async fn test_create_and_drop_table() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        assert!(s.table_exists("t").await.unwrap());
        s.drop_table("t", false).await.unwrap();
        assert!(!s.table_exists("t").await.unwrap());
    }

    #[tokio::test]
    async fn test_create_duplicate_table() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        let err = s.create_table("t", &schema()).await.unwrap_err();
        assert!(err.contains("already exists"));
    }

    #[tokio::test]
    async fn test_drop_table_if_exists() {
        let s = MemoryStorage::new();
        s.drop_table("nope", true).await.unwrap();
        assert!(s.drop_table("nope", false).await.is_err());
    }

    #[tokio::test]
    async fn test_insert_and_scan() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        s.insert_rows("t", vec![row(1, "a"), row(2, "b")])
            .await
            .unwrap();
        let rows = s.scan_table("t").await.unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0], row(1, "a"));
        assert_eq!(rows[1], row(2, "b"));
    }

    #[tokio::test]
    async fn test_insert_returning_ids() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        let ids = s
            .insert_rows_returning_ids("t", vec![row(1, "a"), row(2, "b")])
            .await
            .unwrap();
        assert_eq!(ids, vec![1, 2]);
    }

    #[tokio::test]
    async fn test_scan_with_ids() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        let ids = s
            .insert_rows_returning_ids("t", vec![row(1, "a"), row(2, "b")])
            .await
            .unwrap();
        let pairs = s.scan_table_with_ids("t").await.unwrap();
        assert_eq!(pairs.len(), 2);
        assert_eq!(pairs[0].0, ids[0]);
        assert_eq!(pairs[1].0, ids[1]);
    }

    #[tokio::test]
    async fn test_get_row_by_id() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        let ids = s
            .insert_rows_returning_ids("t", vec![row(1, "a")])
            .await
            .unwrap();
        assert_eq!(s.get_row_by_id("t", ids[0]).await.unwrap(), Some(row(1, "a")));
        assert_eq!(s.get_row_by_id("t", 999).await.unwrap(), None);
    }

    #[tokio::test]
    async fn test_update_row_by_id() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        s.insert_row_with_id("t", 10, row(1, "a")).await.unwrap();
        s.update_row_by_id("t", 10, row(2, "b")).await.unwrap();
        assert_eq!(s.get_row_by_id("t", 10).await.unwrap(), Some(row(2, "b")));
    }

    #[tokio::test]
    async fn test_delete_row_by_id() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        s.insert_row_with_id("t", 10, row(1, "a")).await.unwrap();
        s.delete_row_by_id("t", 10).await.unwrap();
        assert_eq!(s.get_row_by_id("t", 10).await.unwrap(), None);
    }

    #[tokio::test]
    async fn test_delete_all_rows_resets_next_id() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        s.insert_rows("t", vec![row(1, "a"), row(2, "b")])
            .await
            .unwrap();
        s.delete_all_rows("t").await.unwrap();
        assert_eq!(s.count_rows("t").await.unwrap(), 0);
        assert_eq!(s.get_next_id("t").await.unwrap(), 1);
    }

    #[tokio::test]
    async fn test_delete_rows_by_ids() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        s.insert_rows("t", vec![row(1, "a"), row(2, "b")])
            .await
            .unwrap();
        s.delete_rows_by_ids("t", &[1, 2]).await.unwrap();
        assert_eq!(s.count_rows("t").await.unwrap(), 0);
    }

    #[tokio::test]
    async fn test_update_rows_by_ids() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        s.insert_row_with_id("t", 1, row(1, "a")).await.unwrap();
        s.update_rows_by_ids("t", &[(1, row(2, "b"))])
            .await
            .unwrap();
        assert_eq!(s.get_row_by_id("t", 1).await.unwrap(), Some(row(2, "b")));
    }

    #[tokio::test]
    async fn test_update_rows_by_ids_missing() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        let err = s
            .update_rows_by_ids("t", &[(999, row(1, "a"))])
            .await
            .unwrap_err();
        assert!(err.contains("999"));
    }

    #[tokio::test]
    async fn test_insert_null_not_null_rejected() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        let bad = vec![Value::Null, Value::String("x".to_string())];
        let err = s.insert_row_with_id("t", 1, bad).await.unwrap_err();
        assert!(err.contains("cannot be NULL"));
    }

    #[tokio::test]
    async fn test_insert_wrong_arity_rejected() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        let err = s
            .insert_row_with_id("t", 1, vec![Value::Integer(1)])
            .await
            .unwrap_err();
        assert!(err.contains("columns"));
    }

    #[tokio::test]
    async fn test_insert_duplicate_id_rejected() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        s.insert_row_with_id("t", 1, row(1, "a")).await.unwrap();
        let err = s.insert_row_with_id("t", 1, row(2, "b")).await.unwrap_err();
        assert!(err.contains("already exists"));
    }

    #[tokio::test]
    async fn test_next_id_advances_after_explicit_id() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        s.insert_row_with_id("t", 100, row(1, "a")).await.unwrap();
        assert_eq!(s.get_next_id("t").await.unwrap(), 101);
    }

    #[tokio::test]
    async fn test_delete_rows_where() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        s.insert_rows("t", vec![row(1, "a"), row(2, "b"), row(3, "c")])
            .await
            .unwrap();
        let n = s
            .delete_rows_where(
                "t",
                Box::new(|r| matches!(r.first(), Some(Value::Integer(i)) if *i >= 2)),
            )
            .await
            .unwrap();
        assert_eq!(n, 2);
        assert_eq!(s.count_rows("t").await.unwrap(), 1);
    }

    #[tokio::test]
    async fn test_delete_rows_by_value() {
        let s = MemoryStorage::new();
        s.create_table("t", &schema()).await.unwrap();
        s.insert_rows("t", vec![row(1, "a"), row(2, "b")])
            .await
            .unwrap();
        s.delete_rows("t", vec![row(1, "a")]).await.unwrap();
        assert_eq!(s.count_rows("t").await.unwrap(), 1);
    }

    #[tokio::test]
    async fn test_scan_missing_table_errors() {
        let s = MemoryStorage::new();
        assert!(s.scan_table("nope").await.is_err());
        assert!(s.count_rows("nope").await.is_err());
        assert!(s.get_table_schema("nope").await.is_err());
        assert!(s.get_next_id("nope").await.is_err());
    }

    #[tokio::test]
    async fn test_list_tables() {
        let s = MemoryStorage::new();
        s.create_table("a", &schema()).await.unwrap();
        s.create_table("b", &schema()).await.unwrap();
        let mut tables = s.list_tables().await.unwrap();
        tables.sort();
        assert_eq!(tables, vec!["a".to_string(), "b".to_string()]);
    }
}