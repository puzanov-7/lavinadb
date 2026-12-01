use std::io;
use thiserror::Error;

#[derive(Error, Debug, Clone)]
pub enum LavinaError {
    #[error("I/O error: {0}")]
    Io(String),

    #[error("SQL parse error: {0}")]
    Parse(String),

    #[error("Storage error: {0}")]
    Storage(String),

    #[error("Metadata error: {0}")]
    Metadata(String),

    #[error("Index error: {0}")]
    Index(String),

    #[error("Constraint violation: {0}")]
    Constraint(String),

    #[error("Transaction error: {0}")]
    Transaction(String),

    #[error("Execution error: {0}")]
    Execution(String),

    #[error("Join error: {0}")]
    Join(String),

    #[error("Prepared statement error: {0}")]
    Prepared(String),

    #[error("Config error: {0}")]
    Config(String),

    #[error("Internal error: {0}")]
    Internal(String),

    #[error("Not implemented: {0}")]
    NotImplemented(String),

    #[error("Other error: {0}")]
    Other(String),
}

impl LavinaError {
    pub fn table_already_exists(table: &str) -> Self {
        LavinaError::Metadata(format!("Table '{}' already exists", table))
    }

    pub fn table_not_found(table: &str) -> Self {
        LavinaError::Metadata(format!("Table '{}' not found", table))
    }

    pub fn column_not_found(column: &str) -> Self {
        LavinaError::Metadata(format!("Column '{}' not found", column))
    }

    pub fn constraint_violation(msg: &str) -> Self {
        LavinaError::Constraint(msg.to_string())
    }

    pub fn syntax_error(msg: &str) -> Self {
        LavinaError::Parse(msg.to_string())
    }

    pub fn unsupported(msg: &str) -> Self {
        LavinaError::NotImplemented(msg.to_string())
    }

    #[inline]
    pub fn is_retriable(&self) -> bool {
        matches!(self, LavinaError::Transaction(_))
    }
}

impl From<io::Error> for LavinaError {
    fn from(err: io::Error) -> Self {
        LavinaError::Io(err.to_string())
    }
}

impl From<&str> for LavinaError {
    fn from(msg: &str) -> Self {
        LavinaError::Other(msg.to_string())
    }
}

impl From<String> for LavinaError {
    fn from(msg: String) -> Self {
        LavinaError::Other(msg)
    }
}

impl From<tokio::task::JoinError> for LavinaError {
    fn from(err: tokio::task::JoinError) -> Self {
        LavinaError::Internal(format!("Task join error: {}", err))
    }
}

impl From<LavinaError> for String {
    fn from(err: LavinaError) -> Self {
        err.to_string()
    }
}

pub type Result<T> = std::result::Result<T, LavinaError>;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_table_already_exists() {
        let err = LavinaError::table_already_exists("users");
        assert!(err.to_string().contains("users"));
        assert!(matches!(err, LavinaError::Metadata(_)));
    }

    #[test]
    fn test_table_not_found() {
        let err = LavinaError::table_not_found("orders");
        assert!(matches!(err, LavinaError::Metadata(_)));
        assert!(err.to_string().contains("orders"));
    }

    #[test]
    fn test_column_not_found() {
        let err = LavinaError::column_not_found("id");
        assert!(matches!(err, LavinaError::Metadata(_)));
    }

    #[test]
    fn test_constraint_violation() {
        let err = LavinaError::constraint_violation("dup key");
        assert!(matches!(err, LavinaError::Constraint(_)));
        assert!(err.to_string().contains("dup key"));
    }

    #[test]
    fn test_syntax_error() {
        let err = LavinaError::syntax_error("bad sql");
        assert!(matches!(err, LavinaError::Parse(_)));
    }

    #[test]
    fn test_unsupported() {
        let err = LavinaError::unsupported("MERGE");
        assert!(matches!(err, LavinaError::NotImplemented(_)));
        assert!(err.to_string().contains("MERGE"));
    }

    #[test]
    fn test_io_error_conversion() {
        let io_err = io::Error::new(io::ErrorKind::NotFound, "file not found");
        let err: LavinaError = io_err.into();
        assert!(matches!(err, LavinaError::Io(_)));
        assert!(err.to_string().contains("file not found"));
    }

    #[test]
    fn test_from_str() {
        let err: LavinaError = "raw message".into();
        assert!(matches!(err, LavinaError::Other(_)));
        assert_eq!(err.to_string(), "Other error: raw message");
    }

    #[test]
    fn test_from_string() {
        let err: LavinaError = String::from("owned").into();
        assert!(matches!(err, LavinaError::Other(_)));
    }

    #[test]
    fn test_to_string() {
        let err = LavinaError::Storage("disk full".to_string());
        let s: String = err.into();
        assert!(s.contains("disk full"));
        assert!(s.contains("Storage error"));
    }

    #[test]
    fn test_is_retriable() {
        assert!(LavinaError::Transaction("x".into()).is_retriable());
        assert!(!LavinaError::Storage("y".into()).is_retriable());
        assert!(!LavinaError::Constraint("c".into()).is_retriable());
    }

    #[test]
    fn test_display_all_variants() {
        let cases: Vec<LavinaError> = vec![
            LavinaError::Io("io".into()),
            LavinaError::Parse("parse".into()),
            LavinaError::Storage("storage".into()),
            LavinaError::Metadata("meta".into()),
            LavinaError::Index("idx".into()),
            LavinaError::Constraint("ck".into()),
            LavinaError::Transaction("tx".into()),
            LavinaError::Execution("exec".into()),
            LavinaError::Join("join".into()),
            LavinaError::Prepared("prep".into()),
            LavinaError::Config("cfg".into()),
            LavinaError::Internal("int".into()),
            LavinaError::NotImplemented("nope".into()),
            LavinaError::Other("other".into()),
        ];
        for e in cases {
            assert!(!e.to_string().is_empty());
        }
    }

    #[test]
    fn test_question_mark_lavina_to_string() {
        fn inner() -> Result<(), LavinaError> {
            Err(LavinaError::Storage("inner failed".to_string()))
        }
        fn outer() -> Result<(), String> {
            inner()?;
            Ok(())
        }
        let result = outer();
        assert!(result.is_err());
        assert!(result.unwrap_err().contains("inner failed"));
    }
}