#![cfg_attr(docsrs, feature(doc_cfg))]

pub mod config;
pub mod database;
pub mod disk;
pub mod error;
pub mod metadata;
pub mod sql;
pub mod types;

pub use config::LavinaConfig;

pub use database::{Database, DatabaseStats, OpenMode, Session};

pub use disk::{MemoryStorage, Storage};

pub use error::{LavinaError, Result};

pub use metadata::{MemoryMetadataStore, MetadataStore, TableMetadata};

pub use sql::functions::{
    AggregateFunction, AggregateManager, AggregateState, FunctionRegistry, ScalarFunction,
};

pub use sql::logic_3vl::{
    eval_3vl_and, eval_3vl_null, eval_3vl_or, eval_3vl_propagate, propagates_null,
};

pub use sql::prepared::{
    ParameterDef, PreparedStatement, PreparedStatementManager, UNNAMED_STATEMENT_NAME,
};

pub use sql::{
    Executor, Lexer, Parser, ResultSet, Row, SqlDialect, Statement, Token, TokenKind, Value,
};

pub use types::{shared_metadata, shared_storage, SharedMetadata, SharedStorage};

pub const VERSION: &str = env!("CARGO_PKG_VERSION");

pub mod prelude {
    pub use crate::config::LavinaConfig;
    pub use crate::database::{Database, DatabaseStats, OpenMode, Session};
    pub use crate::error::{LavinaError, Result};
    pub use crate::sql::{Executor, Parser, Statement, Value};
    pub use crate::types::{shared_metadata, shared_storage, SharedMetadata, SharedStorage};
    pub use crate::VERSION;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn version_is_semver() {
        assert!(!VERSION.is_empty());
        assert!(VERSION.contains('.'));
    }
}