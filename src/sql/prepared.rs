// ============================================================================
// src/sql/prepared.rs – MVP prepared statements
// ============================================================================
//
// Модель: `substitute_stmt` заменяет каждый `Expr::Parameter` на
// `Expr::Literal(Literal::Param(idx))`, где `idx` — 0-based позиция.
// Значения передаются через task-local `CURRENT_PARAMS`
// (см. `executor::with_current_params`). AST substitution
// выполняется ОДИН раз — в `PreparedStatement::new`.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use parking_lot::RwLock;
use tracing::{debug, info};

use crate::error::{LavinaError, Result as LavinaResult};
use crate::sql::ast::*;
use crate::sql::executor::{with_current_params, Executor, ResultSet};
use crate::sql::parser::Parser;
use crate::sql::Value;

pub const UNNAMED_STATEMENT_NAME: &str = "unnamed";

#[derive(Debug, Clone)]
pub struct ParameterDef {
    pub name: Option<String>,
    pub position: usize,
    pub data_type: Option<DataType>,
    pub nullable: bool,
}

#[derive(Debug)]
pub struct PreparedStatement {
    pub id: String,
    pub sql: String,
    pub statement: Statement,
    pub parameter_count: usize,
    pub parameter_names: Vec<String>,
    pub parameters: Vec<ParameterDef>,
    pub created_at: u64,
}

impl PreparedStatement {
    pub fn new(
        id: String,
        sql: String,
        mut statement: Statement,
        params: Vec<ParameterDef>,
    ) -> Self {
        let mut counter = 0usize;
        substitute_stmt(&mut statement, &mut counter);

        let now = now_secs();
        let parameter_names: Vec<String> = params
            .iter()
            .filter_map(|p| p.name.clone())
            .collect();

        Self {
            id,
            sql,
            statement,
            parameter_count: params.len(),
            parameter_names,
            parameters: params,
            created_at: now,
        }
    }

    pub fn get_parameter_by_name(&self, name: &str) -> Option<&ParameterDef> {
        self.parameters
            .iter()
            .find(|p| p.name.as_deref() == Some(name))
    }

    pub fn get_parameter_by_position(&self, position: usize) -> Option<&ParameterDef> {
        if position == 0 {
            return None;
        }
        self.parameters.get(position - 1)
    }
}

pub struct PreparedStatementManager {
    statements: Arc<RwLock<HashMap<String, PreparedStatement>>>,
}

impl PreparedStatementManager {
    pub fn new() -> Self {
        Self {
            statements: Arc::new(RwLock::new(HashMap::new())),
        }
    }

    // ------------------------------------------------------------------------
    // PREPARE
    // ------------------------------------------------------------------------

    pub async fn prepare_with_name(
        &self,
        name: &str,
        statement: &Statement,
        param_types: &[DataType],
    ) -> Result<(), String> {
        let is_unnamed = name == UNNAMED_STATEMENT_NAME;

        debug!("Preparing statement: {} with {} param(s)", name, param_types.len());

        if !is_unnamed {
            let statements = self.statements.read();
            if statements.contains_key(name) {
                return Err(format!("Prepared statement '{}' already exists", name));
            }
        }

        let params = extract_parameters_from_statement(statement);
        let param_count = params.len();

        if !param_types.is_empty() && param_types.len() != param_count {
            return Err(format!(
                "Parameter count mismatch: statement has {}, provided {}",
                param_count,
                param_types.len()
            ));
        }

        let mut final_params = params;
        for (i, param) in final_params.iter_mut().enumerate() {
            if let Some(dt) = param_types.get(i) {
                param.data_type = Some(dt.clone());
            }
        }

        let prepared = PreparedStatement::new(
            name.to_string(),
            format!("{:?}", statement),
            statement.clone(),
            final_params,
        );

        let mut statements = self.statements.write();
        if !is_unnamed && statements.contains_key(name) {
            return Err(format!("Prepared statement '{}' already exists", name));
        }
        statements.insert(name.to_string(), prepared);
        drop(statements);

        debug!("Prepared statement '{}' created with {} parameter(s)", name, param_count);
        Ok(())
    }

