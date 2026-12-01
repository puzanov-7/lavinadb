use std::collections::{BTreeMap, HashSet};
use std::sync::Arc;

use dashmap::DashMap;
use parking_lot::Mutex;

use crate::sql::Value;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IndexType {
    BTree,
    Hash,
    Unique,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IndexDef {
    pub name: String,
    pub table: String,
    pub columns: Vec<String>,
    pub index_type: IndexType,
}

pub struct Index {
    pub def: IndexDef,
    inner: Arc<Mutex<BTreeMap<Value, Vec<u64>>>>,
    unique: bool,
}

impl Clone for Index {
    fn clone(&self) -> Self {
        Self {
            def: self.def.clone(),
            inner: self.inner.clone(),
            unique: self.unique,
        }
    }
}

impl std::fmt::Debug for Index {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Index")
            .field("name", &self.def.name)
            .field("table", &self.def.table)
            .field("columns", &self.def.columns)
            .field("index_type", &self.def.index_type)
            .field("unique", &self.unique)
            .finish()
    }
}

impl Index {
    pub fn new(def: IndexDef) -> Self {
        let unique = matches!(def.index_type, IndexType::Unique);
        Self {
            def,
            inner: Arc::new(Mutex::new(BTreeMap::new())),
            unique,
        }
    }

    #[inline]
    pub fn name(&self) -> &str {
        &self.def.name
    }

    #[inline]
    pub fn table(&self) -> &str {
        &self.def.table
    }

    #[inline]
    pub fn columns(&self) -> &[String] {
        &self.def.columns
    }

    #[inline]
    pub fn is_unique(&self) -> bool {
        self.unique
    }

    pub fn key_from_row(
        &self,
        row: &[Value],
        col_positions: &[Option<usize>],
    ) -> Option<Value> {
        if col_positions.len() == 1 {
            let idx = col_positions[0].as_ref()?;
            let v = row.get(*idx)?;
            if v.is_null() {
                return None;
            }
            return Some(v.clone());
        }
        let mut keys = Vec::with_capacity(col_positions.len());
        for pos in col_positions {
            let idx = pos.as_ref()?;
            let v = row.get(*idx)?;
            if v.is_null() {
                return None;
            }
            keys.push(v.clone());
        }
        Some(Value::Array(keys))
    }

    pub fn insert(&self, key: Value, row_id: u64) -> Result<(), String> {
        let mut map = self.inner.lock();
        if self.unique {
            if let Some(ids) = map.get(&key) {
                if !ids.is_empty() {
                    return Err(format!("duplicate key: {:?}", key));
                }
            }
        }
        map.entry(key).or_insert_with(Vec::new).push(row_id);
        Ok(())
    }

    pub fn insert_batch(&self, batch: &[(Value, u64)]) -> Result<(), String> {
        if batch.is_empty() {
            return Ok(());
        }
        let mut map = self.inner.lock();
        if self.unique {
            let mut seen: HashSet<&Value> = HashSet::with_capacity(batch.len());
            for (key, _) in batch {
                if map.get(key).map_or(false, |ids| !ids.is_empty()) {
                    return Err(format!("duplicate key: {:?}", key));
                }
                if !seen.insert(key) {
                    return Err(format!("duplicate key in batch: {:?}", key));
                }
            }
        }
        for (key, row_id) in batch {
            map.entry(key.clone()).or_insert_with(Vec::new).push(*row_id);
        }
        Ok(())
    }

    pub fn lookup(&self, key: &Value) -> Vec<u64> {
        let map = self.inner.lock();
        map.get(key).cloned().unwrap_or_default()
    }

    pub fn lookup_multi(&self, keys: &[Value]) -> Vec<u64> {
        if keys.is_empty() {
            return Vec::new();
        }
        let map = self.inner.lock();
        let mut out: Vec<u64> = Vec::new();
        for key in keys {
            if let Some(ids) = map.get(key) {
                out.extend(ids.iter().copied());
            }
        }
        out.sort_unstable();
        out.dedup();
        out
    }

