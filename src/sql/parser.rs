// ============================================================================
// src/sql/parser.rs – MVP parser
// ============================================================================

use crate::sql::ast::*;
use crate::sql::lexer::Lexer;
use crate::sql::tokens::{Token, TokenKind};
use std::collections::HashMap;
use tracing::debug;

type ParseResult<T> = Result<T, String>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SqlDialect {
    Standard,
    PostgreSQL,
    MySQL,
    SQLite,
    ANSI,
}

impl Default for SqlDialect {
    fn default() -> Self {
        Self::PostgreSQL
    }
}

#[derive(Debug, Clone)]
struct ParserState {
    table_aliases: HashMap<String, String>,
    dialect: SqlDialect,
}

impl ParserState {
    fn new(dialect: SqlDialect) -> Self {
        Self {
            table_aliases: HashMap::new(),
            dialect,
        }
    }

    fn push_alias(&mut self, alias: String, original: String) {
        self.table_aliases.insert(alias, original);
    }
}

pub struct Parser {
    tokens: Vec<Token>,
    pos: usize,
    state: ParserState,
    debug: bool,
}

impl Parser {
    pub fn new(sql: &str) -> Self {
        Self::with_dialect(sql, SqlDialect::default())
    }

    pub fn with_dialect(sql: &str, dialect: SqlDialect) -> Self {
        let mut lexer = Lexer::new(sql);
        let tokens = lexer.tokenize();
        Self {
            tokens,
            pos: 0,
            state: ParserState::new(dialect),
            debug: false,
        }
    }

    pub fn with_debug(mut self, debug: bool) -> Self {
        self.debug = debug;
        self
    }

    pub fn reset(&mut self) {
        self.pos = 0;
        self.state = ParserState::new(self.state.dialect);
    }

    // ------------------------------------------------------------------------
    // TOKEN HELPERS
    // ------------------------------------------------------------------------

    fn current_token(&self) -> Option<&Token> {
        self.tokens.get(self.pos)
    }

    fn peek_token(&self) -> Option<&Token> {
        self.tokens.get(self.pos + 1)
    }

    fn is_current(&self, kind: TokenKind) -> bool {
        self.current_token().map(|t| t.kind == kind).unwrap_or(false)
    }

    fn is_comma(&self) -> bool {
        self.is_current(TokenKind::Comma)
    }

    fn is_star(&self) -> bool {
        self.is_current(TokenKind::Star)
    }

    fn is_keyword(&self, keyword: &str) -> bool {
        if let Some(token) = self.current_token() {
            if let TokenKind::Keyword(ref kw) = &token.kind {
                return kw.eq_ignore_ascii_case(keyword);
            }
        }
        false
    }

    fn is_next_keyword(&self, keyword: &str) -> bool {
        if let Some(token) = self.peek_token() {
            if let TokenKind::Keyword(ref kw) = &token.kind {
                return kw.eq_ignore_ascii_case(keyword);
            }
        }
        false
    }

    fn is_identifier_ci(&self, name: &str) -> bool {
        if let Some(token) = self.current_token() {
            if let TokenKind::Identifier(ref id) = &token.kind {
                return id.eq_ignore_ascii_case(name);
            }
        }
        false
    }

    fn is_next_identifier_ci(&self, name: &str) -> bool {
        if let Some(token) = self.peek_token() {
            if let TokenKind::Identifier(ref id) = &token.kind {
                return id.eq_ignore_ascii_case(name);
            }
        }
        false
    }

    fn advance(&mut self) -> Option<Token> {
        let token = self.tokens.get(self.pos).cloned();
        self.pos += 1;
        if self.debug {
            debug!("[PARSER] advance to {}", self.pos);
        }
        token
    }

    fn expect(&mut self, kind: TokenKind) -> ParseResult<Token> {
        if let Some(token) = self.current_token() {
            if token.kind == kind {
                return Ok(self.advance().unwrap());
            }
        }
        Err(format!(
            "Expected {:?}, found {:?} at position {}",
            kind,
            self.current_token().map(|t| &t.kind),
            self.pos
        ))
    }

    fn expect_keyword(&mut self, keyword: &str) -> ParseResult<()> {
        if self.is_keyword(keyword) {
            self.advance();
            Ok(())
        } else {
            Err(format!(
                "Expected keyword {}, found {:?}",
                keyword,
                self.current_token()
            ))
        }
    }

    fn expect_identifier(&mut self) -> ParseResult<String> {
        if let Some(token) = &self.current_token() {
            if let TokenKind::Identifier(ref name) = &token.kind {
                let result = name.to_lowercase();
                self.advance();
                return Ok(result);
            }
            if let TokenKind::Keyword(ref name) = &token.kind {
                let result = name.to_lowercase();
                self.advance();
                return Ok(result);
            }
            if let TokenKind::QuotedIdentifier(ref name) = &token.kind {
                let result = name.clone();
                self.advance();
                return Ok(result);
            }
        }
        Err(format!(
            "Expected identifier, found {:?}",
            self.current_token()
        ))
    }

    fn is_end(&self) -> bool {
        self.pos >= self.tokens.len()
    }

    fn debug_log(&self, msg: &str) {
        if self.debug {
            debug!("[PARSER] {} at position {}", msg, self.pos);
        }
    }

    // ------------------------------------------------------------------------
    // STATEMENT DISPATCH
    // ------------------------------------------------------------------------

    pub fn parse_statement(&mut self) -> ParseResult<Statement> {
        if self.tokens.is_empty() {
            return Err("empty statement".to_string());
        }
        let stmt = self.parse_statement_internal()?;
        if self.is_current(TokenKind::Semicolon) {
            self.advance();
        }
        if !self.is_end() {
            return Err(format!(
                "Unexpected token after statement: {:?}",
                self.current_token()
            ));
        }
        Ok(stmt)
    }

    pub fn parse_statements(&mut self) -> ParseResult<Vec<Statement>> {
        let mut statements = Vec::new();
        while !self.is_end() {
            if self.is_current(TokenKind::Semicolon) {
                self.advance();
                continue;
            }
            let stmt = self.parse_statement_internal()?;
            statements.push(stmt);
            if self.is_current(TokenKind::Semicolon) {
                self.advance();
            }
        }
        Ok(statements)
    }

    fn parse_statement_internal(&mut self) -> ParseResult<Statement> {
        if self.debug {
            debug!("[PARSER] parse_statement_internal");
        }

        let token = self
            .current_token()
            .ok_or_else(|| "Unexpected end of input".to_string())?;

        match &token.kind {
            TokenKind::Keyword(kw) => match kw.as_str() {
                "SELECT" => self.parse_select().map(Statement::Select),
                "INSERT" => self.parse_insert().map(Statement::Insert),
                "UPDATE" => self.parse_update().map(Statement::Update),
                "DELETE" => self.parse_delete().map(Statement::Delete),
                "CREATE" => self.parse_create(),
                "DROP" => self.parse_drop(),
                "BEGIN" | "START" => self.parse_begin().map(Statement::Begin),
                "COMMIT" => self.parse_commit().map(Statement::Commit),
                "ROLLBACK" => self.parse_rollback().map(Statement::Rollback),
                _ => Err(format!("Unsupported statement: {}", kw)),
            },
            TokenKind::Identifier(_) => Err("Expected statement keyword".to_string()),
            _ => Err(format!("Unexpected token: {:?}", token.kind)),
        }
    }

