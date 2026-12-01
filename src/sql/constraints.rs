// src/sql/constraints.rs — MVP constraint storage and validation.
// Replaces src/sql/ddl.rs (which pulled MVCC/WAL/optimizer/triggers/
// views/savepoints).

use std::collections::HashMap;

use crate::error::{LavinaError, Result};
use crate::sql::ast::*;

#[derive(Debug, Clone, Default)]
pub struct TableConstraints {
    pub column_constraints: HashMap<String, Vec<ColumnConstraint>>,
    pub table_constraints: Vec<TableConstraint>,
}

#[derive(Debug, Clone, Default)]
pub struct ConstraintManager {
    per_table: HashMap<String, TableConstraints>,
}

impl ConstraintManager {
    pub fn new() -> Self {
        Self {
            per_table: HashMap::new(),
        }
    }

    pub fn add_column_constraint(&mut self, table: &str, column: &str, c: ColumnConstraint) {
        self.per_table
            .entry(table.to_string())
            .or_default()
            .column_constraints
            .entry(column.to_string())
            .or_default()
            .push(c);
    }

    pub fn add_table_constraint(&mut self, table: &str, c: TableConstraint) {
        self.per_table
            .entry(table.to_string())
            .or_default()
            .table_constraints
            .push(c);
    }

    pub fn get_table_constraints(&self, table: &str) -> Vec<TableConstraint> {
        self.per_table
            .get(table)
            .map(|tc| tc.table_constraints.clone())
            .unwrap_or_default()
    }

    pub fn get_column_constraints(&self, table: &str, column: &str) -> Vec<ColumnConstraint> {
        self.per_table
            .get(table)
            .and_then(|tc| tc.column_constraints.get(column))
            .cloned()
            .unwrap_or_default()
    }

    pub fn has_not_null(&self, table: &str, column: &str) -> bool {
        self.get_column_constraints(table, column)
            .iter()
            .any(|c| matches!(c, ColumnConstraint::NotNull))
    }

    pub fn has_unique(&self, table: &str, column: &str) -> bool {
        self.get_column_constraints(table, column)
            .iter()
            .any(|c| matches!(c, ColumnConstraint::Unique))
    }

    pub fn is_primary_key(&self, table: &str, column: &str) -> bool {
        if self
            .get_column_constraints(table, column)
            .iter()
            .any(|c| matches!(c, ColumnConstraint::PrimaryKey))
        {
            return true;
        }
        self.get_table_constraints(table).iter().any(|c| {
            if let TableConstraint::PrimaryKey { columns, .. } = c {
                columns.iter().any(|col| col == column)
            } else {
                false
            }
        })
    }

    pub fn validate_value(&self, table: &str, column: &str, value: &Value) -> Result<()> {
        if self.has_not_null(table, column) && value.is_null() {
            return Err(LavinaError::Constraint(format!(
                "Column '{}.{}' cannot be NULL",
                table, column
            )));
        }
        Ok(())
    }

    pub fn get_default_value(&self, table: &str, column: &str) -> Option<Value> {
        self.get_column_constraints(table, column)
            .iter()
            .find_map(|c| {
                if let ColumnConstraint::Default(expr) = c {
                    if let Expr::Literal(lit) = expr {
                        match lit {
                            Literal::Number(n) => Some(Value::Integer(*n)),
                            Literal::Float(f) => Some(Value::Float(*f)),
                            Literal::String(s) => Some(Value::String(s.clone())),
                            Literal::Boolean(b) => Some(Value::Boolean(*b)),
                            Literal::Null => Some(Value::Null),
                            Literal::Param(_) => None,
                        }
                    } else {
                        None
                    }
                } else {
                    None
                }
            })
    }

    pub fn table_constraints_mut(&mut self, table: &str) -> Option<&mut Vec<TableConstraint>> {
        self.per_table
            .get_mut(table)
            .map(|tc| &mut tc.table_constraints)
    }

    pub fn drop_table_constraints(&mut self, table: &str) {
        self.per_table.remove(table);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_not_null_violation() {
        let mut cm = ConstraintManager::new();
        cm.add_column_constraint("t", "id", ColumnConstraint::NotNull);

        assert!(cm.has_not_null("t", "id"));
        assert!(!cm.has_not_null("t", "name"));

        assert!(cm.validate_value("t", "id", &Value::Null).is_err());
        assert!(cm.validate_value("t", "id", &Value::Integer(1)).is_ok());
    }

    #[test]
    fn test_unique_per_column() {
        let mut cm = ConstraintManager::new();
        cm.add_column_constraint("t", "email", ColumnConstraint::Unique);

        assert!(cm.has_unique("t", "email"));
        assert!(!cm.has_unique("t", "id"));
    }

    #[test]
    fn test_pk_via_column_constraint() {
        let mut cm = ConstraintManager::new();
        cm.add_column_constraint("t", "id", ColumnConstraint::PrimaryKey);

        assert!(cm.is_primary_key("t", "id"));
        assert!(!cm.is_primary_key("t", "name"));
    }

    #[test]
    fn test_pk_via_table_constraint() {
        let mut cm = ConstraintManager::new();
        cm.add_table_constraint(
            "t",
            TableConstraint::PrimaryKey {
                name: None,
                columns: vec!["a".into(), "b".into()],
            },
        );

        assert!(cm.is_primary_key("t", "a"));
        assert!(cm.is_primary_key("t", "b"));
        assert!(!cm.is_primary_key("t", "c"));
    }

    #[test]
    fn test_get_default_value() {
        let mut cm = ConstraintManager::new();
        cm.add_column_constraint(
            "t",
            "x",
            ColumnConstraint::Default(Expr::Literal(Literal::Number(42))),
        );

        assert_eq!(
            cm.get_default_value("t", "x"),
            Some(Value::Integer(42))
        );
        assert_eq!(cm.get_default_value("t", "y"), None);
    }

    #[test]
    fn test_drop_table_constraints() {
        let mut cm = ConstraintManager::new();
        cm.add_column_constraint("t", "id", ColumnConstraint::NotNull);
        assert!(cm.has_not_null("t", "id"));

        cm.drop_table_constraints("t");
        assert!(!cm.has_not_null("t", "id"));
    }

    #[test]
    fn test_get_table_constraints() {
        let mut cm = ConstraintManager::new();
        cm.add_table_constraint(
            "t",
            TableConstraint::Unique {
                name: Some("uq".into()),
                columns: vec!["a".into()],
            },
        );

        let list = cm.get_table_constraints("t");
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].name(), Some("uq"));
        assert_eq!(list[0].columns(), vec!["a".to_string()]);
    }
}