    pub fn scan_all(&self) -> Vec<(Value, Vec<u64>)> {
        let map = self.inner.lock();
        map.iter().map(|(k, ids)| (k.clone(), ids.clone())).collect()
    }

    pub fn delete(&self, key: &Value, row_id: u64) -> Result<(), String> {
        let mut map = self.inner.lock();
        let remove_bucket = if let Some(ids) = map.get_mut(key) {
            if let Some(pos) = ids.iter().position(|&id| id == row_id) {
                ids.remove(pos);
            }
            ids.is_empty()
        } else {
            false
        };
        if remove_bucket {
            map.remove(key);
        }
        Ok(())
    }

    pub fn delete_batch(&self, batch: &[(Value, u64)]) -> Result<(), String> {
        if batch.is_empty() {
            return Ok(());
        }
        let mut map = self.inner.lock();
        for (key, row_id) in batch {
            let remove_bucket = if let Some(ids) = map.get_mut(key) {
                if let Some(pos) = ids.iter().position(|&id| id == *row_id) {
                    ids.remove(pos);
                }
                ids.is_empty()
            } else {
                false
            };
            if remove_bucket {
                map.remove(key);
            }
        }
        Ok(())
    }

    pub fn len(&self) -> usize {
        self.inner.lock().len()
    }

    pub fn is_empty(&self) -> bool {
        self.inner.lock().is_empty()
    }

    pub fn total_entries(&self) -> usize {
        let map = self.inner.lock();
        map.values().map(|ids| ids.len()).sum()
    }
}

pub struct IndexManager {
    indexes: Arc<DashMap<String, Index>>,
    per_table_cache: Arc<DashMap<String, Arc<Vec<Index>>>>,
}

impl Clone for IndexManager {
    fn clone(&self) -> Self {
        Self {
            indexes: self.indexes.clone(),
            per_table_cache: self.per_table_cache.clone(),
        }
    }
}

impl std::fmt::Debug for IndexManager {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("IndexManager")
            .field("len", &self.indexes.len())
            .field("per_table_cache_len", &self.per_table_cache.len())
            .finish()
    }
}

impl IndexManager {
    pub fn new() -> Self {
        Self {
            indexes: Arc::new(DashMap::new()),
            per_table_cache: Arc::new(DashMap::new()),
        }
    }

    pub fn create_index(&self, def: IndexDef) -> Result<(), String> {
        if self.indexes.contains_key(&def.name) {
            return Err(format!("Index '{}' already exists", def.name));
        }
        let table = def.table.clone();
        let index = Index::new(def.clone());
        self.indexes.insert(def.name, index);
        self.per_table_cache.remove(&table);
        Ok(())
    }

    pub fn drop_index(&self, name: &str) -> Result<(), String> {
        match self.indexes.remove(name) {
            Some((_, removed)) => {
                self.per_table_cache.remove(&removed.def.table);
                Ok(())
            }
            None => Err(format!("Index '{}' not found", name)),
        }
    }

    pub fn has_index(&self, name: &str) -> bool {
        self.indexes.contains_key(name)
    }

    pub fn get_index(&self, name: &str) -> Option<Index> {
        self.indexes.get(name).map(|r| r.clone())
    }

    pub fn get_indexes_for_table(&self, table: &str) -> Arc<Vec<Index>> {
        if let Some(cached) = self.per_table_cache.get(table) {
            return cached.value().clone();
        }
        let collected: Vec<Index> = self
            .indexes
            .iter()
            .filter(|r| r.def.table == table)
            .map(|r| r.clone())
            .collect();
        let arc = Arc::new(collected);
        self.per_table_cache
            .insert(table.to_string(), arc.clone());
        arc
    }

    pub fn all_indexes(&self) -> Vec<Index> {
        self.indexes.iter().map(|r| r.clone()).collect()
    }

    pub fn len(&self) -> usize {
        self.indexes.len()
    }

    pub fn is_empty(&self) -> bool {
        self.indexes.is_empty()
    }

    pub fn clear(&self) {
        self.indexes.clear();
        self.per_table_cache.clear();
    }

