use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering as AtomicOrdering};
use std::sync::{Arc, OnceLock};

use async_recursion::async_recursion;
use dashmap::DashMap;
use parking_lot::{Mutex as PlMutex, RwLock as PlRwLock};
use tracing::{info, trace, warn};

use crate::disk::btree_index::{Index, IndexDef, IndexManager, IndexType};
use crate::error::{LavinaError, Result};
use crate::sql::ast::*;
use crate::sql::ddl::collect_constraint_index_specs;
use crate::sql::functions::{AggregateManager, FunctionRegistry};
use crate::sql::logic_3vl;
use crate::sql::prepared::PreparedStatementManager;
use crate::sql::Value;
use crate::types::{SharedMetadata, SharedStorage};

pub type Row = Vec<Value>;
pub type ResultSet = Vec<Row>;
pub type TableSchemas = HashMap<String, Vec<String>>;

const AUTOCOMMIT_TX_ID: u64 = 0;
const DEFAULT_EXECUTOR_MAX_DEPTH: usize = 10;
const DEFAULT_MAX_RESULT_ROWS: usize = 1_000_000;
const ENV_MAX_RESULT_ROWS: &str = "LAVINA_MAX_RESULT_ROWS";
const REGEX_CACHE_MAX: usize = 256;

tokio::task_local! {
    static CURRENT_PARAMS: Vec<Value>;
}

pub fn current_params_opt() -> Option<Vec<Value>> {
    CURRENT_PARAMS.try_with(|p| p.clone()).ok()
}

pub async fn with_current_params<F, R>(params: Vec<Value>, f: F) -> R
where
    F: std::future::Future<Output = R>,
{
    CURRENT_PARAMS.scope(params, f).await
}

static REGEX_CACHE: OnceLock<DashMap<String, Arc<regex::Regex>>> = OnceLock::new();

#[inline]
fn regex_cache() -> &'static DashMap<String, Arc<regex::Regex>> {
    REGEX_CACHE.get_or_init(|| DashMap::with_capacity(REGEX_CACHE_MAX))
}

pub fn cached_regex(
    pattern: &str,
    case_insensitive: bool,
) -> std::result::Result<Arc<regex::Regex>, String> {
    let key = if case_insensitive {
        format!("(?i){}", pattern)
    } else {
        pattern.to_string()
    };
    {
        let cache = regex_cache();
        if let Some(entry) = cache.get(&key) {
            return Ok(entry.clone());
        }
    }
    let built = if case_insensitive {
        regex::RegexBuilder::new(pattern)
            .case_insensitive(true)
            .build()
    } else {
        regex::Regex::new(pattern)
    };
    let re = built.map_err(|e| format!("Invalid regular expression '{}': {}", pattern, e))?;
    let arc = Arc::new(re);
    let cache = regex_cache();
    if cache.len() >= REGEX_CACHE_MAX {
        cache.clear();
    }
    cache.insert(key, arc.clone());
    Ok(arc)
}

fn read_env_usize_positive(name: &str, default: usize) -> usize {
    std::env::var(name)
        .ok()
        .and_then(|s| s.trim().parse::<usize>().ok())
        .filter(|&v| v > 0)
        .unwrap_or(default)
}

pub fn extract_select_column_names_for_cte(stmt: &Statement) -> Vec<String> {
    match stmt {
        Statement::Select(s) => s
            .columns
            .iter()
            .enumerate()
            .map(|(idx, item)| match item {
                SelectItem::Star => format!("col{}", idx + 1),
                SelectItem::ExprWithAlias { expr, alias } => alias
                    .clone()
                    .or_else(|| infer_expr_name(expr))
                    .unwrap_or_else(|| format!("col{}", idx + 1)),
            })
            .collect(),
        _ => Vec::new(),
    }
}

fn infer_expr_name(e: &Expr) -> Option<String> {
    match e {
        Expr::Column(name) => Some(name.clone()),
        Expr::QualifiedColumn { column, .. } => Some(column.clone()),
        Expr::Function { name, .. } => Some(name.to_lowercase()),
        Expr::FunctionStar(name) => Some(name.to_lowercase()),
        _ => None,
    }
}

pub fn eval_like_pattern(
    value: &str,
    pattern: &str,
    case_insensitive: bool,
    escape: Option<char>,
) -> bool {
    let value_owned;
    let pattern_owned;
    let (v, p): (&str, &str) = if case_insensitive {
        value_owned = value.to_lowercase();
        pattern_owned = pattern.to_lowercase();
        (&value_owned, &pattern_owned)
    } else {
        (value, pattern)
    };

    let v_chars: Vec<char> = v.chars().collect();
    let p_chars: Vec<char> = p.chars().collect();
    let escape_ch = escape.unwrap_or('\\');

    let mut i = 0usize;
    let mut j = 0usize;
    let mut star_j: Option<usize> = None;
    let mut star_i = 0usize;

    while i < v_chars.len() {
        let mut matched = false;
        if j < p_chars.len() {
            let pc = p_chars[j];
            if pc == escape_ch && j + 1 < p_chars.len() {
                let literal = p_chars[j + 1];
                if v_chars[i] == literal {
                    i += 1;
                    j += 2;
                    matched = true;
                }
            } else if pc == '%' {
                star_j = Some(j);
                star_i = i;
                j += 1;
                continue;
            } else if pc == '_' {
                i += 1;
                j += 1;
                matched = true;
            } else if v_chars[i] == pc {
                i += 1;
                j += 1;
                matched = true;
            }
        }
        if matched {
            continue;
        }
        if let Some(sj) = star_j {
            j = sj + 1;
            star_i += 1;
            i = star_i;
        } else {
            return false;
        }
    }
    while j < p_chars.len() && p_chars[j] == '%' {
        j += 1;
    }
    j == p_chars.len()
}

fn numeric_for_arith(v: &Value) -> Option<f64> {
    if let Some(n) = v.numeric_value() {
        return Some(n);
    }
    if let Value::String(s) = v {
        return s.trim().parse::<f64>().ok();
    }
    None
}

fn eval_regex_match(
    value: &Value,
    pattern: &Value,
    case_insensitive: bool,
    negate: bool,
) -> Result<Value> {
    if value.is_null() || pattern.is_null() {
        return Ok(Value::Null);
    }
    let s = value.to_string();
    let pat = pattern.to_string();
    let re = cached_regex(&pat, case_insensitive).map_err(LavinaError::Execution)?;
    let matched = re.is_match(&s);
    Ok(Value::Boolean(if negate { !matched } else { matched }))
}

#[derive(Debug, Clone, Copy, Default)]
pub struct TableFlags {
    pub has_check: bool,
    pub has_pk_or_unique: bool,
    pub has_any_constraint: bool,
}

impl TableFlags {
    #[inline]
    pub fn is_plain(&self) -> bool {
        !self.has_check && !self.has_any_constraint
    }
}

#[derive(Debug, Clone)]
enum UndoOp {
    Insert { table: String, row_id: u64 },
    Update { table: String, row_id: u64, old_row: Row },
    Delete { table: String, row_id: u64, old_row: Row },
}

struct TxState {
    id: u64,
    undo_log: Vec<UndoOp>,
}

pub struct Executor {
    storage: SharedStorage,
    metadata: SharedMetadata,
    index_manager: Arc<IndexManager>,
    functions: FunctionRegistry,
    aggregates: AggregateManager,
    tx_counter: Arc<AtomicU64>,
    schema_cache: Arc<DashMap<String, Arc<Vec<ColumnDef>>>>,
    col_names_cache: Arc<DashMap<String, Arc<Vec<String>>>>,
    table_flags: Arc<DashMap<String, TableFlags>>,
    tx_state: Arc<PlMutex<Option<TxState>>>,
    pub(crate) session_vars: Arc<PlRwLock<HashMap<String, Value>>>,
    cte_context: Arc<PlRwLock<HashMap<String, Vec<Row>>>>,
    cte_columns: Arc<PlRwLock<HashMap<String, Vec<String>>>>,
    prepared_manager: Arc<PreparedStatementManager>,
    max_depth: usize,
    max_result_rows: usize,
}

impl Executor {
    pub fn new(
        storage: SharedStorage,
        metadata: SharedMetadata,
        index_manager: IndexManager,
    ) -> Self {
        let max_result_rows =
            read_env_usize_positive(ENV_MAX_RESULT_ROWS, DEFAULT_MAX_RESULT_ROWS);
        Self {
            storage,
            metadata,
            index_manager: Arc::new(index_manager),
            functions: FunctionRegistry::new(),
            aggregates: AggregateManager::new(),
            tx_counter: Arc::new(AtomicU64::new(1)),
            schema_cache: Arc::new(DashMap::new()),
            col_names_cache: Arc::new(DashMap::new()),
            table_flags: Arc::new(DashMap::new()),
            tx_state: Arc::new(PlMutex::new(None)),
            session_vars: Arc::new(PlRwLock::new(HashMap::new())),
            cte_context: Arc::new(PlRwLock::new(HashMap::new())),
            cte_columns: Arc::new(PlRwLock::new(HashMap::new())),
            prepared_manager: Arc::new(PreparedStatementManager::new()),
            max_depth: DEFAULT_EXECUTOR_MAX_DEPTH,
            max_result_rows,
        }
    }

