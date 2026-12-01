// src/types.rs

use std::sync::Arc;

use crate::disk::Storage;
use crate::metadata::store::MetadataStore;

pub use crate::sql::executor::{Row, ResultSet};

pub type SharedStorage = Arc<dyn Storage>;

pub type SharedMetadata = Arc<dyn MetadataStore>;

#[inline]
pub fn shared_storage<S>(storage: S) -> SharedStorage
where
    S: Storage + 'static,
{
    Arc::new(storage)
}

#[inline]
pub fn shared_metadata<M>(metadata: M) -> SharedMetadata
where
    M: MetadataStore + 'static,
{
    Arc::new(metadata)
}

#[inline]
pub fn shared_metadata_from_box(boxed: Box<dyn MetadataStore>) -> SharedMetadata {
    Arc::from(boxed)
}

#[cfg(test)]
mod tests {
    use super::*;

    use crate::disk::MemoryStorage;
    use crate::metadata::store::MemoryMetadataStore;

    fn _assert_send_sync<T: Send + Sync>() {}

    #[test]
    fn test_shared_storage_is_send_sync() {
        _assert_send_sync::<SharedStorage>();
    }

    #[test]
    fn test_shared_metadata_is_send_sync() {
        _assert_send_sync::<SharedMetadata>();
    }

    #[tokio::test]
    async fn test_shared_storage_constructs() {
        let shared: SharedStorage = shared_storage(MemoryStorage::new());
        shared.create_table("t", &[]).await.unwrap();
        assert!(shared.table_exists("t").await.unwrap());
    }

    #[tokio::test]
    async fn test_shared_metadata_constructs() {
        let shared: SharedMetadata = shared_metadata(MemoryMetadataStore::new());
        shared.create_table("t", &[]).await.unwrap();
        assert!(shared.table_exists("t").await.unwrap());
    }

    #[tokio::test]
    async fn test_shared_metadata_from_box() {
        let boxed: Box<dyn MetadataStore> = Box::new(MemoryMetadataStore::new());
        let shared: SharedMetadata = shared_metadata_from_box(boxed);
        shared.create_table("t", &[]).await.unwrap();
        assert!(shared.table_exists("t").await.unwrap());
    }

    #[test]
    fn test_row_and_resultset() {
        let row: Row = vec![crate::sql::Value::Integer(1)];
        let rs: ResultSet = vec![row.clone()];
        assert_eq!(rs.len(), 1);
        assert_eq!(rs[0], row);
    }

    #[test]
    fn test_type_alias_identity() {
        fn _check_storage(_: &Arc<dyn Storage>) {}
        fn _check_metadata(_: &Arc<dyn MetadataStore>) {}

        let s: SharedStorage = shared_storage(MemoryStorage::new());
        _check_storage(&s);

        let m: SharedMetadata = shared_metadata(MemoryMetadataStore::new());
        _check_metadata(&m);
    }
}