    pub async fn prepare_with_name_sql(
        &self,
        name: &str,
        sql: &str,
        param_types: &[DataType],
    ) -> Result<(), String> {
        let statement = Parser::new(sql)
            .parse_statement()
            .map_err(|e| format!("Failed to parse SQL: {}", e))?;

        let effective_name = if name.is_empty() {
            UNNAMED_STATEMENT_NAME
        } else {
            name
        };

        self.prepare_with_name(effective_name, &statement, param_types)
            .await?;

        {
            let mut statements = self.statements.write();
            if let Some(stmt) = statements.get_mut(effective_name) {
                stmt.sql = sql.to_string();
            }
        }
        Ok(())
    }

    pub async fn prepare(&self, sql: &str) -> Result<String, String> {
        debug!("Preparing statement: {}", sql);
        let statement = Parser::new(sql)
            .parse_statement()
            .map_err(|e| format!("Failed to parse SQL: {}", e))?;

        let id = format!("stmt_{}", now_secs_nanos());
        self.prepare_with_name_sql(&id, sql, &[]).await?;
        let _ = statement;
        Ok(id)
    }

    // ------------------------------------------------------------------------
    // EXECUTE
    // ------------------------------------------------------------------------

    pub async fn execute(
        &self,
        id: &str,
        params: &[Value],
    ) -> Result<Statement, String> {
        let statements = self.statements.read();
        let prepared = statements
            .get(id)
            .ok_or_else(|| format!("Prepared statement '{}' not found", id))?;

        if params.len() != prepared.parameter_count {
            return Err(format!(
                "Parameter count mismatch: expected {}, got {}",
                prepared.parameter_count,
                params.len()
            ));
        }

        Ok(prepared.statement.clone())
    }

    pub async fn execute_prepared(
        &self,
        executor: &Executor,
        id: &str,
        params: &[Value],
    ) -> LavinaResult<ResultSet> {
        let stmt = self
            .execute(id, params)
            .await
            .map_err(LavinaError::Prepared)?;

        with_current_params(params.to_vec(), executor.execute(&stmt)).await
    }

    pub async fn prepare_and_execute(
        &self,
        executor: &Executor,
        sql: &str,
        params: &[Value],
    ) -> LavinaResult<ResultSet> {
        let id = self
            .prepare(sql)
            .await
            .map_err(LavinaError::Prepared)?;

        let result = self.execute_prepared(executor, &id, params).await;

        if let Err(e) = self.deallocate(&id).await {
            tracing::warn!(
                "prepare_and_execute: deallocate('{}') failed: {}",
                id,
                e
            );
        }

        result
    }

    // ------------------------------------------------------------------------
    // DEALLOCATE
    // ------------------------------------------------------------------------

    pub async fn deallocate(&self, id: &str) -> Result<(), String> {
        debug!("Deallocating prepared statement: {}", id);
        let mut statements = self.statements.write();
        if statements.remove(id).is_none() {
            return Err(format!("Prepared statement '{}' not found", id));
        }
        info!("Deallocated prepared statement: {}", id);
        Ok(())
    }

    pub async fn deallocate_all(&self) -> Result<(), String> {
        let mut statements = self.statements.write();
        let count = statements.len();
        statements.clear();
        info!("Deallocated {} prepared statements", count);
        Ok(())
    }

    // ------------------------------------------------------------------------
    // QUERY
    // ------------------------------------------------------------------------

    pub async fn get_info(&self, id: &str) -> Result<PreparedStatement, String> {
        let statements = self.statements.read();
        statements
            .get(id)
            .map(clone_prepared)
            .ok_or_else(|| format!("Prepared statement '{}' not found", id))
    }

    pub async fn get_sql(&self, id: &str) -> Result<String, String> {
        let statements = self.statements.read();
        statements
            .get(id)
            .map(|p| p.sql.clone())
            .ok_or_else(|| format!("Prepared statement '{}' not found", id))
    }

    pub async fn list_all(&self) -> Vec<PreparedStatement> {
        let statements = self.statements.read();
        statements.values().map(clone_prepared).collect()
    }

    pub async fn exists(&self, id: &str) -> bool {
        let statements = self.statements.read();
        statements.contains_key(id)
    }
}