    pub async fn in_memory() -> Result<Self> {
        use crate::disk::MemoryStorage;
        use crate::metadata::MemoryMetadataStore;
        use crate::types::{shared_metadata, shared_storage};
        let storage: SharedStorage = shared_storage(MemoryStorage::new());
        let metadata: SharedMetadata = shared_metadata(MemoryMetadataStore::new());
        let index_manager = IndexManager::new();
        Ok(Self::new(storage, metadata, index_manager))
    }

    pub fn index_manager(&self) -> Arc<IndexManager> {
        self.index_manager.clone()
    }

    pub fn prepared_manager(&self) -> Arc<PreparedStatementManager> {
        self.prepared_manager.clone()
    }

    pub fn schema_cache_len(&self) -> usize {
        self.schema_cache.len()
    }

    pub fn col_names_cache_len(&self) -> usize {
        self.col_names_cache.len()
    }

    pub fn max_result_rows(&self) -> usize {
        self.max_result_rows
    }

    pub fn max_depth(&self) -> usize {
        self.max_depth
    }

    pub fn session_vars(&self) -> Arc<PlRwLock<HashMap<String, Value>>> {
        self.session_vars.clone()
    }

    pub fn new_session(&self) -> Executor {
        Executor {
            storage: self.storage.clone(),
            metadata: self.metadata.clone(),
            index_manager: self.index_manager.clone(),
            functions: FunctionRegistry::new(),
            aggregates: AggregateManager::new(),
            tx_counter: self.tx_counter.clone(),
            schema_cache: self.schema_cache.clone(),
            col_names_cache: self.col_names_cache.clone(),
            table_flags: self.table_flags.clone(),
            tx_state: Arc::new(PlMutex::new(None)),
            session_vars: Arc::new(PlRwLock::new(HashMap::new())),
            cte_context: Arc::new(PlRwLock::new(HashMap::new())),
            cte_columns: Arc::new(PlRwLock::new(HashMap::new())),
            prepared_manager: Arc::new(PreparedStatementManager::new()),
            max_depth: self.max_depth,
            max_result_rows: self.max_result_rows,
        }
    }

    #[inline]
    pub async fn get_current_tx_id(&self) -> u64 {
        self.tx_state
            .lock()
            .as_ref()
            .map(|t| t.id)
            .unwrap_or(AUTOCOMMIT_TX_ID)
    }

    fn push_undo(&self, op: UndoOp) {
        let mut guard = self.tx_state.lock();
        if let Some(tx) = guard.as_mut() {
            tx.undo_log.push(op);
        }
    }

    pub(crate) async fn get_table_schema_arc(&self, table: &str) -> Result<Arc<Vec<ColumnDef>>> {
        if let Some(arc) = self.schema_cache.get(table) {
            return Ok(arc.clone());
        }
        let schema = self
            .metadata
            .get_column_defs(table)
            .await
            .map_err(|e| LavinaError::Execution(format!("Table '{}' not found: {}", table, e)))?;
        let arc = Arc::new(schema);
        self.schema_cache.insert(table.to_string(), arc.clone());
        Ok(arc)
    }

    pub(crate) async fn get_col_names_arc(&self, table: &str) -> Result<Arc<Vec<String>>> {
        if let Some(arc) = self.col_names_cache.get(table) {
            return Ok(arc.clone());
        }
        let schema = self.get_table_schema_arc(table).await?;
        let names: Vec<String> = schema.iter().map(|c| c.name.clone()).collect();
        let arc = Arc::new(names);
        self.col_names_cache.insert(table.to_string(), arc.clone());
        Ok(arc)
    }

    fn invalidate_schema_cache(&self, table: &str) {
        self.schema_cache.remove(table);
        self.col_names_cache.remove(table);
        self.table_flags.remove(table);
    }

    #[inline]
    pub fn invalidate_table_flags(&self, table: Option<&str>) {
        match table {
            Some(t) => {
                self.table_flags.remove(t);
            }
            None => {
                self.table_flags.clear();
            }
        }
    }

    fn table_flags(&self, table: &str) -> TableFlags {
        if let Some(f) = self.table_flags.get(table) {
            return *f;
        }
        let flags = self.compute_table_flags(table);
        self.table_flags.insert(table.to_string(), flags);
        flags
    }

    fn compute_table_flags(&self, table: &str) -> TableFlags {
        let mut flags = TableFlags::default();
        if let Some(schema) = self.schema_cache.get(table) {
            for col in schema.iter() {
                for c in &col.constraints {
                    match c {
                        ColumnConstraint::Check(_) => {
                            flags.has_check = true;
                            flags.has_any_constraint = true;
                        }
                        ColumnConstraint::PrimaryKey | ColumnConstraint::Unique => {
                            flags.has_pk_or_unique = true;
                            flags.has_any_constraint = true;
                        }
                        _ => {}
                    }
                }
            }
        }
        flags
    }

    #[inline]
    fn check_result_size(&self, rows: &ResultSet, context: &str) -> Result<()> {
        if rows.len() > self.max_result_rows {
            return Err(LavinaError::Execution(format!(
                "{}: ResultSet size {} exceeds limit {} rows. Use LIMIT to reduce memory, or raise {} env var.",
                context, rows.len(), self.max_result_rows, ENV_MAX_RESULT_ROWS,
            )));
        }
        Ok(())
    }

    pub fn get_cte_rows(&self, name: &str) -> Option<Vec<Row>> {
        self.cte_context.read().get(name).cloned()
    }
    pub fn get_cte_columns(&self, name: &str) -> Option<Vec<String>> {
        self.cte_columns.read().get(name).cloned()
    }
    pub fn set_cte_rows_with_columns(&self, name: &str, columns: Vec<String>, rows: Vec<Row>) {
        self.cte_columns.write().insert(name.to_string(), columns);
        self.cte_context.write().insert(name.to_string(), rows);
    }
    pub fn remove_cte(&self, name: &str) {
        self.cte_context.write().remove(name);
        self.cte_columns.write().remove(name);
    }
}

impl Executor {
    fn eval_literal_sync(&self, expr: &Expr) -> Result<Value> {
        match expr {
            Expr::Literal(lit) => literal_to_value_sync(lit),
            Expr::Cast(inner, data_type) => {
                let v = self.eval_literal_sync(inner)?;
                self.cast_value(v, data_type)
            }
            Expr::TryCast(inner, data_type) => match self.eval_literal_sync(inner) {
                Ok(v) => self.cast_value(v, data_type),
                Err(_) => Ok(Value::Null),
            },
            Expr::UnaryPlus(inner) => self.eval_literal_sync(inner),
            Expr::UnaryMinus(inner) => {
                let v = self.eval_literal_sync(inner)?;
                match v {
                    Value::Integer(i) => Ok(Value::Integer(-i)),
                    Value::Float(f) => Ok(Value::Float(-f)),
                    Value::Null => Ok(Value::Null),
                    other => Err(LavinaError::Execution(format!(
                        "Unary minus not supported for {:?}",
                        other
                    ))),
                }
            }
            Expr::BinaryOp(l, op, r) => {
                let lv = self.eval_literal_sync(l)?;
                let rv = self.eval_literal_sync(r)?;
                self.eval_binary_op_sync(&lv, op, &rv)
            }
            _ => Err(LavinaError::Execution(format!(
                "Expected literal, got {:?}",
                expr
            ))),
        }
    }

    fn cast_value(&self, val: Value, data_type: &DataType) -> Result<Value> {
        if matches!(val, Value::Null) {
            return Ok(Value::Null);
        }
        match data_type {
            DataType::Int => match val {
                Value::Integer(i) => Ok(Value::Integer(i)),
                Value::Float(f) => Ok(Value::Integer(f as i64)),
                Value::String(s) => s
                    .trim()
                    .parse::<i64>()
                    .map(Value::Integer)
                    .or_else(|_| s.trim().parse::<f64>().map(|f| Value::Integer(f as i64)))
                    .map_err(|_| {
                        LavinaError::Execution(format!("Cannot cast '{}' to integer", s))
                    }),
                Value::Boolean(b) => Ok(Value::Integer(if b { 1 } else { 0 })),
                other => Err(LavinaError::Execution(format!(
                    "Cannot cast {:?} to integer",
                    other
                ))),
            },
            DataType::Float => match val {
                Value::Integer(i) => Ok(Value::Float(i as f64)),
                Value::Float(f) => Ok(Value::Float(f)),
                Value::String(s) => s.trim().parse::<f64>().map(Value::Float).map_err(|_| {
                    LavinaError::Execution(format!("Cannot cast '{}' to float", s))
                }),
                Value::Boolean(b) => Ok(Value::Float(if b { 1.0 } else { 0.0 })),
                other => Err(LavinaError::Execution(format!(
                    "Cannot cast {:?} to float",
                    other
                ))),
            },
            DataType::Text => Ok(Value::String(val.to_string())),
            DataType::Bool => match val {
                Value::Boolean(b) => Ok(Value::Boolean(b)),
                Value::Integer(i) => Ok(Value::Boolean(i != 0)),
                Value::Float(f) => Ok(Value::Boolean(f != 0.0)),
                Value::String(s) => {
                    let low = s.trim().to_lowercase();
                    Ok(Value::Boolean(matches!(
                        low.as_str(),
                        "true" | "t" | "1" | "yes" | "on" | "y"
                    )))
                }
                other => Err(LavinaError::Execution(format!(
                    "Cannot cast {:?} to boolean",
                    other
                ))),
            },
            DataType::Null => Ok(Value::Null),
        }
    }

