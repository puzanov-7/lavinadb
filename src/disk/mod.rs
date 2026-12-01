pub mod btree_index;
pub mod storage;

pub use btree_index::{
    BTree,
    Index,
    IndexDef,
    IndexManager,
    IndexType,
};

pub use storage::{
    MemoryStorage,
    Storage,
};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_public_api_reexports() {
        fn _check_storage(_: Option<&dyn Storage>) {}
        fn _check_memory_storage(_: Option<MemoryStorage>) {}
        fn _check_index_mgr(_: Option<IndexManager>) {}
        fn _check_btree(_: Option<BTree<Vec<u8>, Vec<u8>>>) {}
    }

    #[tokio::test]
    async fn test_memory_storage_implements_storage() {
        let s = MemoryStorage::new();
        s.create_table("t", &[]).await.unwrap();
        assert!(s.table_exists("t").await.unwrap());
    }
}