    // ------------------------------------------------------------------------
    // SELECT
    // ------------------------------------------------------------------------

    fn parse_select(&mut self) -> ParseResult<SelectStmt> {
        self.debug_log("parse_select");
        self.expect_keyword("SELECT")?;

        let mut distinct = false;
        if self.is_keyword("DISTINCT") {
            self.advance();
            distinct = true;
        } else if self.is_keyword("ALL") {
            self.advance();
        }

        let columns = self.parse_select_columns()?;

        let from = if self.is_keyword("FROM") {
            self.advance();
            self.parse_from_clause()?
        } else {
            Vec::new()
        };

        let joins = if self.is_join_start() {
            self.parse_join_clause()?
        } else {
            Vec::new()
        };

        let where_clause = if self.is_keyword("WHERE") {
            self.advance();
            Some(self.parse_expr()?)
        } else {
            None
        };

        let group_by = if self.is_keyword("GROUP") {
            self.advance();
            self.expect_keyword("BY")?;
            let mut groups = Vec::new();
            loop {
                groups.push(self.parse_expr()?);
                if !self.is_comma() {
                    break;
                }
                self.advance();
            }
            groups
        } else {
            Vec::new()
        };

        let having = if self.is_keyword("HAVING") {
            self.advance();
            Some(self.parse_expr()?)
        } else {
            None
        };

        let order_by = if self.is_keyword("ORDER") {
            self.advance();
            self.expect_keyword("BY")?;
            let mut orders = Vec::new();
            loop {
                let expr = self.parse_expr()?;
                let asc = if self.is_keyword("ASC") {
                    self.advance();
                    true
                } else if self.is_keyword("DESC") {
                    self.advance();
                    false
                } else {
                    true
                };
                let nulls_first = if self.is_keyword("NULLS") {
                    self.advance();
                    if self.is_keyword("FIRST") {
                        self.advance();
                        true
                    } else {
                        self.expect_keyword("LAST")?;
                        false
                    }
                } else {
                    !asc
                };
                orders.push(OrderByExpr {
                    expr,
                    asc,
                    nulls_first,
                });
                if !self.is_comma() {
                    break;
                }
                self.advance();
            }
            orders
        } else {
            Vec::new()
        };

        let limit = if self.is_keyword("LIMIT") {
            self.advance();
            if self.is_keyword("ALL") {
                self.advance();
                None
            } else {
                let expr = self.parse_expr()?;
                match expr {
                    Expr::Literal(Literal::Number(n)) => Some(n as u64),
                    _ => return Err("LIMIT expects integer literal".to_string()),
                }
            }
        } else {
            None
        };

        let offset = if self.is_keyword("OFFSET") {
            self.advance();
            let expr = self.parse_expr()?;
            if self.is_keyword("ROW") || self.is_keyword("ROWS") {
                self.advance();
            }
            match expr {
                Expr::Literal(Literal::Number(n)) => Some(n as u64),
                _ => return Err("OFFSET expects integer literal".to_string()),
            }
        } else {
            None
        };

        Ok(SelectStmt {
            distinct,
            columns,
            from,
            joins,
            where_clause,
            group_by,
            having,
            order_by,
            limit,
            offset,
        })
    }

    fn parse_select_columns(&mut self) -> ParseResult<Vec<SelectItem>> {
        self.debug_log("parse_select_columns");
        let mut columns = Vec::new();

        if self.is_star() {
            self.advance();
            columns.push(SelectItem::Star);
            return Ok(columns);
        }

        loop {
            let expr = self.parse_expr()?;

            let alias = if self.is_keyword("AS") {
                self.advance();
                Some(self.expect_identifier()?)
            } else if let Some(TokenKind::Identifier(name)) =
                self.current_token().map(|t| &t.kind)
            {
                let alias_name = name.to_lowercase();
                self.advance();
                Some(alias_name)
            } else {
                None
            };

            columns.push(SelectItem::ExprWithAlias { expr, alias });

            if self.is_comma() {
                self.advance();
                if self.is_star() {
                    self.advance();
                    columns.push(SelectItem::Star);
                }
                continue;
            }
            break;
        }

        Ok(columns)
    }

    fn is_join_start(&self) -> bool {
        self.is_keyword("JOIN")
            || self.is_keyword("INNER")
            || self.is_keyword("LEFT")
            || self.is_keyword("RIGHT")
            || self.is_keyword("FULL")
            || self.is_keyword("CROSS")
            || self.is_keyword("NATURAL")
    }

    fn parse_from_clause(&mut self) -> ParseResult<Vec<TableFactor>> {
        let mut tables = Vec::new();
        loop {
            tables.push(self.parse_table_factor()?);
            if self.is_comma() {
                self.advance();
                continue;
            }
            break;
        }
        Ok(tables)
    }

    fn parse_table_factor(&mut self) -> ParseResult<TableFactor> {
        let name = self.expect_identifier()?;
        let alias = self.parse_table_alias()?;
        if let Some(ref a) = alias {
            self.state.push_alias(a.clone(), name.clone());
        }
        Ok(TableFactor::Table { name, alias })
    }

    fn parse_table_alias(&mut self) -> ParseResult<Option<String>> {
        if self.is_keyword("AS") {
            self.advance();
            return Ok(Some(self.expect_identifier()?));
        }

        if let Some(TokenKind::Identifier(name)) = self.current_token().map(|t| &t.kind) {
            if let Some(next) = self.peek_token() {
                let is_alias_like = matches!(next.kind, TokenKind::Comma)
                    || matches!(next.kind, TokenKind::Eof)
                    || matches!(next.kind, TokenKind::Semicolon)
                    || matches!(next.kind, TokenKind::RParen)
                    || next.kind.is_join_keyword();
                if is_alias_like {
                    let alias_name = name.to_lowercase();
                    self.advance();
                    return Ok(Some(alias_name));
                }
            }
        }
        Ok(None)
    }

    fn parse_join_clause(&mut self) -> ParseResult<Vec<Join>> {
        let mut joins = Vec::new();

        while !self.is_end() {
            let is_natural = self.is_keyword("NATURAL");
            if is_natural {
                self.advance();
            }

            let join_type = if self.is_keyword("JOIN") {
                self.advance();
                JoinType::Inner
            } else if self.is_keyword("INNER") {
                self.advance();
                self.expect_keyword("JOIN")?;
                JoinType::Inner
            } else if self.is_keyword("LEFT") {
                self.advance();
                if self.is_keyword("OUTER") {
                    self.advance();
                }
                self.expect_keyword("JOIN")?;
                JoinType::LeftOuter
            } else if self.is_keyword("RIGHT") {
                self.advance();
                if self.is_keyword("OUTER") {
                    self.advance();
                }
                self.expect_keyword("JOIN")?;
                JoinType::RightOuter
            } else if self.is_keyword("FULL") {
                self.advance();
                if self.is_keyword("OUTER") {
                    self.advance();
                }
                self.expect_keyword("JOIN")?;
                JoinType::FullOuter
            } else if self.is_keyword("CROSS") {
                self.advance();
                self.expect_keyword("JOIN")?;
                JoinType::Cross
            } else {
                break;
            };

            let table = self.parse_table_factor()?;

            let condition = if is_natural {
                JoinCondition::None
            } else if self.is_keyword("ON") {
                self.advance();
                JoinCondition::On(self.parse_expr()?)
            } else if self.is_keyword("USING") {
                self.advance();
                self.expect(TokenKind::LParen)?;
                let mut using = Vec::new();
                loop {
                    using.push(self.expect_identifier()?);
                    if !self.is_comma() {
                        break;
                    }
                    self.advance();
                }
                self.expect(TokenKind::RParen)?;
                JoinCondition::Using(using)
            } else if matches!(join_type, JoinType::Cross) {
                JoinCondition::None
            } else {
                return Err("Expected ON or USING for JOIN".to_string());
            };

            joins.push(Join {
                relation: table,
                join_type,
                condition,
                natural: is_natural,
            });

            if !self.is_join_start() {
                break;
            }
        }

        Ok(joins)
    }