    fn eval_binary_op_sync(&self, left: &Value, op: &BinaryOp, right: &Value) -> Result<Value> {
        if logic_3vl::propagates_null(op)
            && (matches!(left, Value::Null) || matches!(right, Value::Null))
        {
            return Ok(logic_3vl::eval_3vl_null(op, left, right));
        }
        match op {
            BinaryOp::Eq => Ok(Value::Boolean(left == right)),
            BinaryOp::Neq => Ok(Value::Boolean(left != right)),
            BinaryOp::Lt => Ok(Value::Boolean(left < right)),
            BinaryOp::Gt => Ok(Value::Boolean(left > right)),
            BinaryOp::Lte => Ok(Value::Boolean(left <= right)),
            BinaryOp::Gte => Ok(Value::Boolean(left >= right)),
            BinaryOp::RegExpMatch => eval_regex_match(left, right, false, false),
            BinaryOp::RegExpNotMatch => eval_regex_match(left, right, false, true),
            BinaryOp::RegExpMatchCaseInsensitive => eval_regex_match(left, right, true, false),
            BinaryOp::RegExpNotMatchCaseInsensitive => eval_regex_match(left, right, true, true),
            BinaryOp::Plus => match (left, right) {
                (Value::Integer(l), Value::Integer(r)) => Ok(Value::Integer(l.saturating_add(*r))),
                (Value::Float(l), Value::Float(r)) => Ok(Value::Float(l + r)),
                (Value::Integer(l), Value::Float(r)) => Ok(Value::Float(*l as f64 + r)),
                (Value::Float(l), Value::Integer(r)) => Ok(Value::Float(l + *r as f64)),
                (Value::String(l), Value::String(r)) => Ok(Value::String(l.clone() + r)),
                _ => {
                    if let (Some(l), Some(r)) = (numeric_for_arith(left), numeric_for_arith(right)) {
                        return Ok(Value::Float(l + r));
                    }
                    Err(LavinaError::Execution(format!(
                        "Unsupported + operation: {:?} + {:?}",
                        left, right
                    )))
                }
            },
            BinaryOp::Minus => match (left, right) {
                (Value::Integer(l), Value::Integer(r)) => Ok(Value::Integer(l.saturating_sub(*r))),
                (Value::Float(l), Value::Float(r)) => Ok(Value::Float(l - r)),
                (Value::Integer(l), Value::Float(r)) => Ok(Value::Float(*l as f64 - r)),
                (Value::Float(l), Value::Integer(r)) => Ok(Value::Float(l - *r as f64)),
                _ => {
                    if let (Some(l), Some(r)) = (numeric_for_arith(left), numeric_for_arith(right)) {
                        return Ok(Value::Float(l - r));
                    }
                    Err(LavinaError::Execution(format!(
                        "Unsupported - operation: {:?} - {:?}",
                        left, right
                    )))
                }
            },
            BinaryOp::Mul => match (left, right) {
                (Value::Integer(l), Value::Integer(r)) => Ok(Value::Integer(l.saturating_mul(*r))),
                (Value::Float(l), Value::Float(r)) => Ok(Value::Float(l * r)),
                (Value::Integer(l), Value::Float(r)) => Ok(Value::Float(*l as f64 * r)),
                (Value::Float(l), Value::Integer(r)) => Ok(Value::Float(l * *r as f64)),
                _ => {
                    if let (Some(l), Some(r)) = (numeric_for_arith(left), numeric_for_arith(right)) {
                        return Ok(Value::Float(l * r));
                    }
                    Err(LavinaError::Execution(format!(
                        "Unsupported * operation: {:?} * {:?}",
                        left, right
                    )))
                }
            },
            BinaryOp::Div => match (left, right) {
                (Value::Integer(l), Value::Integer(r)) if *r != 0 => Ok(Value::Integer(l / r)),
                (Value::Float(l), Value::Float(r)) if *r != 0.0 => Ok(Value::Float(l / r)),
                (Value::Integer(l), Value::Float(r)) if *r != 0.0 => Ok(Value::Float(*l as f64 / r)),
                (Value::Float(l), Value::Integer(r)) if *r != 0 => Ok(Value::Float(l / *r as f64)),
                _ => {
                    if let (Some(l), Some(r)) = (numeric_for_arith(left), numeric_for_arith(right)) {
                        if r != 0.0 {
                            return Ok(Value::Float(l / r));
                        }
                    }
                    Err(LavinaError::Execution(format!(
                        "Division by zero or unsupported: {:?} / {:?}",
                        left, right
                    )))
                }
            },
            BinaryOp::Mod => match (left, right) {
                (Value::Integer(l), Value::Integer(r)) if *r != 0 => Ok(Value::Integer(l % r)),
                (Value::Float(l), Value::Float(r)) if *r != 0.0 => Ok(Value::Float(l % r)),
                _ => {
                    if let (Some(l), Some(r)) = (numeric_for_arith(left), numeric_for_arith(right)) {
                        if r != 0.0 {
                            return Ok(Value::Float(l % r));
                        }
                    }
                    Err(LavinaError::Execution(format!(
                        "Unsupported MOD operation: {:?} % {:?}",
                        left, right
                    )))
                }
            },
            BinaryOp::And => {
                let l = left.as_bool().unwrap_or(false);
                let r = right.as_bool().unwrap_or(false);
                Ok(Value::Boolean(l && r))
            }
            BinaryOp::Or => {
                let l = left.as_bool().unwrap_or(false);
                let r = right.as_bool().unwrap_or(false);
                Ok(Value::Boolean(l || r))
            }
            BinaryOp::Like => {
                if left.is_null() || right.is_null() {
                    return Ok(Value::Null);
                }
                Ok(Value::Boolean(eval_like_pattern(
                    &left.to_string(),
                    &right.to_string(),
                    false,
                    None,
                )))
            }
            BinaryOp::ILike => {
                if left.is_null() || right.is_null() {
                    return Ok(Value::Null);
                }
                Ok(Value::Boolean(eval_like_pattern(
                    &left.to_string(),
                    &right.to_string(),
                    true,
                    None,
                )))
            }
            BinaryOp::BitAnd => match (left, right) {
                (Value::Integer(l), Value::Integer(r)) => Ok(Value::Integer(l & r)),
                _ => Err(LavinaError::Execution("BitAnd requires integers".to_string())),
            },
            BinaryOp::BitOr => match (left, right) {
                (Value::Integer(l), Value::Integer(r)) => Ok(Value::Integer(l | r)),
                _ => Err(LavinaError::Execution("BitOr requires integers".to_string())),
            },
            BinaryOp::BitXor => match (left, right) {
                (Value::Integer(l), Value::Integer(r)) => Ok(Value::Integer(l ^ r)),
                _ => Err(LavinaError::Execution("BitXor requires integers".to_string())),
            },
            BinaryOp::BitShiftLeft => match (left, right) {
                (Value::Integer(l), Value::Integer(r)) if *r >= 0 => Ok(Value::Integer(l << r)),
                _ => Err(LavinaError::Execution(
                    "BitShiftLeft requires non-negative integer".to_string(),
                )),
            },
            BinaryOp::BitShiftRight => match (left, right) {
                (Value::Integer(l), Value::Integer(r)) if *r >= 0 => Ok(Value::Integer(l >> r)),
                _ => Err(LavinaError::Execution(
                    "BitShiftRight requires non-negative integer".to_string(),
                )),
            },
            BinaryOp::Concat => Ok(Value::String(format!("{}{}", left, right))),
        }
    }

