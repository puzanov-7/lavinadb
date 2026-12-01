// src/metadata/mod.rs

pub mod store;

pub use store::{
    MetadataStore,
    MemoryMetadataStore,
    TableMetadata,
};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_trait_is_object_safe() {
        fn _check(_: Option<&dyn MetadataStore>) {}
        fn _box_it(m: MemoryMetadataStore) -> Box<dyn MetadataStore> {
            Box::new(m)
        }
        let _ = _check;
        let _ = _box_it;
    }

    #[tokio::test]
    async fn test_memory_metadata_store_basic() {
        let store = MemoryMetadataStore::new();
        store
            .create_table(
                "users",
                &[crate::sql::ast::ColumnDef {
                    name: "id".to_string(),
                    data_type: crate::sql::ast::DataType::Int,
                    constraints: vec![],
                    nullable: false,
                    default: None,
                }],
            )
            .await
            .unwrap();

        assert!(store.table_exists("users").await.unwrap());

        store.update_row_count("users", 42).await.unwrap();
        let meta = store.get_table_metadata("users").await.unwrap().unwrap();
        assert_eq!(meta.row_count, 42);

        let defs = store.get_column_defs("users").await.unwrap();
        assert_eq!(defs.len(), 1);
        assert_eq!(defs[0].name, "id");

        store.drop_table("users").await.unwrap();
        assert!(!store.table_exists("users").await.unwrap());
    }
}