    // ------------------------------------------------------------------------
    // CREATE / DROP
    // ------------------------------------------------------------------------

    fn parse_create(&mut self) -> ParseResult<Statement> {
        self.advance();

        if self.is_keyword("UNIQUE") && self.is_next_keyword("INDEX") {
            return self.parse_create_index_unique(true).map(Statement::CreateIndex);
        }

        if self.is_keyword("INDEX") {
            return self.parse_create_index_unique(false).map(Statement::CreateIndex);
        }

        if self.is_keyword("TABLE") {
            self.advance();
            return self.parse_create_table().map(Statement::CreateTable);
        }

        Err("Expected TABLE or INDEX after CREATE".to_string())
    }

    fn parse_create_table(&mut self) -> ParseResult<CreateTableStmt> {
        let if_not_exists = if self.is_keyword("IF") {
            self.advance();
            self.expect_keyword("NOT")?;
            self.expect_keyword("EXISTS")?;
            true
        } else {
            false
        };

        let name = self.expect_identifier()?;

        self.expect(TokenKind::LParen)?;
        let mut columns = Vec::new();
        let mut constraints = Vec::new();

        loop {
            if self.is_current(TokenKind::RParen) {
                break;
            }

            let is_table_constraint = self.is_keyword("CONSTRAINT")
                || self.is_keyword("PRIMARY")
                || self.is_keyword("UNIQUE")
                || self.is_keyword("CHECK");

            if is_table_constraint {
                constraints.push(self.parse_table_constraint()?);
            } else {
                columns.push(self.parse_column_def()?);
            }

            if self.is_comma() {
                self.advance();
                continue;
            }
            break;
        }

        self.expect(TokenKind::RParen)?;

        Ok(CreateTableStmt {
            name,
            columns,
            constraints,
            if_not_exists,
        })
    }

    fn parse_column_def(&mut self) -> ParseResult<ColumnDef> {
        let name = self.expect_identifier()?;
        let data_type = self.parse_data_type()?;

        let mut constraints = Vec::new();
        loop {
            if self.is_keyword("NOT") {
                self.advance();
                self.expect_keyword("NULL")?;
                constraints.push(ColumnConstraint::NotNull);
            } else if self.is_keyword("NULL") {
                self.advance();
                constraints.push(ColumnConstraint::Nullable);
            } else if self.is_keyword("UNIQUE") {
                self.advance();
                constraints.push(ColumnConstraint::Unique);
            } else if self.is_keyword("PRIMARY") {
                self.advance();
                self.expect_keyword("KEY")?;
                constraints.push(ColumnConstraint::PrimaryKey);
            } else if self.is_keyword("DEFAULT") {
                self.advance();
                let default_value = self.parse_expr()?;
                constraints.push(ColumnConstraint::Default(default_value));
            } else if self.is_keyword("CHECK") {
                self.advance();
                self.expect(TokenKind::LParen)?;
                let check_expr = self.parse_expr()?;
                self.expect(TokenKind::RParen)?;
                constraints.push(ColumnConstraint::Check(check_expr));
            } else {
                break;
            }
        }

        let has_not_null = constraints
            .iter()
            .any(|c| matches!(c, ColumnConstraint::NotNull));
        let has_explicit_nullable = constraints
            .iter()
            .any(|c| matches!(c, ColumnConstraint::Nullable));
        let nullable = !has_not_null || has_explicit_nullable;

        let default = constraints.iter().find_map(|c| {
            if let ColumnConstraint::Default(expr) = c {
                Some(expr.clone())
            } else {
                None
            }
        });

        Ok(ColumnDef {
            name,
            data_type,
            constraints,
            nullable,
            default,
        })
    }

    fn parse_table_constraint(&mut self) -> ParseResult<TableConstraint> {
        let name = if self.is_keyword("CONSTRAINT") {
            self.advance();
            Some(self.expect_identifier()?)
        } else {
            None
        };

        if self.is_keyword("PRIMARY") {
            self.advance();
            self.expect_keyword("KEY")?;
            self.expect(TokenKind::LParen)?;
            let mut cols = Vec::new();
            loop {
                cols.push(self.expect_identifier()?);
                if !self.is_comma() {
                    break;
                }
                self.advance();
            }
            self.expect(TokenKind::RParen)?;
            Ok(TableConstraint::PrimaryKey { name, columns: cols })
        } else if self.is_keyword("UNIQUE") {
            self.advance();
            self.expect(TokenKind::LParen)?;
            let mut cols = Vec::new();
            loop {
                cols.push(self.expect_identifier()?);
                if !self.is_comma() {
                    break;
                }
                self.advance();
            }
            self.expect(TokenKind::RParen)?;
            Ok(TableConstraint::Unique { name, columns: cols })
        } else if self.is_keyword("CHECK") {
            self.advance();
            self.expect(TokenKind::LParen)?;
            let expr = self.parse_expr()?;
            self.expect(TokenKind::RParen)?;
            Ok(TableConstraint::Check {
                name,
                expression: expr,
            })
        } else {
            Err("Expected PRIMARY KEY, UNIQUE, or CHECK".to_string())
        }
    }

    fn parse_create_index_unique(&mut self, unique: bool) -> ParseResult<CreateIndexStmt> {
        if unique {
            self.expect_keyword("UNIQUE")?;
        }
        self.expect_keyword("INDEX")?;

        let if_not_exists = if self.is_keyword("IF") {
            self.advance();
            self.expect_keyword("NOT")?;
            self.expect_keyword("EXISTS")?;
            true
        } else {
            false
        };

        let name = self.expect_identifier()?;
        self.expect_keyword("ON")?;
        let table = self.expect_identifier()?;

        self.expect(TokenKind::LParen)?;
        let mut columns = Vec::new();
        loop {
            columns.push(self.expect_identifier()?);
            if self.is_keyword("ASC") || self.is_keyword("DESC") {
                self.advance();
            }
            if !self.is_comma() {
                break;
            }
            self.advance();
        }
        self.expect(TokenKind::RParen)?;

        Ok(CreateIndexStmt {
            name,
            table,
            columns,
            unique,
            if_not_exists,
        })
    }

    fn parse_drop(&mut self) -> ParseResult<Statement> {
        self.advance();

        if self.is_keyword("TABLE") {
            self.advance();
            let if_exists = self.parse_if_exists()?;
            let name = self.expect_identifier()?;
            return Ok(Statement::DropTable(DropTableStmt { name, if_exists }));
        }

        if self.is_keyword("INDEX") {
            self.advance();
            let if_exists = self.parse_if_exists()?;
            let name = self.expect_identifier()?;
            return Ok(Statement::DropIndex(DropIndexStmt { name, if_exists }));
        }

        Err("Expected TABLE or INDEX after DROP".to_string())
    }