    fn eval_expr_sync(&self, expr: &Expr, row: &[Value], schema: &[String]) -> Result<Value> {
        match expr {
            Expr::Literal(_) => self.eval_literal_sync(expr),
            Expr::Column(name) => {
                if let Some(idx) = match_column_index(name, schema) {
                    if idx < row.len() {
                        return Ok(row[idx].clone());
                    }
                    return Err(LavinaError::Execution(format!(
                        "Column '{}' resolved to schema index {} but row has only {} value(s)",
                        name,
                        idx,
                        row.len()
                    )));
                }
                if let Ok(idx) = name.parse::<usize>() {
                    if idx < row.len() {
                        return Ok(row[idx].clone());
                    }
                }
                Err(LavinaError::Execution(format!(
                    "Column '{}' not found in row: schema has {} column(s)",
                    name,
                    schema.len()
                )))
            }
            Expr::QualifiedColumn { table, column } => {
                if let Some(idx) = match_qualified_index(table, column, schema) {
                    if idx < row.len() {
                        return Ok(row[idx].clone());
                    }
                }
                Err(LavinaError::Execution(format!(
                    "Column '{}.{}' not found",
                    table, column
                )))
            }
            Expr::Star => Err(LavinaError::Execution(
                "Star expression not allowed here".to_string(),
            )),
            Expr::Function {
                name,
                args,
                distinct,
                all,
            } => self.eval_function_sync(name, args, row, schema, *distinct, *all),
            Expr::FunctionStar(name) => {
                let upper = name.to_uppercase();
                if upper == "COUNT" {
                    Ok(Value::Integer(1))
                } else {
                    Err(LavinaError::Execution(format!(
                        "Function {} (*) not supported",
                        name
                    )))
                }
            }
            Expr::BinaryOp(left, op, right) => {
                let left_val = self.eval_expr_sync(left, row, schema)?;
                let right_val = self.eval_expr_sync(right, row, schema)?;
                self.eval_binary_op_sync(&left_val, op, &right_val)
            }
            Expr::Not(inner) => {
                let val = self.eval_expr_sync(inner, row, schema)?;
                let b = val.as_bool().unwrap_or(false);
                Ok(Value::Boolean(!b))
            }
            Expr::UnaryPlus(inner) => self.eval_expr_sync(inner, row, schema),
            Expr::UnaryMinus(inner) => {
                let val = self.eval_expr_sync(inner, row, schema)?;
                match val {
                    Value::Integer(i) => Ok(Value::Integer(-i)),
                    Value::Float(f) => Ok(Value::Float(-f)),
                    Value::Null => Ok(Value::Null),
                    _ => Err(LavinaError::Execution(format!(
                        "Unary minus not supported for {:?}",
                        val
                    ))),
                }
            }
            Expr::Like(left, right) => {
                let left_val = self.eval_expr_sync(left, row, schema)?;
                let right_val = self.eval_expr_sync(right, row, schema)?;
                if left_val.is_null() || right_val.is_null() {
                    return Ok(Value::Null);
                }
                Ok(Value::Boolean(eval_like_pattern(
                    &left_val.to_string(),
                    &right_val.to_string(),
                    false,
                    None,
                )))
            }
            Expr::NotLike(left, right) => {
                let left_val = self.eval_expr_sync(left, row, schema)?;
                let right_val = self.eval_expr_sync(right, row, schema)?;
                if left_val.is_null() || right_val.is_null() {
                    return Ok(Value::Null);
                }
                Ok(Value::Boolean(!eval_like_pattern(
                    &left_val.to_string(),
                    &right_val.to_string(),
                    false,
                    None,
                )))
            }
            Expr::In(expr, list) => {
                let val = self.eval_expr_sync(expr, row, schema)?;
                if matches!(val, Value::Null) {
                    return Ok(Value::Null);
                }
                let mut found_null = false;
                for item in list {
                    let item_val = self.eval_expr_sync(item, row, schema)?;
                    if matches!(item_val, Value::Null) {
                        found_null = true;
                        continue;
                    }
                    if val == item_val {
                        return Ok(Value::Boolean(true));
                    }
                }
                if found_null {
                    Ok(Value::Null)
                } else {
                    Ok(Value::Boolean(false))
                }
            }
            Expr::NotIn(expr, list) => {
                let val = self.eval_expr_sync(expr, row, schema)?;
                if matches!(val, Value::Null) {
                    return Ok(Value::Null);
                }
                let mut found_null = false;
                for item in list {
                    let item_val = self.eval_expr_sync(item, row, schema)?;
                    if matches!(item_val, Value::Null) {
                        found_null = true;
                        continue;
                    }
                    if val == item_val {
                        return Ok(Value::Boolean(false));
                    }
                }
                if found_null {
                    Ok(Value::Null)
                } else {
                    Ok(Value::Boolean(true))
                }
            }
            Expr::Between { expr, low, high } => {
                let val = self.eval_expr_sync(expr, row, schema)?;
                if matches!(val, Value::Null) {
                    return Ok(Value::Null);
                }
                let low_val = self.eval_expr_sync(low, row, schema)?;
                let high_val = self.eval_expr_sync(high, row, schema)?;
                if matches!(low_val, Value::Null) || matches!(high_val, Value::Null) {
                    return Ok(Value::Null);
                }
                Ok(Value::Boolean(val >= low_val && val <= high_val))
            }
            Expr::NotBetween { expr, low, high } => {
                let val = self.eval_expr_sync(expr, row, schema)?;
                if matches!(val, Value::Null) {
                    return Ok(Value::Null);
                }
                let low_val = self.eval_expr_sync(low, row, schema)?;
                let high_val = self.eval_expr_sync(high, row, schema)?;
                if matches!(low_val, Value::Null) || matches!(high_val, Value::Null) {
                    return Ok(Value::Null);
                }
                Ok(Value::Boolean(!(val >= low_val && val <= high_val)))
            }
            Expr::IsNull(inner) => {
                let val = self.eval_expr_sync(inner, row, schema)?;
                Ok(Value::Boolean(matches!(val, Value::Null)))
            }
            Expr::IsNotNull(inner) => {
                let val = self.eval_expr_sync(inner, row, schema)?;
                Ok(Value::Boolean(!matches!(val, Value::Null)))
            }
            Expr::IsTrue(inner) => {
                let val = self.eval_expr_sync(inner, row, schema)?;
                Ok(Value::Boolean(val.as_bool().unwrap_or(false)))
            }
            Expr::IsFalse(inner) => {
                let val = self.eval_expr_sync(inner, row, schema)?;
                Ok(Value::Boolean(
                    !matches!(val, Value::Null) && !val.as_bool().unwrap_or(true),
                ))
            }
            Expr::IsUnknown(inner) => {
                let val = self.eval_expr_sync(inner, row, schema)?;
                Ok(Value::Boolean(matches!(val, Value::Null)))
            }
            Expr::IsNotTrue(inner) => {
                let val = self.eval_expr_sync(inner, row, schema)?;
                Ok(Value::Boolean(!val.as_bool().unwrap_or(false)))
            }
            Expr::IsNotFalse(inner) => {
                let val = self.eval_expr_sync(inner, row, schema)?;
                Ok(Value::Boolean(val.as_bool().unwrap_or(true)))
            }
            Expr::IsNotUnknown(inner) => {
                let val = self.eval_expr_sync(inner, row, schema)?;
                Ok(Value::Boolean(!matches!(val, Value::Null)))
            }
            Expr::IsDistinctFrom(l, r, negated) => {
                let lv = self.eval_expr_sync(l, row, schema)?;
                let rv = self.eval_expr_sync(r, row, schema)?;
                let both_null = lv.is_null() && rv.is_null();
                let distinct = if both_null {
                    false
                } else if lv.is_null() || rv.is_null() {
                    true
                } else {
                    lv != rv
                };
                Ok(Value::Boolean(if *negated { !distinct } else { distinct }))
            }
            Expr::Cast(inner, data_type) => {
                let val = self.eval_expr_sync(inner, row, schema)?;
                self.cast_value(val, data_type)
            }
            Expr::TryCast(inner, data_type) => match self.eval_expr_sync(inner, row, schema) {
                Ok(val) => self.cast_value(val, data_type),
                Err(_) => Ok(Value::Null),
            },
            Expr::Case {
                operand,
                when_then,
                else_result,
            } => {
                let case_val = if let Some(op) = operand {
                    Some(self.eval_expr_sync(op, row, schema)?)
                } else {
                    None
                };
                for (when, then) in when_then {
                    let when_val = self.eval_expr_sync(when, row, schema)?;
                    let condition = if let Some(ref cv) = case_val {
                        when_val == *cv
                    } else {
                        when_val.as_bool().unwrap_or(false)
                    };
                    if condition {
                        return self.eval_expr_sync(then, row, schema);
                    }
                }
                if let Some(else_expr) = else_result {
                    self.eval_expr_sync(else_expr, row, schema)
                } else {
                    Ok(Value::Null)
                }
            }
            Expr::Parameter { .. } => Err(LavinaError::Execution(
                "Parameter expression cannot be evaluated here".to_string(),
            )),
        }
    }

    fn eval_function_sync(
        &self,
        name: &str,
        args: &[Expr],
        row: &[Value],
        schema: &[String],
        _distinct: bool,
        _all: bool,
    ) -> Result<Value> {
        let upper = name.to_uppercase();
        if self.aggregates.is_aggregate(&upper) {
            return Ok(Value::Null);
        }
        if let Some(func) = self.functions.get(&upper) {
            let mut arg_vals = Vec::with_capacity(args.len());
            for arg in args {
                arg_vals.push(self.eval_expr_sync(arg, row, schema)?);
            }
            return func(&arg_vals).map_err(LavinaError::Execution);
        }
        Err(LavinaError::Execution(format!("Unknown function: {}", name)))
    }

    fn eval_condition_sync(&self, expr: &Expr, row: &[Value], schema: &[String]) -> Result<bool> {
        let val = self.eval_expr_sync(expr, row, schema)?;
        Ok(val.as_bool().unwrap_or(false))
    }

    pub fn eval_expr_public(&self, expr: &Expr, row: &[Value], schema: &[String]) -> Result<Value> {
        self.eval_expr_sync(expr, row, schema)
    }

    pub fn eval_condition_public(
        &self,
        expr: &Expr,
        row: &[Value],
        schema: &[String],
    ) -> Result<bool> {
        let val = self.eval_expr_sync(expr, row, schema)?;
        Ok(val.as_bool().unwrap_or(false))
    }

    pub fn eval_binary_op_public(&self, left: &Value, op: &BinaryOp, right: &Value) -> Result<Value> {
        self.eval_binary_op_sync(left, op, right)
    }