    pub fn index_names(&self) -> Vec<String> {
        self.indexes.iter().map(|r| r.key().clone()).collect()
    }

    pub fn invalidate_table_cache(&self, table: &str) {
        self.per_table_cache.remove(table);
    }

    pub fn invalidate_all_table_cache(&self) {
        self.per_table_cache.clear();
    }
}

impl Default for IndexManager {
    fn default() -> Self {
        Self::new()
    }
}

pub struct BTree<K, V> {
    data: BTreeMap<K, V>,
}

impl<K: Ord + Clone, V: Clone> BTree<K, V> {
    #[inline]
    pub fn new() -> Self {
        Self {
            data: BTreeMap::new(),
        }
    }

    #[inline]
    pub fn insert(&mut self, key: K, value: V) -> Result<bool, String> {
        self.data.insert(key, value);
        Ok(true)
    }

    #[inline]
    pub fn search(&self, key: &K) -> Option<V> {
        self.data.get(key).cloned()
    }

    #[inline]
    pub fn delete(&mut self, key: &K) -> Result<Option<V>, String> {
        Ok(self.data.remove(key))
    }

    #[inline]
    pub fn count_keys(&self) -> usize {
        self.data.len()
    }

    #[inline]
    pub fn clear(&mut self) {
        self.data.clear();
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.data.is_empty()
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.data.len()
    }

    #[inline]
    pub fn iter(&self) -> impl Iterator<Item = (&K, &V)> {
        self.data.iter()
    }
}

impl<K: Ord + Clone, V: Clone> Default for BTree<K, V> {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_def(name: &str, table: &str, cols: &[&str], unique: bool) -> IndexDef {
        IndexDef {
            name: name.to_string(),
            table: table.to_string(),
            columns: cols.iter().map(|s| s.to_string()).collect(),
            index_type: if unique { IndexType::Unique } else { IndexType::BTree },
        }
    }

    #[test]
    fn test_index_insert_lookup() {
        let idx = Index::new(make_def("i", "t", &["id"], false));
        idx.insert(Value::Integer(1), 10).unwrap();
        idx.insert(Value::Integer(2), 20).unwrap();
        assert_eq!(idx.lookup(&Value::Integer(1)), vec![10]);
        assert_eq!(idx.lookup(&Value::Integer(2)), vec![20]);
        assert!(idx.lookup(&Value::Integer(99)).is_empty());
    }

    #[test]
    fn test_index_unique_rejects_duplicate() {
        let idx = Index::new(make_def("i", "t", &["id"], true));
        idx.insert(Value::Integer(1), 10).unwrap();
        let err = idx.insert(Value::Integer(1), 20).unwrap_err();
        assert!(err.contains("duplicate key"));
    }

    #[test]
    fn test_index_delete() {
        let idx = Index::new(make_def("i", "t", &["id"], false));
        idx.insert(Value::Integer(1), 10).unwrap();
        idx.delete(&Value::Integer(1), 10).unwrap();
        assert!(idx.lookup(&Value::Integer(1)).is_empty());
        assert!(idx.is_empty());
    }

    #[test]
    fn test_index_insert_batch() {
        let idx = Index::new(make_def("i", "t", &["id"], false));
        idx.insert_batch(&[
            (Value::Integer(1), 10),
            (Value::Integer(1), 11),
            (Value::Integer(2), 20),
        ])
        .unwrap();
        assert_eq!(idx.lookup(&Value::Integer(1)), vec![10, 11]);
        assert_eq!(idx.lookup(&Value::Integer(2)), vec![20]);
    }

    #[test]
    fn test_index_unique_batch_rejects_dup() {
        let idx = Index::new(make_def("i", "t", &["id"], true));
        let err = idx
            .insert_batch(&[
                (Value::Integer(1), 10),
                (Value::Integer(1), 11),
            ])
            .unwrap_err();
        assert!(err.contains("duplicate key in batch"));
    }