    fn parse_if_exists(&mut self) -> ParseResult<bool> {
        if self.is_keyword("IF") {
            self.advance();
            self.expect_keyword("EXISTS")?;
            Ok(true)
        } else {
            Ok(false)
        }
    }

    // ------------------------------------------------------------------------
    // DATA TYPE
    // ------------------------------------------------------------------------

    fn parse_data_type(&mut self) -> ParseResult<DataType> {
        if let Some(token) = &self.current_token() {
            if let TokenKind::Keyword(name) = &token.kind {
                let type_name = name.clone();
                self.advance();
                return match type_name.to_uppercase().as_str() {
                    "INT" | "INTEGER" | "BIGINT" | "SMALLINT" => Ok(DataType::Int),
                    "FLOAT" | "REAL" | "DOUBLE" | "NUMERIC" | "DECIMAL" => Ok(DataType::Float),
                    "TEXT" | "VARCHAR" | "CHAR" | "STRING" => Ok(DataType::Text),
                    "BOOL" | "BOOLEAN" => Ok(DataType::Bool),
                    "NULL" => Ok(DataType::Null),
                    _ => Err(format!("Unsupported data type: {}", type_name)),
                };
            }
            if let TokenKind::Identifier(name) = &token.kind {
                let type_name = name.clone();
                self.advance();
                return match type_name.to_uppercase().as_str() {
                    "INT" | "INTEGER" | "BIGINT" | "SMALLINT" => Ok(DataType::Int),
                    "FLOAT" | "REAL" | "DOUBLE" | "NUMERIC" | "DECIMAL" => Ok(DataType::Float),
                    "TEXT" | "VARCHAR" | "CHAR" | "STRING" => Ok(DataType::Text),
                    "BOOL" | "BOOLEAN" => Ok(DataType::Bool),
                    _ => Err(format!("Unsupported data type: {}", type_name)),
                };
            }
            Err(format!(
                "Expected data type, found {:?}",
                self.current_token()
            ))
        } else {
            Err("Expected data type".to_string())
        }
    }

    // ------------------------------------------------------------------------
    // INSERT / UPDATE / DELETE
    // ------------------------------------------------------------------------

    fn parse_insert(&mut self) -> ParseResult<InsertStmt> {
        self.expect_keyword("INSERT")?;
        self.expect_keyword("INTO")?;

        let table = self.expect_identifier()?;

        let columns = if self.is_current(TokenKind::LParen) {
            self.advance();
            let mut cols = Vec::new();
            loop {
                cols.push(self.expect_identifier()?);
                if !self.is_comma() {
                    break;
                }
                self.advance();
            }
            self.expect(TokenKind::RParen)?;
            cols
        } else {
            Vec::new()
        };

        self.expect_keyword("VALUES")?;

        let mut values = Vec::new();
        loop {
            self.expect(TokenKind::LParen)?;
            let mut row = Vec::new();
            if !self.is_current(TokenKind::RParen) {
                row.push(self.parse_expr()?);
                while self.is_comma() {
                    self.advance();
                    row.push(self.parse_expr()?);
                }
            }
            self.expect(TokenKind::RParen)?;
            values.push(row);
            if !self.is_comma() {
                break;
            }
            self.advance();
        }

        let returning = if self.is_identifier_ci("returning") {
            self.advance();
            let mut returning_cols = Vec::new();
            loop {
                returning_cols.push(self.parse_expr()?);
                if !self.is_comma() {
                    break;
                }
                self.advance();
            }
            Some(returning_cols)
        } else {
            None
        };

        Ok(InsertStmt {
            table,
            columns,
            values,
            returning,
        })
    }

    fn parse_update(&mut self) -> ParseResult<UpdateStmt> {
        self.expect_keyword("UPDATE")?;
        let table = self.expect_identifier()?;
        self.expect_keyword("SET")?;

        let mut assignments = Vec::new();
        loop {
            let column = self.expect_identifier()?;
            self.expect(TokenKind::Eq)?;
            let value = self.parse_expr()?;
            assignments.push(Assignment { column, value });
            if !self.is_comma() {
                break;
            }
            self.advance();
        }

        let where_clause = if self.is_keyword("WHERE") {
            self.advance();
            Some(self.parse_expr()?)
        } else {
            None
        };

        let returning = if self.is_identifier_ci("returning") {
            self.advance();
            let mut returning_cols = Vec::new();
            loop {
                returning_cols.push(self.parse_expr()?);
                if !self.is_comma() {
                    break;
                }
                self.advance();
            }
            Some(returning_cols)
        } else {
            None
        };

        Ok(UpdateStmt {
            table,
            assignments,
            where_clause,
            returning,
        })
    }

    fn parse_delete(&mut self) -> ParseResult<DeleteStmt> {
        self.expect_keyword("DELETE")?;
        if self.is_keyword("FROM") {
            self.advance();
        }
        let table = self.expect_identifier()?;

        let where_clause = if self.is_keyword("WHERE") {
            self.advance();
            Some(self.parse_expr()?)
        } else {
            None
        };

        let returning = if self.is_identifier_ci("returning") {
            self.advance();
            let mut returning_cols = Vec::new();
            loop {
                returning_cols.push(self.parse_expr()?);
                if !self.is_comma() {
                    break;
                }
                self.advance();
            }
            Some(returning_cols)
        } else {
            None
        };

        Ok(DeleteStmt {
            table,
            where_clause,
            returning,
        })
    }

    // ------------------------------------------------------------------------
    // TRANSACTION CONTROL
    // ------------------------------------------------------------------------

    fn parse_begin(&mut self) -> ParseResult<BeginStmt> {
        self.advance();
        if self.is_keyword("TRANSACTION") || self.is_keyword("WORK") {
            self.advance();
        }

        let mut isolation_level = IsolationLevel::ReadCommitted;
        let mut read_only = false;
        let mut deferrable = false;

        loop {
            if self.is_end() || self.is_current(TokenKind::Semicolon) {
                break;
            }
            if self.is_identifier_ci("isolation") {
                self.advance();
                if self.is_identifier_ci("level") {
                    self.advance();
                }
                isolation_level = self.parse_isolation_level()?;
            } else if self.is_identifier_ci("read") {
                self.advance();
                if self.is_identifier_ci("only") {
                    self.advance();
                    read_only = true;
                } else if self.is_identifier_ci("write") {
                    self.advance();
                    read_only = false;
                }
            } else if self.is_identifier_ci("deferrable") {
                self.advance();
                deferrable = true;
            } else if self.is_identifier_ci("not") && self.is_next_identifier_ci("deferrable") {
                self.advance();
                self.advance();
                deferrable = false;
            } else if self.is_comma() {
                self.advance();
            } else {
                break;
            }
        }

        Ok(BeginStmt {
            isolation_level,
            read_only,
            deferrable,
        })
    }

    fn parse_isolation_level(&mut self) -> ParseResult<IsolationLevel> {
        if self.is_keyword("READ") {
            self.advance();
            if self.is_identifier_ci("committed") {
                self.advance();
                Ok(IsolationLevel::ReadCommitted)
            } else if self.is_identifier_ci("uncommitted") {
                self.advance();
                Ok(IsolationLevel::ReadCommitted)
            } else {
                Err("Expected COMMITTED or UNCOMMITTED after READ".to_string())
            }
        } else if self.is_identifier_ci("repeatable") {
            self.advance();
            if self.is_keyword("READ") {
                self.advance();
            }
            Ok(IsolationLevel::RepeatableRead)
        } else if self.is_identifier_ci("serializable") {
            self.advance();
            Ok(IsolationLevel::Serializable)
        } else {
            Err("Expected isolation level".to_string())
        }
    }