    pub fn eval_function_public(&self, name: &str, arg_vals: &[Value]) -> Result<Value> {
        let upper = name.to_uppercase();
        if self.aggregates.is_aggregate(&upper) {
            return Ok(Value::Null);
        }
        if let Some(func) = self.functions.get(&upper) {
            return func(arg_vals).map_err(LavinaError::Execution);
        }
        Err(LavinaError::Execution(format!("Unknown function: {}", name)))
    }

    pub fn expr_has_subquery_public(&self, expr: &Expr) -> bool {
        expr_has_subquery(expr)
    }

    fn validate_check_constraints(
        &self,
        table: &str,
        schema: &[ColumnDef],
        row: &Row,
        col_names: &[String],
    ) -> Result<()> {
        for (idx, col_def) in schema.iter().enumerate() {
            for constraint in &col_def.constraints {
                if let ColumnConstraint::Check(expr) = constraint {
                    let val = row.get(idx).cloned().unwrap_or(Value::Null);
                    if matches!(val, Value::Null) {
                        continue;
                    }
                    let passes = self.eval_condition_sync(expr, row, col_names)?;
                    if !passes {
                        return Err(LavinaError::Constraint(format!(
                            "CHECK constraint on table '{}' column '{}' violated",
                            table, col_def.name
                        )));
                    }
                }
            }
        }
        Ok(())
    }
}

impl Executor {
    #[async_recursion]
    pub async fn execute(&self, statement: &Statement) -> Result<ResultSet> {
        trace!("Executing statement: {:?}", statement);
        match statement {
            Statement::Select(stmt) => self.execute_select(stmt).await,
            Statement::Insert(stmt) => self.execute_insert(stmt).await,
            Statement::Update(stmt) => self.execute_update(stmt).await,
            Statement::Delete(stmt) => self.execute_delete(stmt).await,
            Statement::CreateTable(stmt) => self.execute_create_table(stmt).await,
            Statement::DropTable(stmt) => self.execute_drop_table(stmt).await,
            Statement::CreateIndex(stmt) => self.execute_create_index(stmt).await,
            Statement::DropIndex(stmt) => self.execute_drop_index(stmt).await,
            Statement::Begin(stmt) => self.execute_begin(stmt).await,
            Statement::Commit(_) => self.execute_commit().await,
            Statement::Rollback(_) => self.execute_rollback().await,
            Statement::Noop => Ok(vec![]),
        }
    }

    pub async fn execute_single(&self, statement: &Statement) -> Result<Option<Row>> {
        let results = self.execute(statement).await?;
        Ok(results.into_iter().next())
    }

    pub async fn execute_scalar(&self, statement: &Statement) -> Result<Option<Value>> {
        if let Some(row) = self.execute_single(statement).await? {
            if let Some(value) = row.into_iter().next() {
                return Ok(Some(value));
            }
        }
        Ok(None)
    }

    async fn scan_table_factor(&self, tf: &TableFactor) -> Result<(Vec<Row>, Vec<String>)> {
        match tf {
            TableFactor::Table { name, .. } => {
                if let Some(cte_rows) = self.get_cte_rows(name) {
                    let cols = self.get_cte_columns(name).unwrap_or_default();
                    return Ok((cte_rows, cols));
                }
                let col_names: Vec<String> = (*self.get_col_names_arc(name).await?).clone();
                let rows = self
                    .storage
                    .scan_table(name)
                    .await
                    .map_err(LavinaError::Storage)?;
                Ok((rows, col_names))
            }
        }
    }

    async fn execute_select(&self, stmt: &SelectStmt) -> Result<ResultSet> {
        let mut rows: Vec<Row> = Vec::new();
        let mut col_names: Vec<String> = Vec::new();
        if stmt.from.is_empty() {
            rows.push(Vec::new());
        } else {
            let (r, c) = self.scan_table_factor(&stmt.from[0]).await?;
            rows = r;
            col_names = c;
            for extra in &stmt.from[1..] {
                let (r2, c2) = self.scan_table_factor(extra).await?;
                let mut combined_rows = Vec::new();
                for a in &rows {
                    for b in &r2 {
                        let mut combined = a.clone();
                        combined.extend(b.clone());
                        combined_rows.push(combined);
                    }
                }
                rows = combined_rows;
                col_names.extend(c2);
            }
        }

        for join in &stmt.joins {
            let (r2, c2) = self.scan_table_factor(&join.relation).await?;
            let mut new_cols = col_names.clone();
            new_cols.extend(c2.clone());
            let mut combined_rows = Vec::new();
            for a in &rows {
                for b in &r2 {
                    let mut combined = a.clone();
                    combined.extend(b.clone());
                    let keep = match &join.condition {
                        JoinCondition::On(expr) => {
                            self.eval_condition_sync(expr, &combined, &new_cols)?
                        }
                        JoinCondition::Using(_) => true,
                        JoinCondition::None => true,
                    };
                    if keep {
                        combined_rows.push(combined);
                    }
                }
            }
            rows = combined_rows;
            col_names = new_cols;
        }

        if let Some(where_clause) = &stmt.where_clause {
            let mut filtered = Vec::new();
            for row in rows {
                if self.eval_condition_sync(where_clause, &row, &col_names)? {
                    filtered.push(row);
                }
            }
            rows = filtered;
        }

        let has_agg = stmt.columns.iter().any(|i| match i {
            SelectItem::ExprWithAlias { expr, .. } => expr_has_aggregate(expr),
            _ => false,
        });

        if has_agg {
            rows = self.aggregate_rows(rows, stmt, &col_names)?;
        } else {
            let mut projected: Vec<Row> = Vec::with_capacity(rows.len());
            for row in &rows {
                let mut proj = Vec::with_capacity(stmt.columns.len());
                for item in &stmt.columns {
                    match item {
                        SelectItem::Star => proj.extend(row.clone()),
                        SelectItem::ExprWithAlias { expr, .. } => {
                            proj.push(self.eval_expr_sync(expr, row, &col_names)?)
                        }
                    }
                }
                projected.push(proj);
            }
            rows = projected;
        }

        if stmt.distinct {
            rows = dedup_rows(rows);
        }

        if !stmt.order_by.is_empty() {
            for ob in stmt.order_by.iter().rev() {
                rows.sort_by(|a, b| {
                    let va = self
                        .eval_expr_sync(&ob.expr, a, &col_names)
                        .unwrap_or(Value::Null);
                    let vb = self
                        .eval_expr_sync(&ob.expr, b, &col_names)
                        .unwrap_or(Value::Null);
                    let ord = va.cmp(&vb);
                    if ob.asc {
                        ord
                    } else {
                        ord.reverse()
                    }
                });
            }
        }

        if let Some(limit_n) = stmt.limit {
            let offset = stmt.offset.unwrap_or(0) as usize;
            rows = rows
                .into_iter()
                .skip(offset)
                .take(limit_n as usize)
                .collect();
        } else if let Some(offset_n) = stmt.offset {
            rows = rows.into_iter().skip(offset_n as usize).collect();
        }

        self.check_result_size(&rows, "SELECT")?;
        Ok(rows)
    }

    fn aggregate_rows(
        &self,
        rows: Vec<Row>,
        stmt: &SelectStmt,
        col_names: &[String],
    ) -> Result<ResultSet> {
        if rows.is_empty() {
            let mut proj = Vec::with_capacity(stmt.columns.len());
            for item in &stmt.columns {
                match item {
                    SelectItem::Star => {}
                    SelectItem::ExprWithAlias { expr, .. } => {
                        if let Some(v) = compute_aggregate_empty(expr)? {
                            proj.push(v);
                        } else {
                            proj.push(Value::Null);
                        }
                    }
                }
            }
            return Ok(vec![proj]);
        }
        let mut proj = Vec::with_capacity(stmt.columns.len());
        for item in &stmt.columns {
            match item {
                SelectItem::Star => {}
                SelectItem::ExprWithAlias { expr, .. } => {
                    proj.push(self.eval_aggregate_on_group(expr, &rows, col_names)?);
                }
            }
        }
        Ok(vec![proj])
    }

    fn eval_aggregate_on_group(
        &self,
        expr: &Expr,
        rows: &[Row],
        col_names: &[String],
    ) -> Result<Value> {
        match expr {
            Expr::Function { name, args, .. } => {
                let upper = name.to_uppercase();
                if self.aggregates.is_aggregate(&upper) {
                    return self.eval_aggregate_function(&upper, args, rows, col_names);
                }
                Err(LavinaError::Execution(format!(
                    "Non-aggregate function in aggregate projection: {}",
                    name
                )))
            }
            Expr::FunctionStar(name) => {
                let upper = name.to_uppercase();
                if upper == "COUNT" {
                    return Ok(Value::Integer(rows.len() as i64));
                }
                Err(LavinaError::Execution(format!(
                    "Function {} (*) not supported",
                    name
                )))
            }
            Expr::Literal(_) => self.eval_literal_sync(expr),
            _ => Err(LavinaError::Execution(
                "Mixed aggregate/non-aggregate projection not supported in MVP".to_string(),
            )),
        }
    }