impl Default for PreparedStatementManager {
    fn default() -> Self {
        Self::new()
    }
}

fn clone_prepared(p: &PreparedStatement) -> PreparedStatement {
    PreparedStatement {
        id: p.id.clone(),
        sql: p.sql.clone(),
        statement: p.statement.clone(),
        parameter_count: p.parameter_count,
        parameter_names: p.parameter_names.clone(),
        parameters: p.parameters.clone(),
        created_at: p.created_at,
    }
}

// ============================================================================
// PUBLIC SUBSTITUTION HELPERS
// ============================================================================

pub fn substitute_statement_public(stmt: &mut Statement) {
    let mut counter = 0usize;
    substitute_stmt(stmt, &mut counter);
}

pub fn extract_parameters_public(stmt: &Statement) -> Vec<ParameterDef> {
    extract_parameters_from_statement(stmt)
}

// ============================================================================
// INTERNAL HELPERS
// ============================================================================

#[inline]
fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

#[inline]
fn now_secs_nanos() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos()
}

fn extract_parameters_from_statement(stmt: &Statement) -> Vec<ParameterDef> {
    let mut params = Vec::new();
    extract_params_recursive(stmt, &mut params);

    for (i, p) in params.iter_mut().enumerate() {
        p.position = i + 1;
    }
    params
}

fn extract_params_recursive(node: &Statement, params: &mut Vec<ParameterDef>) {
    match node {
        Statement::Select(select) => {
            for item in &select.columns {
                if let SelectItem::ExprWithAlias { expr, .. } = item {
                    extract_params_from_expr(expr, params);
                }
            }
            if let Some(expr) = &select.where_clause {
                extract_params_from_expr(expr, params);
            }
            for expr in &select.group_by {
                extract_params_from_expr(expr, params);
            }
            if let Some(expr) = &select.having {
                extract_params_from_expr(expr, params);
            }
            for order in &select.order_by {
                extract_params_from_expr(&order.expr, params);
            }
            for join in &select.joins {
                if let JoinCondition::On(expr) = &join.condition {
                    extract_params_from_expr(expr, params);
                }
            }
        }
        Statement::Insert(insert) => {
            for row in &insert.values {
                for expr in row {
                    extract_params_from_expr(expr, params);
                }
            }
            if let Some(returning) = &insert.returning {
                for expr in returning {
                    extract_params_from_expr(expr, params);
                }
            }
        }
        Statement::Update(update) => {
            for assign in &update.assignments {
                extract_params_from_expr(&assign.value, params);
            }
            if let Some(expr) = &update.where_clause {
                extract_params_from_expr(expr, params);
            }
            if let Some(returning) = &update.returning {
                for expr in returning {
                    extract_params_from_expr(expr, params);
                }
            }
        }
        Statement::Delete(delete) => {
            if let Some(expr) = &delete.where_clause {
                extract_params_from_expr(expr, params);
            }
            if let Some(returning) = &delete.returning {
                for expr in returning {
                    extract_params_from_expr(expr, params);
                }
            }
        }
        _ => {}
    }
}