    fn parse_commit(&mut self) -> ParseResult<CommitStmt> {
        self.advance();
        if self.is_keyword("WORK") || self.is_keyword("TRANSACTION") {
            self.advance();
        }
        while !self.is_end() && !self.is_current(TokenKind::Semicolon) {
            self.advance();
        }
        Ok(CommitStmt { chain: false })
    }

    fn parse_rollback(&mut self) -> ParseResult<RollbackStmt> {
        self.advance();
        if self.is_keyword("WORK") || self.is_keyword("TRANSACTION") {
            self.advance();
        }
        while !self.is_end() && !self.is_current(TokenKind::Semicolon) {
            self.advance();
        }
        Ok(RollbackStmt { chain: false })
    }

    // ------------------------------------------------------------------------
    // EXPRESSIONS
    // ------------------------------------------------------------------------

    fn parse_expr(&mut self) -> ParseResult<Expr> {
        self.parse_or_expr()
    }

    fn parse_or_expr(&mut self) -> ParseResult<Expr> {
        let mut left = self.parse_and_expr()?;
        while self.is_keyword("OR") {
            self.advance();
            let right = self.parse_and_expr()?;
            left = Expr::BinaryOp(Box::new(left), BinaryOp::Or, Box::new(right));
        }
        Ok(left)
    }

    fn parse_and_expr(&mut self) -> ParseResult<Expr> {
        let mut left = self.parse_not_expr()?;
        while self.is_keyword("AND") {
            self.advance();
            let right = self.parse_not_expr()?;
            left = Expr::BinaryOp(Box::new(left), BinaryOp::And, Box::new(right));
        }
        Ok(left)
    }

    fn parse_not_expr(&mut self) -> ParseResult<Expr> {
        if self.is_keyword("NOT") {
            self.advance();
            let expr = self.parse_comparison_expr()?;
            return Ok(Expr::Not(Box::new(expr)));
        }
        self.parse_comparison_expr()
    }

    fn parse_comparison_expr(&mut self) -> ParseResult<Expr> {
        let left = self.parse_additive_expr()?;

        let comparison_op = if self.is_current(TokenKind::Eq) {
            Some(BinaryOp::Eq)
        } else if self.is_current(TokenKind::Neq) {
            Some(BinaryOp::Neq)
        } else if self.is_current(TokenKind::Lt) {
            Some(BinaryOp::Lt)
        } else if self.is_current(TokenKind::Gt) {
            Some(BinaryOp::Gt)
        } else if self.is_current(TokenKind::Lte) {
            Some(BinaryOp::Lte)
        } else if self.is_current(TokenKind::Gte) {
            Some(BinaryOp::Gte)
        } else {
            None
        };

        if let Some(op) = comparison_op {
            self.advance();
            let right = self.parse_additive_expr()?;
            return Ok(Expr::BinaryOp(Box::new(left), op, Box::new(right)));
        }

        if self.is_current(TokenKind::RegExpMatch) {
            self.advance();
            let right = self.parse_additive_expr()?;
            return Ok(Expr::BinaryOp(
                Box::new(left),
                BinaryOp::RegExpMatch,
                Box::new(right),
            ));
        }
        if self.is_current(TokenKind::RegExpNotMatch) {
            self.advance();
            let right = self.parse_additive_expr()?;
            return Ok(Expr::BinaryOp(
                Box::new(left),
                BinaryOp::RegExpNotMatch,
                Box::new(right),
            ));
        }
        if self.is_current(TokenKind::RegExpMatchCaseInsensitive) {
            self.advance();
            let right = self.parse_additive_expr()?;
            return Ok(Expr::BinaryOp(
                Box::new(left),
                BinaryOp::RegExpMatchCaseInsensitive,
                Box::new(right),
            ));
        }
        if self.is_current(TokenKind::RegExpNotMatchCaseInsensitive) {
            self.advance();
            let right = self.parse_additive_expr()?;
            return Ok(Expr::BinaryOp(
                Box::new(left),
                BinaryOp::RegExpNotMatchCaseInsensitive,
                Box::new(right),
            ));
        }

        if self.is_keyword("LIKE") {
            self.advance();
            let right = self.parse_additive_expr()?;
            return Ok(Expr::Like(Box::new(left), Box::new(right)));
        }
        if self.is_keyword("ILIKE") {
            self.advance();
            let right = self.parse_additive_expr()?;
            return Ok(Expr::BinaryOp(
                Box::new(left),
                BinaryOp::ILike,
                Box::new(right),
            ));
        }
                if self.is_keyword("NOT") && self.is_next_keyword("LIKE") {
            self.advance();
            self.advance();
            let right = self.parse_additive_expr()?;
            return Ok(Expr::NotLike(Box::new(left), Box::new(right)));
        }

        if self.is_keyword("IN") {
            self.advance();
            self.expect(TokenKind::LParen)?;
            let mut values = Vec::new();
            if !self.is_current(TokenKind::RParen) {
                loop {
                    values.push(self.parse_expr()?);
                    if !self.is_comma() {
                        break;
                    }
                    self.advance();
                }
            }
            self.expect(TokenKind::RParen)?;
            return Ok(Expr::In(Box::new(left), values));
        }
        if self.is_keyword("NOT") && self.is_next_keyword("IN") {
            self.advance();
            self.advance();
            self.expect(TokenKind::LParen)?;
            let mut values = Vec::new();
            if !self.is_current(TokenKind::RParen) {
                loop {
                    values.push(self.parse_expr()?);
                    if !self.is_comma() {
                        break;
                    }
                    self.advance();
                }
            }
            self.expect(TokenKind::RParen)?;
            return Ok(Expr::NotIn(Box::new(left), values));
        }

        if self.is_keyword("BETWEEN") {
            self.advance();
            let low = self.parse_additive_expr()?;
            self.expect_keyword("AND")?;
            let high = self.parse_additive_expr()?;
            return Ok(Expr::Between {
                expr: Box::new(left),
                low: Box::new(low),
                high: Box::new(high),
            });
        }
        if self.is_keyword("NOT") && self.is_next_keyword("BETWEEN") {
            self.advance();
            self.advance();
            let low = self.parse_additive_expr()?;
            self.expect_keyword("AND")?;
            let high = self.parse_additive_expr()?;
            return Ok(Expr::NotBetween {
                expr: Box::new(left),
                low: Box::new(low),
                high: Box::new(high),
            });
        }

        if self.is_keyword("IS") {
            self.advance();
            if self.is_keyword("NOT") {
                self.advance();
                if self.is_keyword("NULL") {
                    self.advance();
                    return Ok(Expr::IsNotNull(Box::new(left)));
                } else if self.is_keyword("TRUE") {
                    self.advance();
                    return Ok(Expr::IsNotTrue(Box::new(left)));
                } else if self.is_keyword("FALSE") {
                    self.advance();
                    return Ok(Expr::IsNotFalse(Box::new(left)));
                } else if self.is_keyword("UNKNOWN") {
                    self.advance();
                    return Ok(Expr::IsNotUnknown(Box::new(left)));
                } else {
                    return Err(
                        "Expected NULL, TRUE, FALSE, or UNKNOWN after IS NOT".to_string()
                    );
                }
            } else if self.is_keyword("NULL") {
                self.advance();
                return Ok(Expr::IsNull(Box::new(left)));
            } else if self.is_keyword("TRUE") {
                self.advance();
                return Ok(Expr::IsTrue(Box::new(left)));
            } else if self.is_keyword("FALSE") {
                self.advance();
                return Ok(Expr::IsFalse(Box::new(left)));
            } else if self.is_keyword("UNKNOWN") {
                self.advance();
                return Ok(Expr::IsUnknown(Box::new(left)));
            } else {
                return Err("Expected NULL, TRUE, FALSE, or UNKNOWN after IS".to_string());
            }
        }

        Ok(left)
    }