    #[test]
    fn test_index_lookup_multi() {
        let idx = Index::new(make_def("i", "t", &["id"], false));
        idx.insert(Value::Integer(1), 10).unwrap();
        idx.insert(Value::Integer(2), 20).unwrap();
        idx.insert(Value::Integer(3), 30).unwrap();
        let ids = idx.lookup_multi(&[Value::Integer(1), Value::Integer(3)]);
        assert_eq!(ids, vec![10, 30]);
    }

    #[test]
    fn test_index_key_from_row_single_column_scalar() {
        let idx = Index::new(make_def("i", "t", &["a"], false));
        let row = vec![Value::Integer(1), Value::Integer(2)];
        let key = idx.key_from_row(&row, &[Some(0)]).unwrap();
        assert_eq!(key, Value::Integer(1));
    }

    #[test]
    fn test_index_key_from_row_composite_array() {
        let idx = Index::new(make_def("i", "t", &["a", "b"], false));
        let row = vec![Value::Integer(1), Value::Integer(2), Value::Integer(3)];
        let key = idx.key_from_row(&row, &[Some(0), Some(2)]).unwrap();
        assert_eq!(
            key,
            Value::Array(vec![Value::Integer(1), Value::Integer(3)])
        );
    }

    #[test]
    fn test_index_key_from_row_null_returns_none() {
        let idx = Index::new(make_def("i", "t", &["a"], false));
        let row = vec![Value::Null];
        assert!(idx.key_from_row(&row, &[Some(0)]).is_none());
    }

    #[test]
    fn test_index_key_from_row_composite_null_returns_none() {
        let idx = Index::new(make_def("i", "t", &["a", "b"], false));
        let row = vec![Value::Integer(1), Value::Null];
        assert!(idx.key_from_row(&row, &[Some(0), Some(1)]).is_none());
    }

    #[test]
    fn test_index_manager_create_drop() {
        let m = IndexManager::new();
        m.create_index(make_def("i1", "t", &["id"], false)).unwrap();
        assert!(m.has_index("i1"));
        m.drop_index("i1").unwrap();
        assert!(!m.has_index("i1"));
    }

    #[test]
    fn test_index_manager_duplicate_create() {
        let m = IndexManager::new();
        m.create_index(make_def("i1", "t", &["id"], false)).unwrap();
        let err = m
            .create_index(make_def("i1", "t", &["id"], false))
            .unwrap_err();
        assert!(err.contains("already exists"));
    }

    #[test]
    fn test_index_manager_drop_missing() {
        let m = IndexManager::new();
        let err = m.drop_index("nope").unwrap_err();
        assert!(err.contains("not found"));
    }

    #[test]
    fn test_index_manager_per_table() {
        let m = IndexManager::new();
        m.create_index(make_def("i1", "t", &["a"], false)).unwrap();
        m.create_index(make_def("i2", "t", &["b"], false)).unwrap();
        m.create_index(make_def("i3", "u", &["a"], false)).unwrap();
        let for_t = m.get_indexes_for_table("t");
        assert_eq!(for_t.len(), 2);
        let for_u = m.get_indexes_for_table("u");
        assert_eq!(for_u.len(), 1);
    }

    #[test]
    fn test_index_manager_invalidate_cache() {
        let m = IndexManager::new();
        m.create_index(make_def("i1", "t", &["a"], false)).unwrap();
        let first = m.get_indexes_for_table("t");
        assert_eq!(first.len(), 1);
        m.create_index(make_def("i2", "t", &["b"], false)).unwrap();
        let second = m.get_indexes_for_table("t");
        assert_eq!(second.len(), 2);
    }

    #[test]
    fn test_btree_basic() {
        let mut tree: BTree<Vec<u8>, Vec<u8>> = BTree::new();
        tree.insert(b"a".to_vec(), b"1".to_vec()).unwrap();
        tree.insert(b"b".to_vec(), b"2".to_vec()).unwrap();
        assert_eq!(tree.search(&b"a".to_vec()), Some(b"1".to_vec()));
        assert_eq!(tree.count_keys(), 2);
        tree.delete(&b"a".to_vec()).unwrap();
        assert_eq!(tree.count_keys(), 1);
        tree.clear();
        assert!(tree.is_empty());
    }
}