fn extract_params_from_expr(expr: &Expr, params: &mut Vec<ParameterDef>) {
    match expr {
        Expr::Parameter { name, index } => {
            let position = index.unwrap_or(params.len() + 1);
            params.push(ParameterDef {
                name: name.clone(),
                position,
                data_type: None,
                nullable: true,
            });
        }
        Expr::BinaryOp(left, _, right) => {
            extract_params_from_expr(left, params);
            extract_params_from_expr(right, params);
        }
        Expr::Not(inner) | Expr::UnaryPlus(inner) | Expr::UnaryMinus(inner) => {
            extract_params_from_expr(inner, params);
        }
        Expr::Function { args, .. } => {
            for arg in args {
                extract_params_from_expr(arg, params);
            }
        }
        Expr::Cast(inner, _) | Expr::TryCast(inner, _) => {
            extract_params_from_expr(inner, params);
        }
        Expr::Like(left, right) | Expr::NotLike(left, right) => {
            extract_params_from_expr(left, params);
            extract_params_from_expr(right, params);
        }
        Expr::In(expr, list) | Expr::NotIn(expr, list) => {
            extract_params_from_expr(expr, params);
            for item in list {
                extract_params_from_expr(item, params);
            }
        }
        Expr::Between { expr, low, high } | Expr::NotBetween { expr, low, high } => {
            extract_params_from_expr(expr, params);
            extract_params_from_expr(low, params);
            extract_params_from_expr(high, params);
        }
        Expr::IsNull(inner)
        | Expr::IsNotNull(inner)
        | Expr::IsTrue(inner)
        | Expr::IsFalse(inner)
        | Expr::IsUnknown(inner)
        | Expr::IsNotTrue(inner)
        | Expr::IsNotFalse(inner)
        | Expr::IsNotUnknown(inner) => {
            extract_params_from_expr(inner, params);
        }
        Expr::IsDistinctFrom(l, r, _) => {
            extract_params_from_expr(l, params);
            extract_params_from_expr(r, params);
        }
        Expr::Case {
            operand,
            when_then,
            else_result,
        } => {
            if let Some(op) = operand {
                extract_params_from_expr(op, params);
            }
            for (when, then) in when_then {
                extract_params_from_expr(when, params);
                extract_params_from_expr(then, params);
            }
            if let Some(er) = else_result {
                extract_params_from_expr(er, params);
            }
        }
        _ => {}
    }
}

fn substitute_stmt(stmt: &mut Statement, counter: &mut usize) {
    match stmt {
        Statement::Select(s) => substitute_select(s, counter),
        Statement::Insert(i) => substitute_insert(i, counter),
        Statement::Update(u) => substitute_update(u, counter),
        Statement::Delete(d) => substitute_delete(d, counter),
        _ => {}
    }
}

fn substitute_select(s: &mut SelectStmt, counter: &mut usize) {
    for item in &mut s.columns {
        if let SelectItem::ExprWithAlias { expr, .. } = item {
            substitute_expr(expr, counter);
        }
    }
    if let Some(w) = &mut s.where_clause {
        substitute_expr(w, counter);
    }
    for g in &mut s.group_by {
        substitute_expr(g, counter);
    }
    if let Some(h) = &mut s.having {
        substitute_expr(h, counter);
    }
    for o in &mut s.order_by {
        substitute_expr(&mut o.expr, counter);
    }
    for join in &mut s.joins {
        if let JoinCondition::On(expr) = &mut join.condition {
            substitute_expr(expr, counter);
        }
    }
}

fn substitute_insert(i: &mut InsertStmt, counter: &mut usize) {
    for row in &mut i.values {
        for expr in row {
            substitute_expr(expr, counter);
        }
    }
    if let Some(r) = &mut i.returning {
        for expr in r {
            substitute_expr(expr, counter);
        }
    }
}

fn substitute_update(u: &mut UpdateStmt, counter: &mut usize) {
    for a in &mut u.assignments {
        substitute_expr(&mut a.value, counter);
    }
    if let Some(w) = &mut u.where_clause {
        substitute_expr(w, counter);
    }
    if let Some(r) = &mut u.returning {
        for expr in r {
            substitute_expr(expr, counter);
        }
    }
}

fn substitute_delete(d: &mut DeleteStmt, counter: &mut usize) {
    if let Some(w) = &mut d.where_clause {
        substitute_expr(w, counter);
    }
    if let Some(r) = &mut d.returning {
        for expr in r {
            substitute_expr(expr, counter);
        }
    }
}