    fn parse_additive_expr(&mut self) -> ParseResult<Expr> {
        let mut left = self.parse_multiplicative_expr()?;
        loop {
            let op = if self.is_current(TokenKind::Plus) {
                BinaryOp::Plus
            } else if self.is_current(TokenKind::Minus) {
                BinaryOp::Minus
            } else if self.is_current(TokenKind::Concat) {
                BinaryOp::Concat
            } else {
                break;
            };
            self.advance();
            let right = self.parse_multiplicative_expr()?;
            left = Expr::BinaryOp(Box::new(left), op, Box::new(right));
        }
        Ok(left)
    }

    fn parse_multiplicative_expr(&mut self) -> ParseResult<Expr> {
        let mut left = self.parse_unary_expr()?;
        loop {
            let op = if self.is_current(TokenKind::Star) {
                BinaryOp::Mul
            } else if self.is_current(TokenKind::Slash) {
                BinaryOp::Div
            } else if self.is_current(TokenKind::Percent) {
                BinaryOp::Mod
            } else if self.is_current(TokenKind::BitAnd) {
                BinaryOp::BitAnd
            } else if self.is_current(TokenKind::BitOr) {
                BinaryOp::BitOr
            } else if self.is_current(TokenKind::BitXor) {
                BinaryOp::BitXor
            } else if self.is_current(TokenKind::BitShiftLeft) {
                BinaryOp::BitShiftLeft
            } else if self.is_current(TokenKind::BitShiftRight) {
                BinaryOp::BitShiftRight
            } else {
                break;
            };
            self.advance();
            let right = self.parse_unary_expr()?;
            left = Expr::BinaryOp(Box::new(left), op, Box::new(right));
        }
        Ok(left)
    }

    fn parse_unary_expr(&mut self) -> ParseResult<Expr> {
        if self.is_current(TokenKind::Plus) {
            self.advance();
            let expr = self.parse_unary_expr()?;
            return Ok(Expr::UnaryPlus(Box::new(expr)));
        }
        if self.is_current(TokenKind::Minus) {
            self.advance();
            let expr = self.parse_unary_expr()?;
            return Ok(Expr::UnaryMinus(Box::new(expr)));
        }
        self.parse_primary_expr()
    }

    fn parse_primary_expr(&mut self) -> ParseResult<Expr> {
        let mut expr = self.parse_primary_expr_inner()?;

        while self.is_current(TokenKind::DoubleColon) {
            self.advance();
            let data_type = self.parse_data_type()?;
            expr = Expr::Cast(Box::new(expr), data_type);
        }

        Ok(expr)
    }

    fn parse_primary_expr_inner(&mut self) -> ParseResult<Expr> {
        let token_kind = self.current_token().map(|t| t.kind.clone());

        match token_kind {
            Some(TokenKind::Integer(value)) => {
                self.advance();
                Ok(Expr::Literal(Literal::Number(value)))
            }
            Some(TokenKind::Float(value)) => {
                self.advance();
                Ok(Expr::Literal(Literal::Float(value)))
            }
            Some(TokenKind::String(value)) => {
                self.advance();
                Ok(Expr::Literal(Literal::String(value)))
            }
            Some(TokenKind::QuotedIdentifier(name)) => {
                self.advance();
                Ok(Expr::Column(name))
            }
            Some(TokenKind::Keyword(kw)) => {
                let kw_upper = kw.to_uppercase();
                if kw_upper == "TRUE" {
                    self.advance();
                    Ok(Expr::Literal(Literal::Boolean(true)))
                } else if kw_upper == "FALSE" {
                    self.advance();
                    Ok(Expr::Literal(Literal::Boolean(false)))
                } else if kw_upper == "NULL" {
                    self.advance();
                    Ok(Expr::Literal(Literal::Null))
                } else if kw_upper == "CASE" {
                    self.parse_case_expr()
                } else if kw_upper == "CAST" {
                    self.parse_cast_expr()
                } else if kw_upper == "CURRENT_TIMESTAMP" {
                    self.advance();
                    Ok(Expr::Function {
                        name: "CURRENT_TIMESTAMP".to_string(),
                        args: Vec::new(),
                        distinct: false,
                        all: false,
                    })
                } else {
                    self.advance();
                    self.parse_function_or_column_after_keyword(&kw)
                }
            }
            Some(TokenKind::Identifier(name)) => {
                self.advance();
                self.parse_function_or_column_after_identifier(&name)
            }
            Some(TokenKind::LParen) => {
                self.advance();
                let expr = self.parse_expr()?;
                self.expect(TokenKind::RParen)?;
                Ok(expr)
            }
            Some(TokenKind::Plus) => {
                self.advance();
                let expr = self.parse_unary_expr()?;
                Ok(Expr::UnaryPlus(Box::new(expr)))
            }
            Some(TokenKind::Minus) => {
                self.advance();
                let expr = self.parse_unary_expr()?;
                Ok(Expr::UnaryMinus(Box::new(expr)))
            }
            Some(TokenKind::DollarParameter(n)) => {
                self.advance();
                Ok(Expr::Parameter {
                    name: None,
                    index: Some(n),
                })
            }
            Some(TokenKind::NamedParameter(name)) => {
                self.advance();
                Ok(Expr::Parameter {
                    name: Some(name),
                    index: None,
                })
            }
            Some(TokenKind::QuestionParameter) => {
                self.advance();
                Ok(Expr::Parameter {
                    name: None,
                    index: None,
                })
            }
            Some(TokenKind::AtParameter(name)) => {
                self.advance();
                Ok(Expr::Parameter {
                    name: Some(name),
                    index: None,
                })
            }
            Some(TokenKind::Star) => {
                self.advance();
                Ok(Expr::Star)
            }

            Some(TokenKind::Percent) => Err(format!(
                "Unexpected `%` (modulo) at position {}: expected a primary expression BEFORE the `%` operator",
                self.pos
            )),

            _ => Err(format!(
                "Unexpected token in expression: {:?}",
                self.current_token()
            )),
        }
    }

    fn parse_case_expr(&mut self) -> ParseResult<Expr> {
        self.expect_keyword("CASE")?;

        let operand = if !self.is_keyword("WHEN") {
            Some(Box::new(self.parse_expr()?))
        } else {
            None
        };

        let mut when_then = Vec::new();
        while self.is_keyword("WHEN") {
            self.advance();
            let when = self.parse_expr()?;
            self.expect_keyword("THEN")?;
            let then = self.parse_expr()?;
            when_then.push((when, then));
        }

        let else_result = if self.is_keyword("ELSE") {
            self.advance();
            Some(Box::new(self.parse_expr()?))
        } else {
            None
        };

        self.expect_keyword("END")?;

        Ok(Expr::Case {
            operand,
            when_then,
            else_result,
        })
    }