    fn eval_aggregate_function(
        &self,
        name: &str,
        args: &[Expr],
        rows: &[Row],
        col_names: &[String],
    ) -> Result<Value> {
        match name {
            "COUNT" => {
                if args.is_empty() {
                    return Ok(Value::Integer(rows.len() as i64));
                }
                let mut count = 0i64;
                for row in rows {
                    let v = self.eval_expr_sync(&args[0], row, col_names)?;
                    if !v.is_null() {
                        count += 1;
                    }
                }
                Ok(Value::Integer(count))
            }
            "SUM" => {
                if args.is_empty() {
                    return Ok(Value::Null);
                }
                let mut sum_i: i64 = 0;
                let mut sum_f: f64 = 0.0;
                let mut is_float = false;
                let mut any = false;
                for row in rows {
                    let v = self.eval_expr_sync(&args[0], row, col_names)?;
                    match v {
                        Value::Integer(i) => {
                            sum_i = sum_i.saturating_add(i);
                            sum_f += i as f64;
                            any = true;
                        }
                        Value::Float(f) => {
                            sum_f += f;
                            is_float = true;
                            any = true;
                        }
                        _ => {}
                    }
                }
                if !any {
                    return Ok(Value::Null);
                }
                if is_float {
                    Ok(Value::Float(sum_f))
                } else {
                    Ok(Value::Integer(sum_i))
                }
            }
            "AVG" => {
                if args.is_empty() {
                    return Ok(Value::Null);
                }
                let mut sum = 0.0f64;
                let mut n = 0i64;
                for row in rows {
                    let v = self.eval_expr_sync(&args[0], row, col_names)?;
                    if let Some(f) = numeric_for_arith(&v) {
                        sum += f;
                        n += 1;
                    }
                }
                if n == 0 {
                    Ok(Value::Null)
                } else {
                    Ok(Value::Float(sum / n as f64))
                }
            }
            "MIN" => {
                if args.is_empty() {
                    return Ok(Value::Null);
                }
                let mut best: Option<Value> = None;
                for row in rows {
                    let v = self.eval_expr_sync(&args[0], row, col_names)?;
                    if v.is_null() {
                        continue;
                    }
                    match &best {
                        None => best = Some(v),
                        Some(b) => {
                            if v < *b {
                                best = Some(v);
                            }
                        }
                    }
                }
                Ok(best.unwrap_or(Value::Null))
            }
            "MAX" => {
                if args.is_empty() {
                    return Ok(Value::Null);
                }
                let mut best: Option<Value> = None;
                for row in rows {
                    let v = self.eval_expr_sync(&args[0], row, col_names)?;
                    if v.is_null() {
                        continue;
                    }
                    match &best {
                        None => best = Some(v),
                        Some(b) => {
                            if v > *b {
                                best = Some(v);
                            }
                        }
                    }
                }
                Ok(best.unwrap_or(Value::Null))
            }
            _ => Err(LavinaError::Execution(format!(
                "Aggregate {} not supported in MVP",
                name
            ))),
        }
    }

    async fn execute_insert(&self, stmt: &InsertStmt) -> Result<ResultSet> {
        let table_name = &stmt.table;
        let schema_arc = self.get_table_schema_arc(table_name).await?;
        let col_names_arc = self.get_col_names_arc(table_name).await?;
        let schema: &[ColumnDef] = schema_arc.as_ref();
        let col_names: &[String] = col_names_arc.as_ref();
        let flags = self.table_flags(table_name);
        let target_cols: Vec<usize> = if stmt.columns.is_empty() {
            (0..schema.len()).collect()
        } else {
            let mut indices = Vec::with_capacity(stmt.columns.len());
            for col in &stmt.columns {
                if let Some(idx) = col_names.iter().position(|c| c == col) {
                    indices.push(idx);
                } else {
                    return Err(LavinaError::Metadata(format!(
                        "Column '{}' not found in table '{}'",
                        col, table_name
                    )));
                }
            }
            indices
        };

        let mut rows_to_insert = Vec::with_capacity(stmt.values.len());
        for value_row in &stmt.values {
            if value_row.len() != target_cols.len() {
                return Err(LavinaError::Execution(format!(
                    "Value count {} does not match column count {}",
                    value_row.len(),
                    target_cols.len()
                )));
            }
            let mut row = vec![Value::Null; schema.len()];
            for (i, col_def) in schema.iter().enumerate() {
                if let Some(ref default_expr) = col_def.default {
                    row[i] = self.eval_expr_sync(default_expr, &[], col_names)?;
                }
            }
            let mut specified: HashSet<usize> = HashSet::new();
            for (i, expr) in value_row.iter().enumerate() {
                let col_idx = target_cols[i];
                specified.insert(col_idx);
                row[col_idx] = self.eval_expr_sync(expr, &[], col_names)?;
            }
            for (i, col_def) in schema.iter().enumerate() {
                if specified.contains(&i) {
                    continue;
                }
                if matches!(row[i], Value::Null) && !col_def.nullable && col_def.default.is_none() {
                    return Err(LavinaError::Constraint(format!(
                        "Column '{}' is NOT NULL without DEFAULT value",
                        col_def.name
                    )));
                }
            }
            if !col_def_is_nullable_ok(&row, schema) {
                return Err(LavinaError::Constraint(
                    "NOT NULL constraint violated".to_string(),
                ));
            }
            if flags.has_check {
                self.validate_check_constraints(table_name, schema, &row, col_names)?;
            }
            rows_to_insert.push(row);
        }

        let inserted_count = rows_to_insert.len();
        let assigned_ids = self
            .storage
            .insert_rows_returning_ids(table_name, rows_to_insert.clone())
            .await
            .map_err(LavinaError::Storage)?;

        for (id, row) in assigned_ids.iter().zip(rows_to_insert.iter()) {
            self.maintain_indexes_for_batch(
                table_name,
                col_names,
                &[(*id, None, Some(row))],
            )?;
            self.push_undo(UndoOp::Insert {
                table: table_name.clone(),
                row_id: *id,
            });
        }

        if let Some(returning) = &stmt.returning {
            let expanded = self.expand_returning_star(returning, col_names);
            let mut result_rows = Vec::with_capacity(rows_to_insert.len());
            for row in rows_to_insert {
                let mut proj_row = Vec::with_capacity(expanded.len());
                for expr in &expanded {
                    proj_row.push(self.eval_expr_sync(expr, &row, col_names)?);
                }
                result_rows.push(proj_row);
            }
            self.check_result_size(&result_rows, "INSERT ... RETURNING")?;
            Ok(result_rows)
        } else {
            Ok(vec![vec![Value::String(format!(
                "INSERT 0 {}",
                inserted_count
            ))]])
        }
    }

    fn expand_returning_star(&self, returning: &[Expr], col_names: &[String]) -> Vec<Expr> {
        let mut out = Vec::with_capacity(returning.len());
        for e in returning {
            if matches!(e, Expr::Star) {
                for name in col_names {
                    out.push(Expr::Column(name.clone()));
                }
            } else {
                out.push(e.clone());
            }
        }
        out
    }

    async fn execute_update(&self, stmt: &UpdateStmt) -> Result<ResultSet> {
        let table_name = &stmt.table;
        let col_names_arc = self.get_col_names_arc(table_name).await?;
        let col_names: &[String] = col_names_arc.as_ref();
        let schema_arc = self.get_table_schema_arc(table_name).await?;
        let schema: &[ColumnDef] = schema_arc.as_ref();
        let flags = self.table_flags(table_name);

        let pairs = self
            .storage
            .scan_table_with_ids(table_name)
            .await
            .map_err(LavinaError::Storage)?;

        let mut to_update: Vec<(u64, Row, Row)> = Vec::new();
        for (id, row) in pairs {
            let keep = match &stmt.where_clause {
                Some(where_clause) => self.eval_condition_sync(where_clause, &row, col_names)?,
                None => true,
            };
            if !keep {
                continue;
            }
            let mut new_row = row.clone();
            for assign in &stmt.assignments {
                if let Some(idx) = col_names.iter().position(|c| c == &assign.column) {
                    let new_val = self.eval_expr_sync(&assign.value, &row, col_names)?;
                    if !schema[idx].nullable && new_val.is_null() {
                        return Err(LavinaError::Constraint(format!(
                            "Column '{}' cannot be NULL",
                            assign.column
                        )));
                    }
                    new_row[idx] = new_val;
                } else {
                    return Err(LavinaError::Metadata(format!(
                        "Column '{}' not found in table '{}'",
                        assign.column, table_name
                    )));
                }
            }
            if flags.has_check {
                self.validate_check_constraints(table_name, schema, &new_row, col_names)?;
            }
            to_update.push((id, row, new_row));
        }

        let updated_count = to_update.len();
        if !to_update.is_empty() {
            let pairs: Vec<(u64, Row)> = to_update
                .iter()
                .map(|(id, _, new_row)| (*id, new_row.clone()))
                .collect();
            self.storage
                .update_rows_by_ids(table_name, &pairs)
                .await
                .map_err(LavinaError::Storage)?;
        }

        for (id, old_row, new_row) in &to_update {
            self.maintain_indexes_for_batch(
                table_name,
                col_names,
                &[(*id, Some(old_row), Some(new_row))],
            )?;
            self.push_undo(UndoOp::Update {
                table: table_name.clone(),
                row_id: *id,
                old_row: old_row.clone(),
            });
        }

        if let Some(returning) = &stmt.returning {
            let expanded = self.expand_returning_star(returning, col_names);
            let mut result_rows = Vec::with_capacity(to_update.len());
            for (_id, _old, new_row) in &to_update {
                let mut proj = Vec::with_capacity(expanded.len());
                for expr in &expanded {
                    proj.push(self.eval_expr_sync(expr, new_row, col_names)?);
                }
                result_rows.push(proj);
            }
            self.check_result_size(&result_rows, "UPDATE ... RETURNING")?;
            Ok(result_rows)
        } else {
            Ok(vec![vec![Value::String(format!("UPDATE {}", updated_count))]])
        }
    }