fn substitute_expr(expr: &mut Expr, counter: &mut usize) {
    match expr {
        Expr::Parameter { index, .. } => {
            let pos = match index {
                Some(n) if *n > 0 => *n - 1,
                _ => {
                    let p = *counter;
                    *counter += 1;
                    p
                }
            };
            *expr = Expr::Literal(Literal::Param(pos));
        }
        Expr::BinaryOp(l, _, r) => {
            substitute_expr(l, counter);
            substitute_expr(r, counter);
        }
        Expr::Not(e) | Expr::UnaryPlus(e) | Expr::UnaryMinus(e) => {
            substitute_expr(e, counter);
        }
        Expr::Like(l, r) | Expr::NotLike(l, r) => {
            substitute_expr(l, counter);
            substitute_expr(r, counter);
        }
        Expr::In(e, list) | Expr::NotIn(e, list) => {
            substitute_expr(e, counter);
            for item in list {
                substitute_expr(item, counter);
            }
        }
        Expr::Between { expr, low, high } | Expr::NotBetween { expr, low, high } => {
            substitute_expr(expr, counter);
            substitute_expr(low, counter);
            substitute_expr(high, counter);
        }
        Expr::IsNull(e)
        | Expr::IsNotNull(e)
        | Expr::IsTrue(e)
        | Expr::IsFalse(e)
        | Expr::IsUnknown(e)
        | Expr::IsNotTrue(e)
        | Expr::IsNotFalse(e)
        | Expr::IsNotUnknown(e) => {
            substitute_expr(e, counter);
        }
        Expr::IsDistinctFrom(l, r, _) => {
            substitute_expr(l, counter);
            substitute_expr(r, counter);
        }
        Expr::Cast(e, _) | Expr::TryCast(e, _) => {
            substitute_expr(e, counter);
        }
        Expr::Function { args, .. } => {
            for a in args {
                substitute_expr(a, counter);
            }
        }
        Expr::Case {
            operand,
            when_then,
            else_result,
        } => {
            if let Some(op) = operand {
                substitute_expr(op, counter);
            }
            for (w, t) in when_then {
                substitute_expr(w, counter);
                substitute_expr(t, counter);
            }
            if let Some(er) = else_result {
                substitute_expr(er, counter);
            }
        }
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_extract_positional_dollar() {
        let stmt = Parser::new("SELECT * FROM t WHERE id = $1 AND v = $2")
            .parse_statement()
            .unwrap();
        let params = extract_parameters_public(&stmt);
        assert_eq!(params.len(), 2);
        assert_eq!(params[0].position, 1);
        assert_eq!(params[1].position, 2);
    }

    #[test]
    fn test_extract_question_mark() {
        let stmt = Parser::new("SELECT * FROM t WHERE id = ? AND v = ?")
            .parse_statement()
            .unwrap();
        let params = extract_parameters_public(&stmt);
        assert_eq!(params.len(), 2);
        assert!(params[0].name.is_none());
        assert!(params[1].name.is_none());
    }

    #[test]
    fn test_extract_named_colon() {
        let stmt = Parser::new("SELECT * FROM t WHERE id = :id AND v = :v")
            .parse_statement()
            .unwrap();
        let params = extract_parameters_public(&stmt);
        assert_eq!(params.len(), 2);
        assert_eq!(params[0].name.as_deref(), Some("id"));
        assert_eq!(params[1].name.as_deref(), Some("v"));
    }

    #[test]
    fn test_substitute_dollar_positions() {
        let mut stmt = Parser::new("SELECT * FROM t WHERE id = $1 AND v = $2")
            .parse_statement()
            .unwrap();
        substitute_statement_public(&mut stmt);

        fn find_params(expr: &Expr, out: &mut Vec<usize>) {
            match expr {
                Expr::Literal(Literal::Param(idx)) => out.push(*idx),
                Expr::BinaryOp(l, _, r) => {
                    find_params(l, out);
                    find_params(r, out);
                }
                _ => {}
            }
        }

        match &stmt {
            Statement::Select(sel) => {
                let mut found = Vec::new();
                find_params(sel.where_clause.as_ref().unwrap(), &mut found);
                assert_eq!(found, vec![0, 1]);
            }
            _ => panic!("expected Select"),
        }
    }

    #[test]
    fn test_substitute_question_marks_sequential() {
        let mut stmt = Parser::new("SELECT * FROM t WHERE a = ? AND b = ?")
            .parse_statement()
            .unwrap();
        substitute_statement_public(&mut stmt);

        fn find_params(expr: &Expr, out: &mut Vec<usize>) {
            match expr {
                Expr::Literal(Literal::Param(idx)) => out.push(*idx),
                Expr::BinaryOp(l, _, r) => {
                    find_params(l, out);
                    find_params(r, out);
                }
                _ => {}
            }
        }

        match &stmt {
            Statement::Select(sel) => {
                let mut found = Vec::new();
                find_params(sel.where_clause.as_ref().unwrap(), &mut found);
                assert_eq!(found, vec![0, 1]);
            }
            _ => panic!("expected Select"),
        }
    }

    #[tokio::test]
    async fn test_prepare_and_exists() {
        let mgr = PreparedStatementManager::new();
        mgr.prepare_with_name_sql("sel", "SELECT 1", &[])
            .await
            .unwrap();
        assert!(mgr.exists("sel").await);
        assert!(!mgr.exists("nonexistent").await);
    }

    #[tokio::test]
    async fn test_prepare_duplicate_fails() {
        let mgr = PreparedStatementManager::new();
        mgr.prepare_with_name_sql("sel", "SELECT 1", &[])
            .await
            .unwrap();
        let err = mgr
            .prepare_with_name_sql("sel", "SELECT 2", &[])
            .await
            .unwrap_err();
        assert!(err.contains("already exists"), "got: {}", err);
    }

    #[tokio::test]
    async fn test_unnamed_can_be_overridden() {
        let mgr = PreparedStatementManager::new();
        mgr.prepare_with_name_sql(UNNAMED_STATEMENT_NAME, "SELECT 1", &[])
            .await
            .unwrap();
        mgr.prepare_with_name_sql(UNNAMED_STATEMENT_NAME, "SELECT 2", &[])
            .await
            .unwrap();

        let info = mgr.get_info(UNNAMED_STATEMENT_NAME).await.unwrap();
        assert!(info.sql.contains("SELECT 2"), "got: {}", info.sql);
    }

    #[tokio::test]
    async fn test_deallocate() {
        let mgr = PreparedStatementManager::new();
        mgr.prepare_with_name_sql("sel", "SELECT 1", &[])
            .await
            .unwrap();
        mgr.deallocate("sel").await.unwrap();
        assert!(!mgr.exists("sel").await);

        let err = mgr.deallocate("sel").await.unwrap_err();
        assert!(err.contains("not found"), "got: {}", err);
    }

    #[tokio::test]
    async fn test_deallocate_all() {
        let mgr = PreparedStatementManager::new();
        for i in 0..5 {
            let name = format!("s{}", i);
            mgr.prepare_with_name_sql(&name, "SELECT 1", &[])
                .await
                .unwrap();
        }
        mgr.deallocate_all().await.unwrap();
        assert_eq!(mgr.list_all().await.len(), 0);
    }

    #[tokio::test]
    async fn test_execute_unknown_id() {
        let mgr = PreparedStatementManager::new();
        let err = mgr.execute("missing", &[]).await.unwrap_err();
        assert!(err.contains("not found"), "got: {}", err);
    }

    #[tokio::test]
    async fn test_execute_param_count_mismatch() {
        let mgr = PreparedStatementManager::new();
        mgr.prepare_with_name_sql("s", "SELECT * FROM t WHERE id = $1", &[])
            .await
            .unwrap();
        let err = mgr
            .execute("s", &[Value::Integer(1), Value::Integer(2)])
            .await
            .unwrap_err();
        assert!(err.contains("Parameter count mismatch"), "got: {}", err);
    }

    #[tokio::test]
    async fn test_prepare_param_count_mismatch() {
        let mgr = PreparedStatementManager::new();
        let err = mgr
            .prepare_with_name_sql(
                "s",
                "SELECT * FROM t WHERE id = $1",
                &[DataType::Int, DataType::Int],
            )
            .await
            .unwrap_err();
        assert!(err.contains("Parameter count mismatch"), "got: {}", err);
    }

    #[tokio::test]
    async fn test_list_all_and_get_sql() {
        let mgr = PreparedStatementManager::new();
        mgr.prepare_with_name_sql("s1", "SELECT 1", &[])
            .await
            .unwrap();
        mgr.prepare_with_name_sql("s2", "SELECT 2", &[])
            .await
            .unwrap();

        assert_eq!(mgr.list_all().await.len(), 2);
        assert_eq!(mgr.get_sql("s1").await.unwrap(), "SELECT 1");
    }
}