    fn parse_cast_expr(&mut self) -> ParseResult<Expr> {
        self.expect_keyword("CAST")?;
        self.expect(TokenKind::LParen)?;
        let expr = self.parse_expr()?;
        self.expect_keyword("AS")?;
        let data_type = self.parse_data_type()?;
        self.expect(TokenKind::RParen)?;
        Ok(Expr::Cast(Box::new(expr), data_type))
    }

    fn parse_function_or_column_after_identifier(&mut self, name: &str) -> ParseResult<Expr> {
        let name_lower = name.to_lowercase();
        if self.is_current(TokenKind::LParen) {
            self.parse_function_call(&name_lower)
        } else if self.is_current(TokenKind::Dot) {
            self.advance();
            let column = self.expect_identifier()?;
            Ok(Expr::QualifiedColumn {
                table: name_lower,
                column,
            })
        } else {
            Ok(Expr::Column(name_lower))
        }
    }

    fn parse_function_or_column_after_keyword(&mut self, name: &str) -> ParseResult<Expr> {
        let name_lower = name.to_lowercase();
        if self.is_current(TokenKind::LParen) {
            self.parse_function_call(&name_lower)
        } else if self.is_current(TokenKind::Dot) {
            self.advance();
            let column = self.expect_identifier()?;
            Ok(Expr::QualifiedColumn {
                table: name_lower,
                column,
            })
        } else {
            Ok(Expr::Column(name_lower))
        }
    }