    async fn execute_delete(&self, stmt: &DeleteStmt) -> Result<ResultSet> {
        let table_name = &stmt.table;
        let col_names_arc = self.get_col_names_arc(table_name).await?;
        let col_names: &[String] = col_names_arc.as_ref();

        let pairs = self
            .storage
            .scan_table_with_ids(table_name)
            .await
            .map_err(LavinaError::Storage)?;

        let mut to_delete: Vec<(u64, Row)> = Vec::new();
        for (id, row) in pairs {
            let keep = match &stmt.where_clause {
                Some(where_clause) => self.eval_condition_sync(where_clause, &row, col_names)?,
                None => true,
            };
            if keep {
                to_delete.push((id, row));
            }
        }

        let deleted_count = to_delete.len();
        if !to_delete.is_empty() {
            let ids: Vec<u64> = to_delete.iter().map(|(id, _)| *id).collect();
            self.storage
                .delete_rows_by_ids(table_name, &ids)
                .await
                .map_err(LavinaError::Storage)?;
        }

        for (id, old_row) in &to_delete {
            self.remove_indexes_for_row(table_name, col_names, *id, old_row)?;
            self.push_undo(UndoOp::Delete {
                table: table_name.clone(),
                row_id: *id,
                old_row: old_row.clone(),
            });
        }

        if let Some(returning) = &stmt.returning {
            let expanded = self.expand_returning_star(returning, col_names);
            let mut result_rows = Vec::with_capacity(to_delete.len());
            for (_id, old_row) in &to_delete {
                let mut proj = Vec::with_capacity(expanded.len());
                for expr in &expanded {
                    proj.push(self.eval_expr_sync(expr, old_row, col_names)?);
                }
                result_rows.push(proj);
            }
            self.check_result_size(&result_rows, "DELETE ... RETURNING")?;
            Ok(result_rows)
        } else {
            Ok(vec![vec![Value::String(format!("DELETE {}", deleted_count))]])
        }
    }

    fn maintain_indexes_for_batch(
        &self,
        table: &str,
        col_names: &[String],
        pairs: &[(u64, Option<&Row>, Option<&Row>)],
    ) -> Result<()> {
        if pairs.is_empty() {
            return Ok(());
        }
        let indexes: Arc<Vec<Index>> = self.index_manager.get_indexes_for_table(table);
        if indexes.is_empty() {
            return Ok(());
        }
        for index in indexes.iter() {
            let col_positions: Vec<Option<usize>> = index
                .def
                .columns
                .iter()
                .map(|c| col_names.iter().position(|n| n == c))
                .collect();
            let mut deletes: Vec<(Value, u64)> = Vec::new();
            let mut inserts: Vec<(Value, u64)> = Vec::new();
            for (row_id, old_row, new_row) in pairs {
                let old_key = old_row.and_then(|r| index.key_from_row(r, &col_positions));
                let new_key = new_row.and_then(|r| index.key_from_row(r, &col_positions));
                if old_key == new_key {
                    continue;
                }
                if let Some(k) = old_key {
                    deletes.push((k, *row_id));
                }
                if let Some(k) = new_key {
                    inserts.push((k, *row_id));
                }
            }
            if !deletes.is_empty() {
                let _ = index.delete_batch(&deletes);
            }
            if !inserts.is_empty() {
                index.insert_batch(&inserts).map_err(LavinaError::Index)?;
            }
        }
        Ok(())
    }

    fn remove_indexes_for_row(
        &self,
        table: &str,
        col_names: &[String],
        row_id: u64,
        row: &Row,
    ) -> Result<()> {
        let indexes: Arc<Vec<Index>> = self.index_manager.get_indexes_for_table(table);
        if indexes.is_empty() {
            return Ok(());
        }
        for index in indexes.iter() {
            let col_positions: Vec<Option<usize>> = index
                .def
                .columns
                .iter()
                .map(|c| col_names.iter().position(|n| n == c))
                .collect();
            if let Some(key) = index.key_from_row(row, &col_positions) {
                let _ = index.delete(&key, row_id);
            }
        }
        Ok(())
    }
}

impl Executor {
    async fn execute_create_table(&self, stmt: &CreateTableStmt) -> Result<ResultSet> {
        if self.metadata.table_exists(&stmt.name).await.unwrap_or(false) {
            if stmt.if_not_exists {
                return Ok(vec![vec![Value::String(format!(
                    "Table '{}' already exists",
                    stmt.name
                ))]]);
            }
            return Err(LavinaError::table_already_exists(&stmt.name));
        }
        if let Err(e) = self.storage.create_table(&stmt.name, &stmt.columns).await {
            return Err(LavinaError::Storage(e));
        }
        if let Err(e) = self
            .metadata
            .create_table(&stmt.name, &stmt.columns)
            .await
        {
            let _ = self.storage.drop_table(&stmt.name, true).await;
            return Err(LavinaError::Metadata(e));
        }
        if let Err(e) = self
            .create_constraint_indexes_for_executor(&stmt.name, &stmt.columns, &stmt.constraints)
            .await
        {
            warn!(
                "execute_create_table('{}'): constraint index creation failed: {}. Rolling back.",
                stmt.name, e
            );
            let _ = self.storage.drop_table(&stmt.name, true).await;
            let _ = self.metadata.drop_table(&stmt.name).await;
            self.invalidate_schema_cache(&stmt.name);
            return Err(e);
        }
        self.invalidate_schema_cache(&stmt.name);
        info!("Table '{}' created", stmt.name);
        Ok(vec![vec![Value::String(format!(
            "Table '{}' created",
            stmt.name
        ))]])
    }

    pub(crate) async fn create_constraint_indexes_for_executor(
        &self,
        table: &str,
        columns: &[ColumnDef],
        constraints: &[TableConstraint],
    ) -> Result<()> {
        let specs = collect_constraint_index_specs(table, columns, constraints);
        if specs.is_empty() {
            return Ok(());
        }
        let schema_set: HashSet<&str> = columns.iter().map(|c| c.name.as_str()).collect();
        let mut created: Vec<String> = Vec::with_capacity(specs.len());
        for (idx_name, idx_cols) in &specs {
            if self.index_manager.has_index(idx_name) {
                continue;
            }
            for c in idx_cols {
                if !schema_set.contains(c.as_str()) {
                    for n in &created {
                        let _ = self.index_manager.drop_index(n);
                    }
                    return Err(LavinaError::Index(format!(
                        "cannot create index '{}': column '{}' not in schema of '{}'",
                        idx_name, c, table
                    )));
                }
            }
            let def = IndexDef {
                name: idx_name.clone(),
                table: table.to_string(),
                columns: idx_cols.clone(),
                index_type: IndexType::Unique,
            };
            if let Err(e) = self.index_manager.create_index(def) {
                for n in &created {
                    let _ = self.index_manager.drop_index(n);
                }
                return Err(LavinaError::Index(e));
            }
            created.push(idx_name.clone());
        }
        Ok(())
    }

    async fn execute_drop_table(&self, stmt: &DropTableStmt) -> Result<ResultSet> {
        let name = &stmt.name;
        let meta_exists = self.metadata.table_exists(name).await.unwrap_or(false);
        if !meta_exists {
            if stmt.if_exists {
                return Ok(vec![vec![Value::String(format!(
                    "Table '{}' does not exist",
                    name
                ))]]);
            }
            return Err(LavinaError::table_not_found(name));
        }
        if let Err(e) = self.metadata.drop_table(name).await {
            return Err(LavinaError::Metadata(e));
        }
        if let Err(e) = self.storage.drop_table(name, true).await {
            warn!("storage.drop_table('{}') failed: {}", name, e);
        }
        let indexes = self.index_manager.get_indexes_for_table(name);
        for idx in indexes.iter() {
            let idx_name = idx.def.name.clone();
            let _ = self.index_manager.drop_index(&idx_name);
        }
        self.invalidate_schema_cache(name);
        info!("Table '{}' dropped", name);
        Ok(vec![vec![Value::String("Tables dropped".to_string())]])
    }

    async fn execute_create_index(&self, stmt: &CreateIndexStmt) -> Result<ResultSet> {
        if !self.metadata.table_exists(&stmt.table).await? {
            return Err(LavinaError::table_not_found(&stmt.table));
        }
        if self.index_manager.has_index(&stmt.name) {
            if stmt.if_not_exists {
                return Ok(vec![vec![Value::String(format!(
                    "Index '{}' already exists",
                    stmt.name
                ))]]);
            }
            return Err(LavinaError::Index(format!(
                "Index '{}' already exists",
                stmt.name
            )));
        }
        let idx_type = if stmt.unique {
            IndexType::Unique
        } else {
            IndexType::BTree
        };
        let def = IndexDef {
            name: stmt.name.clone(),
            table: stmt.table.clone(),
            columns: stmt.columns.clone(),
            index_type: idx_type,
        };
        self.index_manager
            .create_index(def)
            .map_err(LavinaError::Index)?;
        self.backfill_index(&stmt.name, &stmt.table, &stmt.columns)
            .await?;
        info!("Index '{}' created on '{}'", stmt.name, stmt.table);
        Ok(vec![vec![Value::String(format!(
            "Index '{}' created",
            stmt.name
        ))]])
    }

    async fn backfill_index(&self, index_name: &str, table: &str, columns: &[String]) -> Result<()> {
        let col_positions: Vec<Option<usize>> = {
            let schema = self
                .storage
                .get_table_schema(table)
                .await
                .map_err(LavinaError::Storage)?;
            let names: Vec<&String> = schema.iter().map(|c| &c.name).collect();
            let mut positions = Vec::with_capacity(columns.len());
            for col_name in columns {
                match names.iter().position(|c| *c == col_name) {
                    Some(i) => positions.push(Some(i)),
                    None => {
                        return Err(LavinaError::Index(format!(
                            "Column '{}' not found in table '{}'",
                            col_name, table
                        )))
                    }
                }
            }
            positions
        };
        let pairs = self
            .storage
            .scan_table_with_ids(table)
            .await
            .map_err(LavinaError::Storage)?;
        if pairs.is_empty() {
            return Ok(());
        }
        let index = self.index_manager.get_index(index_name).ok_or_else(|| {
            LavinaError::Index(format!("Index '{}' disappeared during backfill", index_name))
        })?;
        let mut batch: Vec<(Value, u64)> = Vec::with_capacity(pairs.len());
        for (row_id, row) in pairs {
            if let Some(key) = index.key_from_row(&row, &col_positions) {
                batch.push((key, row_id));
            }
        }
        if !batch.is_empty() {
            index.insert_batch(&batch).map_err(LavinaError::Index)?;
        }
        Ok(())
    }

    async fn execute_drop_index(&self, stmt: &DropIndexStmt) -> Result<ResultSet> {
        let exists = self.index_manager.has_index(&stmt.name);
        if !exists && stmt.if_exists {
            return Ok(vec![vec![Value::String(format!(
                "Index '{}' does not exist",
                stmt.name
            ))]]);
        }
        if !exists && !stmt.if_exists {
            return Err(LavinaError::Index(format!(
                "Index '{}' not found",
                stmt.name
            )));
        }
        self.index_manager
            .drop_index(&stmt.name)
            .map_err(LavinaError::Index)?;
        info!("Index '{}' dropped", stmt.name);
        Ok(vec![vec![Value::String(format!(
            "Index '{}' dropped",
            stmt.name
        ))]])
    }

    async fn execute_begin(&self, _stmt: &BeginStmt) -> Result<ResultSet> {
        {
            let guard = self.tx_state.lock();
            if guard.is_some() {
                return Err(LavinaError::Transaction(
                    "already in transaction".to_string(),
                ));
            }
        }
        let id = self.tx_counter.fetch_add(1, AtomicOrdering::AcqRel);
        let mut guard = self.tx_state.lock();
        *guard = Some(TxState {
            id,
            undo_log: Vec::new(),
        });
        Ok(vec![vec![Value::String(format!(
            "BEGIN TRANSACTION (ID: {})",
            id
        ))]])
    }

    async fn execute_commit(&self) -> Result<ResultSet> {
        {
            let guard = self.tx_state.lock();
            if guard.is_none() {
                return Err(LavinaError::Transaction(
                    "No active transaction".to_string(),
                ));
            }
        }
        let mut guard = self.tx_state.lock();
        *guard = None;
        Ok(vec![vec![Value::String("COMMIT".to_string())]])
    }

    async fn execute_rollback(&self) -> Result<ResultSet> {
        let undo_ops: Vec<UndoOp> = {
            let mut guard = self.tx_state.lock();
            match guard.as_mut() {
                Some(tx) => {
                    let ops = std::mem::take(&mut tx.undo_log);
                    *guard = None;
                    ops
                }
                None => {
                    return Err(LavinaError::Transaction(
                        "No active transaction".to_string(),
                    ))
                }
            }
        };
        for op in undo_ops.into_iter().rev() {
            match op {
                UndoOp::Insert { table, row_id } => {
                    let _ = self.storage.delete_row_by_id(&table, row_id).await;
                }
                UndoOp::Update {
                    table,
                    row_id,
                    old_row,
                } => {
                    let _ = self
                        .storage
                        .update_row_by_id(&table, row_id, old_row)
                        .await;
                }
                UndoOp::Delete {
                    table,
                    row_id,
                    old_row,
                } => {
                    let _ = self
                        .storage
                        .insert_row_with_id(&table, row_id, old_row)
                        .await;
                }
            }
        }
        Ok(vec![vec![Value::String("ROLLBACK".to_string())]])
    }
}

fn col_def_is_nullable_ok(row: &[Value], schema: &[ColumnDef]) -> bool {
    for (i, col_def) in schema.iter().enumerate() {
        if !col_def.nullable && row.get(i).map(|v| v.is_null()).unwrap_or(true) {
            return false;
        }
    }
    true
}

fn dedup_rows(rows: Vec<Row>) -> Vec<Row> {
    let mut seen = HashSet::new();
    let mut out = Vec::with_capacity(rows.len());
    for r in rows {
        if seen.insert(r.clone()) {
            out.push(r);
        }
    }
    out
}

#[inline]
pub fn match_column_index(name: &str, schema: &[String]) -> Option<usize> {
    if let Some(idx) = schema.iter().position(|c| c == name) {
        return Some(idx);
    }
    let suffix = format!(".{}", name);
    if let Some(idx) = schema.iter().position(|c| c.ends_with(&suffix)) {
        return Some(idx);
    }
    None
}

#[inline]
pub fn match_qualified_index(
    table: &str,
    column: &str,
    schema: &[String],
) -> Option<usize> {
    let full = format!("{}.{}", table, column);
    if let Some(idx) = schema.iter().position(|c| c == &full) {
        return Some(idx);
    }
    let table_prefix = format!("{}.", table);
    let has_qualified = schema.iter().any(|c| c.starts_with(&table_prefix));
    if has_qualified {
        let suffix = format!(".{}", column);
        if let Some(idx) = schema.iter().position(|c| c.ends_with(&suffix)) {
            return Some(idx);
        }
        return schema.iter().position(|c| c == column);
    }
    schema.iter().position(|c| c == column)
}

fn literal_to_value_sync(lit: &Literal) -> Result<Value> {
    Ok(match lit {
        Literal::Number(n) => Value::Integer(*n),
        Literal::Float(f) => Value::Float(*f),
        Literal::String(s) => Value::String(s.clone()),
        Literal::Boolean(b) => Value::Boolean(*b),
        Literal::Null => Value::Null,
        Literal::Param(idx) => {
            return current_params_opt()
                .and_then(|p| p.get(*idx).cloned())
                .ok_or_else(|| {
                    LavinaError::Execution(
                        "Parameter literal cannot be evaluated outside with_current_params scope"
                            .to_string(),
                    )
                });
        }
    })
}

fn expr_has_aggregate(expr: &Expr) -> bool {
    match expr {
        Expr::Function { name, .. } => {
            let upper = name.to_uppercase();
            matches!(upper.as_str(), "COUNT" | "SUM" | "AVG" | "MIN" | "MAX")
        }
        Expr::FunctionStar(name) => name.eq_ignore_ascii_case("count"),
        Expr::BinaryOp(l, _, r) => expr_has_aggregate(l) || expr_has_aggregate(r),
        Expr::Not(e) | Expr::UnaryPlus(e) | Expr::UnaryMinus(e) => expr_has_aggregate(e),
        Expr::Cast(e, _) | Expr::TryCast(e, _) => expr_has_aggregate(e),
        Expr::Case {
            operand,
            when_then,
            else_result,
        } => {
            operand.as_ref().map_or(false, |e| expr_has_aggregate(e))
                || when_then
                    .iter()
                    .any(|(w, t)| expr_has_aggregate(w) || expr_has_aggregate(t))
                || else_result.as_ref().map_or(false, |e| expr_has_aggregate(e))
        }
        _ => false,
    }
}

fn compute_aggregate_empty(expr: &Expr) -> Result<Option<Value>> {
    match expr {
        Expr::Function { name, .. } => {
            let upper = name.to_uppercase();
            if upper == "COUNT" {
                Ok(Some(Value::Integer(0)))
            } else if matches!(upper.as_str(), "SUM" | "AVG" | "MIN" | "MAX") {
                Ok(Some(Value::Null))
            } else {
                Ok(None)
            }
        }
        Expr::FunctionStar(name) => {
            if name.eq_ignore_ascii_case("count") {
                Ok(Some(Value::Integer(0)))
            } else {
                Ok(None)
            }
        }
        _ => Ok(None),
    }
}

pub fn expr_has_subquery(_expr: &Expr) -> bool {
    false
}