    fn parse_function_call(&mut self, name: &str) -> ParseResult<Expr> {
        self.expect(TokenKind::LParen)?;

        let mut distinct = false;
        let mut all = false;

        if self.is_keyword("DISTINCT") {
            self.advance();
            distinct = true;
        } else if self.is_keyword("ALL") {
            self.advance();
            all = true;
        }

        if self.is_star() && matches!(self.peek_token(), Some(t) if t.kind == TokenKind::RParen) {
            self.advance();
            self.expect(TokenKind::RParen)?;
            return Ok(Expr::FunctionStar(name.to_string()));
        }

        let mut args = Vec::new();

        if self.is_current(TokenKind::RParen) {
            self.expect(TokenKind::RParen)?;
        } else {
            loop {
                args.push(self.parse_expr()?);
                if !self.is_comma() {
                    break;
                }
                self.advance();
            }
            self.expect(TokenKind::RParen)?;
        }

        Ok(Expr::Function {
            name: name.to_string(),
            args,
            distinct,
            all,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(sql: &str) -> Statement {
        Parser::new(sql).parse_statement().expect("parse failed")
    }

    fn parse_err(sql: &str) -> String {
        Parser::new(sql).parse_statement().unwrap_err()
    }

    #[test]
    fn test_empty_input_errors() {
        let err = parse_err("");
        assert!(err.contains("empty"));
    }

    #[test]
    fn test_select_literal() {
        match parse("SELECT 1") {
            Statement::Select(s) => {
                assert_eq!(s.columns.len(), 1);
                match &s.columns[0] {
                    SelectItem::ExprWithAlias { expr, alias } => {
                        assert_eq!(*expr, Expr::Literal(Literal::Number(1)));
                        assert!(alias.is_none());
                    }
                    _ => panic!("expected ExprWithAlias"),
                }
            }
            _ => panic!("expected Select"),
        }
    }

    #[test]
    fn test_select_star() {
        match parse("SELECT * FROM t") {
            Statement::Select(s) => {
                assert_eq!(s.columns.len(), 1);
                assert!(matches!(s.columns[0], SelectItem::Star));
                assert_eq!(s.from.len(), 1);
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_select_alias_as() {
        match parse("SELECT 1 AS one") {
            Statement::Select(s) => match &s.columns[0] {
                SelectItem::ExprWithAlias { alias, .. } => {
                    assert_eq!(alias.as_deref(), Some("one"));
                }
                _ => panic!(),
            },
            _ => panic!(),
        }
    }

    #[test]
    fn test_select_where_eq() {
        match parse("SELECT * FROM t WHERE id = 1") {
            Statement::Select(s) => {
                let w = s.where_clause.as_ref().unwrap();
                match w {
                    Expr::BinaryOp(l, BinaryOp::Eq, r) => {
                        assert_eq!(**l, Expr::Column("id".to_string()));
                        assert_eq!(**r, Expr::Literal(Literal::Number(1)));
                    }
                    _ => panic!("expected Eq"),
                }
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_select_and_or_precedence() {
        match parse("SELECT * FROM t WHERE a = 1 OR b = 2 AND c = 3") {
            Statement::Select(s) => {
                let w = s.where_clause.as_ref().unwrap();
                match w {
                    Expr::BinaryOp(_, BinaryOp::Or, _) => {}
                    _ => panic!("expected OR at top"),
                }
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_select_order_by_limit_offset() {
        match parse("SELECT * FROM t ORDER BY a DESC LIMIT 10 OFFSET 5") {
            Statement::Select(s) => {
                assert_eq!(s.order_by.len(), 1);
                assert!(!s.order_by[0].asc);
                assert_eq!(s.limit, Some(10));
                assert_eq!(s.offset, Some(5));
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_select_join_inner() {
        match parse("SELECT * FROM a JOIN b ON a.id = b.id") {
            Statement::Select(s) => {
                assert_eq!(s.from.len(), 1);
                assert_eq!(s.joins.len(), 1);
                assert_eq!(s.joins[0].join_type, JoinType::Inner);
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_select_left_join() {
        match parse("SELECT * FROM a LEFT JOIN b ON a.id = b.id") {
            Statement::Select(s) => {
                assert_eq!(s.joins[0].join_type, JoinType::LeftOuter);
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_select_join_using() {
        match parse("SELECT * FROM a JOIN b USING (id)") {
            Statement::Select(s) => match &s.joins[0].condition {
                JoinCondition::Using(cols) => assert_eq!(cols, &vec!["id".to_string()]),
                _ => panic!(),
            },
            _ => panic!(),
        }
    }

    #[test]
    fn test_select_group_by_having() {
        match parse("SELECT a, COUNT(*) FROM t GROUP BY a HAVING COUNT(*) > 1") {
            Statement::Select(s) => {
                assert_eq!(s.group_by.len(), 1);
                assert!(s.having.is_some());
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_create_table_basic() {
        match parse("CREATE TABLE t (id INT NOT NULL, name TEXT)") {
            Statement::CreateTable(c) => {
                assert_eq!(c.name, "t");
                assert_eq!(c.columns.len(), 2);
                assert_eq!(c.columns[0].name, "id");
                assert!(!c.columns[0].nullable);
                assert_eq!(c.columns[1].name, "name");
                assert!(c.columns[1].nullable);
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_create_table_if_not_exists() {
        match parse("CREATE TABLE IF NOT EXISTS t (id INT)") {
            Statement::CreateTable(c) => assert!(c.if_not_exists),
            _ => panic!(),
        }
    }

    #[test]
    fn test_create_table_with_pk() {
        match parse("CREATE TABLE t (id INT PRIMARY KEY)") {
            Statement::CreateTable(c) => {
                assert_eq!(c.columns[0].name, "id");
                assert!(c
                    .columns[0]
                    .constraints
                    .iter()
                    .any(|x| matches!(x, ColumnConstraint::PrimaryKey)));
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_create_table_with_table_pk() {
        match parse("CREATE TABLE t (id INT, PRIMARY KEY (id))") {
            Statement::CreateTable(c) => {
                assert_eq!(c.constraints.len(), 1);
                assert!(matches!(c.constraints[0], TableConstraint::PrimaryKey { .. }));
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_create_table_with_default() {
        match parse("CREATE TABLE t (id INT DEFAULT 42)") {
            Statement::CreateTable(c) => {
                assert!(c.columns[0].default.is_some());
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_drop_table() {
        match parse("DROP TABLE t") {
            Statement::DropTable(d) => {
                assert_eq!(d.name, "t");
                assert!(!d.if_exists);
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_drop_table_if_exists() {
        match parse("DROP TABLE IF EXISTS t") {
            Statement::DropTable(d) => assert!(d.if_exists),
            _ => panic!(),
        }
    }

    #[test]
    fn test_create_index() {
        match parse("CREATE INDEX idx ON t (a)") {
            Statement::CreateIndex(c) => {
                assert_eq!(c.name, "idx");
                assert_eq!(c.table, "t");
                assert!(!c.unique);
                assert_eq!(c.columns, vec!["a".to_string()]);
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_create_unique_index() {
        match parse("CREATE UNIQUE INDEX idx ON t (a, b)") {
            Statement::CreateIndex(c) => {
                assert!(c.unique);
                assert_eq!(c.columns.len(), 2);
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_drop_index() {
        match parse("DROP INDEX idx") {
            Statement::DropIndex(d) => assert_eq!(d.name, "idx"),
            _ => panic!(),
        }
    }

    #[test]
    fn test_insert_values() {
        match parse("INSERT INTO t (a, b) VALUES (1, 'x'), (2, 'y')") {
            Statement::Insert(i) => {
                assert_eq!(i.table, "t");
                assert_eq!(i.columns, vec!["a".to_string(), "b".to_string()]);
                assert_eq!(i.values.len(), 2);
                assert_eq!(i.values[0].len(), 2);
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_update() {
        match parse("UPDATE t SET a = 1, b = 2 WHERE id = 3") {
            Statement::Update(u) => {
                assert_eq!(u.assignments.len(), 2);
                assert!(u.where_clause.is_some());
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_delete() {
        match parse("DELETE FROM t WHERE id = 1") {
            Statement::Delete(d) => {
                assert_eq!(d.table, "t");
                assert!(d.where_clause.is_some());
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_begin_commit_rollback() {
        assert!(matches!(parse("BEGIN"), Statement::Begin(_)));
        assert!(matches!(parse("COMMIT"), Statement::Commit(_)));
        assert!(matches!(parse("ROLLBACK"), Statement::Rollback(_)));
    }

    #[test]
    fn test_multi_statements() {
        let mut p = Parser::new("SELECT 1; SELECT 2;");
        let stmts = p.parse_statements().unwrap();
        assert_eq!(stmts.len(), 2);
    }

    #[test]
    fn test_param_dollar() {
        match parse("SELECT * FROM t WHERE id = $1") {
            Statement::Select(s) => match s.where_clause.as_ref().unwrap() {
                Expr::BinaryOp(_, BinaryOp::Eq, r) => match r.as_ref() {
                    Expr::Parameter { index, .. } => assert_eq!(*index, Some(1)),
                    _ => panic!(),
                },
                _ => panic!(),
            },
            _ => panic!(),
        }
    }

    #[test]
    fn test_param_named() {
        match parse("SELECT * FROM t WHERE id = :id") {
            Statement::Select(s) => match s.where_clause.as_ref().unwrap() {
                Expr::BinaryOp(_, BinaryOp::Eq, r) => match r.as_ref() {
                    Expr::Parameter { name, .. } => assert_eq!(name.as_deref(), Some("id")),
                    _ => panic!(),
                },
                _ => panic!(),
            },
            _ => panic!(),
        }
    }

    #[test]
    fn test_function_call() {
        match parse("SELECT UPPER(name) FROM t") {
            Statement::Select(s) => match &s.columns[0] {
                SelectItem::ExprWithAlias { expr, .. } => match expr {
                    Expr::Function { name, args, .. } => {
                        assert_eq!(name, "upper");
                        assert_eq!(args.len(), 1);
                    }
                    _ => panic!(),
                },
                _ => panic!(),
            },
            _ => panic!(),
        }
    }

    #[test]
    fn test_function_star() {
        match parse("SELECT COUNT(*) FROM t") {
            Statement::Select(s) => match &s.columns[0] {
                SelectItem::ExprWithAlias { expr, .. } => match expr {
                    Expr::FunctionStar(name) => assert_eq!(name, "count"),
                    _ => panic!(),
                },
                _ => panic!(),
            },
            _ => panic!(),
        }
    }

    #[test]
    fn test_in_list() {
        match parse("SELECT * FROM t WHERE a IN (1, 2, 3)") {
            Statement::Select(s) => match s.where_clause.as_ref().unwrap() {
                Expr::In(_, list) => assert_eq!(list.len(), 3),
                _ => panic!(),
            },
            _ => panic!(),
        }
    }

    #[test]
    fn test_between() {
        match parse("SELECT * FROM t WHERE a BETWEEN 1 AND 10") {
            Statement::Select(s) => {
                assert!(matches!(
                    s.where_clause.as_ref().unwrap(),
                    Expr::Between { .. }
                ));
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_is_null() {
        match parse("SELECT * FROM t WHERE a IS NULL") {
            Statement::Select(s) => {
                assert!(matches!(
                    s.where_clause.as_ref().unwrap(),
                    Expr::IsNull(_)
                ));
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_like() {
        match parse("SELECT * FROM t WHERE a LIKE 'x%'") {
            Statement::Select(s) => {
                assert!(matches!(
                    s.where_clause.as_ref().unwrap(),
                    Expr::Like(_, _)
                ));
            }
            _ => panic!(),
        }
    }

    #[test]
    fn test_case_expr() {
        match parse("SELECT CASE WHEN a = 1 THEN 'one' ELSE 'other' END FROM t") {
            Statement::Select(s) => match &s.columns[0] {
                SelectItem::ExprWithAlias { expr, .. } => {
                    assert!(matches!(expr, Expr::Case { .. }));
                }
                _ => panic!(),
            },
            _ => panic!(),
        }
    }

    #[test]
    fn test_cast_expr() {
        match parse("SELECT CAST(a AS INT) FROM t") {
            Statement::Select(s) => match &s.columns[0] {
                SelectItem::ExprWithAlias { expr, .. } => match expr {
                    Expr::Cast(_, DataType::Int) => {}
                    _ => panic!("expected Cast to Int"),
                },
                _ => panic!(),
            },
            _ => panic!(),
        }
    }

    #[test]
    fn test_unsupported_statement_errors() {
        let err = parse_err("MERGE INTO t USING s ON t.id = s.id");
        assert!(err.contains("Unsupported") || err.contains("merge") || err.contains("MERGE"));
    }

    #[test]
    fn test_copy_is_unsupported() {
        let err = parse_err("COPY t FROM STDIN");
        assert!(err.contains("Unsupported") || err.contains("copy") || err.contains("COPY"));
    }

    #[test]
    fn test_returning_is_treated_as_identifier_and_rejected() {
        let err = parse_err("SELECT * FROM t RETURNING a");
        assert!(!err.is_empty());
    }

    #[test]
    fn test_trailing_semicolon_ok() {
        assert!(matches!(parse("SELECT 1;"), Statement::Select(_)));
    }

    #[test]
    fn test_unexpected_token_after_statement_errors() {
        let err = parse_err("SELECT 1 SELECT 2");
        assert!(!err.is_empty());
    }
}