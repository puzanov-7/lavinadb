use std::cmp::Ordering;
use std::fmt;
use std::hash::{Hash, Hasher};

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq)]
pub enum Statement {
    Select(SelectStmt),
    Insert(InsertStmt),
    Update(UpdateStmt),
    Delete(DeleteStmt),
    CreateTable(CreateTableStmt),
    DropTable(DropTableStmt),
    CreateIndex(CreateIndexStmt),
    DropIndex(DropIndexStmt),
    Begin(BeginStmt),
    Commit(CommitStmt),
    Rollback(RollbackStmt),
    Noop,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SelectStmt {
    pub distinct: bool,
    pub columns: Vec<SelectItem>,
    pub from: Vec<TableFactor>,
    pub joins: Vec<Join>,
    pub where_clause: Option<Expr>,
    pub group_by: Vec<Expr>,
    pub having: Option<Expr>,
    pub order_by: Vec<OrderByExpr>,
    pub limit: Option<u64>,
    pub offset: Option<u64>,
}

impl Default for SelectStmt {
    fn default() -> Self {
        Self {
            distinct: false,
            columns: Vec::new(),
            from: Vec::new(),
            joins: Vec::new(),
            where_clause: None,
            group_by: Vec::new(),
            having: None,
            order_by: Vec::new(),
            limit: None,
            offset: None,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum SelectItem {
    Star,
    ExprWithAlias { expr: Expr, alias: Option<String> },
}

#[derive(Debug, Clone, PartialEq)]
pub enum TableFactor {
    Table { name: String, alias: Option<String> },
}

#[derive(Debug, Clone, PartialEq)]
pub struct Join {
    pub relation: TableFactor,
    pub join_type: JoinType,
    pub condition: JoinCondition,
    pub natural: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub enum JoinType {
    Inner,
    LeftOuter,
    RightOuter,
    FullOuter,
    Cross,
}

#[derive(Debug, Clone, PartialEq)]
pub enum JoinCondition {
    On(Expr),
    Using(Vec<String>),
    None,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum Expr {
    Literal(Literal),
    Column(String),
    QualifiedColumn { table: String, column: String },
    Star,
    Parameter { name: Option<String>, index: Option<usize> },
    Function { name: String, args: Vec<Expr>, distinct: bool, all: bool },
    FunctionStar(String),
    BinaryOp(Box<Expr>, BinaryOp, Box<Expr>),
    Not(Box<Expr>),
    UnaryPlus(Box<Expr>),
    UnaryMinus(Box<Expr>),
    Like(Box<Expr>, Box<Expr>),
    NotLike(Box<Expr>, Box<Expr>),
    In(Box<Expr>, Vec<Expr>),
    NotIn(Box<Expr>, Vec<Expr>),
    Between { expr: Box<Expr>, low: Box<Expr>, high: Box<Expr> },
    NotBetween { expr: Box<Expr>, low: Box<Expr>, high: Box<Expr> },
    IsNull(Box<Expr>),
    IsNotNull(Box<Expr>),
    IsTrue(Box<Expr>),
    IsFalse(Box<Expr>),
    IsUnknown(Box<Expr>),
    IsNotTrue(Box<Expr>),
    IsNotFalse(Box<Expr>),
    IsNotUnknown(Box<Expr>),
    IsDistinctFrom(Box<Expr>, Box<Expr>, bool),
    Cast(Box<Expr>, DataType),
    TryCast(Box<Expr>, DataType),
    Case {
        operand: Option<Box<Expr>>,
        when_then: Vec<(Expr, Expr)>,
        else_result: Option<Box<Expr>>,
    },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum Literal {
    Number(i64),
    Float(f64),
    String(String),
    Boolean(bool),
    Null,
    Param(usize),
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum BinaryOp {
    Eq,
    Neq,
    Lt,
    Gt,
    Lte,
    Gte,
    Plus,
    Minus,
    Mul,
    Div,
    Mod,
    And,
    Or,
    Like,
    ILike,
    BitAnd,
    BitOr,
    BitXor,
    BitShiftLeft,
    BitShiftRight,
    RegExpMatch,
    RegExpMatchCaseInsensitive,
    RegExpNotMatch,
    RegExpNotMatchCaseInsensitive,
    Concat,
}

#[derive(Debug, Clone, PartialEq)]
pub struct OrderByExpr {
    pub expr: Expr,
    pub asc: bool,
    pub nulls_first: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct InsertStmt {
    pub table: String,
    pub columns: Vec<String>,
    pub values: Vec<Vec<Expr>>,
    pub returning: Option<Vec<Expr>>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct UpdateStmt {
    pub table: String,
    pub assignments: Vec<Assignment>,
    pub where_clause: Option<Expr>,
    pub returning: Option<Vec<Expr>>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Assignment {
    pub column: String,
    pub value: Expr,
}

#[derive(Debug, Clone, PartialEq)]
pub struct DeleteStmt {
    pub table: String,
    pub where_clause: Option<Expr>,
    pub returning: Option<Vec<Expr>>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct CreateTableStmt {
    pub name: String,
    pub columns: Vec<ColumnDef>,
    pub constraints: Vec<TableConstraint>,
    pub if_not_exists: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ColumnDef {
    pub name: String,
    pub data_type: DataType,
    pub constraints: Vec<ColumnConstraint>,
    pub nullable: bool,
    pub default: Option<Expr>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum ColumnConstraint {
    NotNull,
    Nullable,
    Unique,
    PrimaryKey,
    Default(Expr),
    Check(Expr),
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum TableConstraint {
    PrimaryKey {
        name: Option<String>,
        columns: Vec<String>,
    },
    Unique {
        name: Option<String>,
        columns: Vec<String>,
    },
    Check {
        name: Option<String>,
        expression: Expr,
    },
}

impl TableConstraint {
    pub fn columns(&self) -> Vec<String> {
        match self {
            TableConstraint::PrimaryKey { columns, .. } => columns.clone(),
            TableConstraint::Unique { columns, .. } => columns.clone(),
            TableConstraint::Check { .. } => Vec::new(),
        }
    }

    pub fn name(&self) -> Option<&str> {
        match self {
            TableConstraint::PrimaryKey { name, .. }
            | TableConstraint::Unique { name, .. }
            | TableConstraint::Check { name, .. } => name.as_deref(),
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct CreateIndexStmt {
    pub name: String,
    pub table: String,
    pub columns: Vec<String>,
    pub unique: bool,
    pub if_not_exists: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct DropIndexStmt {
    pub name: String,
    pub if_exists: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct DropTableStmt {
    pub name: String,
    pub if_exists: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct BeginStmt {
    pub isolation_level: IsolationLevel,
    pub read_only: bool,
    pub deferrable: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct CommitStmt {
    pub chain: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct RollbackStmt {
    pub chain: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IsolationLevel {
    ReadCommitted,
    RepeatableRead,
    Serializable,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum DataType {
    Int,
    Float,
    Text,
    Bool,
    Null,
}

#[derive(Debug, Clone)]
pub enum Value {
    Integer(i64),
    Float(f64),
    String(String),
    Boolean(bool),
    Array(Vec<Value>),
    Null,
}


/// Канонический ключ f64 для Eq/Ord/Hash:
///   • все NaN → один ключ
///   • 0.0 и -0.0 → один ключ
///   • остальные — по битам
#[inline]
fn f64_key(x: f64) -> u64 {
    if x.is_nan() {
        u64::MAX
    } else if x == 0.0 {
        0
    } else {
        x.to_bits()
    }
}

impl PartialEq for Value {
    fn eq(&self, other: &Self) -> bool {
        match (self, other) {
            (Value::Integer(a), Value::Integer(b)) => a == b,
            (Value::Float(a), Value::Float(b)) => {
                // Канонизация: NaN == NaN и 0.0 == -0.0.
                // total_cmp различает знак нуля и биты NaN, поэтому
                // используем канонический ключ (см. f64_key).
                f64_key(*a) == f64_key(*b)
            }
            (Value::String(a), Value::String(b)) => a == b,
            (Value::Boolean(a), Value::Boolean(b)) => a == b,
            (Value::Array(a), Value::Array(b)) => a == b,
            (Value::Null, Value::Null) => true,
            _ => false,
        }
    }
}

impl Eq for Value {}

impl PartialOrd for Value {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

#[inline]
fn value_type_rank(v: &Value) -> u8 {
    match v {
        Value::Null => 0,
        Value::Boolean(_) => 1,
        Value::Integer(_) => 2,
        Value::Float(_) => 3,
        Value::String(_) => 4,
        Value::Array(_) => 5,
    }
}

impl Ord for Value {
    fn cmp(&self, other: &Self) -> Ordering {
        match (self, other) {
            (Value::Integer(a), Value::Integer(b)) => a.cmp(b),
            (Value::Float(a), Value::Float(b)) => a.total_cmp(b),
            (Value::String(a), Value::String(b)) => a.cmp(b),
            (Value::Boolean(a), Value::Boolean(b)) => a.cmp(b),
            (Value::Array(a), Value::Array(b)) => a.cmp(b),
            (Value::Null, Value::Null) => Ordering::Equal,
            _ => value_type_rank(self).cmp(&value_type_rank(other)),
        }
    }
}

impl Hash for Value {
    fn hash<H: Hasher>(&self, state: &mut H) {
        std::mem::discriminant(self).hash(state);
        match self {
            Value::Integer(i) => i.hash(state),
            Value::Float(f) => {
                // Согласовано с PartialEq: канонический ключ
                let bits = f64_key(*f);
                bits.hash(state);
            }
            Value::String(s) => s.hash(state),
            Value::Boolean(b) => b.hash(state),
            Value::Array(arr) => arr.hash(state),
            Value::Null => 0u8.hash(state),
        }
    }
}

impl Value {
    #[inline]
    pub fn is_null(&self) -> bool {
        matches!(self, Value::Null)
    }

    pub fn as_bool(&self) -> Option<bool> {
        match self {
            Value::Boolean(b) => Some(*b),
            _ => None,
        }
    }

    pub fn as_i64(&self) -> Option<i64> {
        match self {
            Value::Integer(i) => Some(*i),
            _ => None,
        }
    }

    pub fn as_f64(&self) -> Option<f64> {
        match self {
            Value::Float(f) => Some(*f),
            Value::Integer(i) => Some(*i as f64),
            _ => None,
        }
    }

    pub fn numeric_value(&self) -> Option<f64> {
        match self {
            Value::Integer(i) => Some(*i as f64),
            Value::Float(f) => Some(*f),
            Value::Boolean(b) => Some(if *b { 1.0 } else { 0.0 }),
            _ => None,
        }
    }

    pub fn is_numeric(&self) -> bool {
        matches!(self, Value::Integer(_) | Value::Float(_))
    }
}

impl fmt::Display for Value {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Value::Integer(i) => write!(f, "{}", i),
            Value::Float(x) => {
                if x.is_nan() {
                    write!(f, "NaN")
                } else if *x == f64::INFINITY {
                    write!(f, "Infinity")
                } else if *x == f64::NEG_INFINITY {
                    write!(f, "-Infinity")
                } else {
                    write!(f, "{}", x)
                }
            }
            Value::String(s) => write!(f, "{}", s),
            Value::Boolean(b) => write!(f, "{}", b),
            Value::Array(arr) => {
                write!(
                    f,
                    "[{}]",
                    arr.iter()
                        .map(|v| v.to_string())
                        .collect::<Vec<_>>()
                        .join(", ")
                )
            }
            Value::Null => write!(f, "NULL"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_value_null() {
        assert!(Value::Null.is_null());
        assert!(!Value::Integer(0).is_null());
    }

    #[test]
    fn test_value_as_i64() {
        assert_eq!(Value::Integer(42).as_i64(), Some(42));
        assert_eq!(Value::String("x".into()).as_i64(), None);
        assert_eq!(Value::Null.as_i64(), None);
    }

    #[test]
    fn test_value_as_f64() {
        assert_eq!(Value::Float(1.5).as_f64(), Some(1.5));
        assert_eq!(Value::Integer(2).as_f64(), Some(2.0));
        assert_eq!(Value::Null.as_f64(), None);
    }

    #[test]
    fn test_value_as_bool() {
        assert_eq!(Value::Boolean(true).as_bool(), Some(true));
        assert_eq!(Value::Integer(1).as_bool(), None);
        assert_eq!(Value::Null.as_bool(), None);
    }

    #[test]
    fn test_value_eq_integer() {
        assert_eq!(Value::Integer(1), Value::Integer(1));
        assert_ne!(Value::Integer(1), Value::Integer(2));
    }

    #[test]
    fn test_value_eq_float_nan_self_consistent() {
        let a = Value::Float(f64::NAN);
        let b = Value::Float(f64::NAN);
        assert_eq!(a, b);
    }


    #[test]
    fn test_value_eq_array() {
        let a = Value::Array(vec![Value::Integer(1), Value::Integer(2)]);
        let b = Value::Array(vec![Value::Integer(1), Value::Integer(2)]);
        let c = Value::Array(vec![Value::Integer(1), Value::Integer(3)]);
        assert_eq!(a, b);
        assert_ne!(a, c);
    }

    #[test]
    fn test_value_eq_array_vs_scalar() {
        let a = Value::Array(vec![Value::Integer(1)]);
        let b = Value::Integer(1);
        assert_ne!(a, b);
    }

    #[test]
    fn test_value_ord_rank() {
        assert!(Value::Integer(1) < Value::String("a".into()));
        assert!(Value::Null < Value::Integer(1));
        assert!(Value::String("z".into()) < Value::Array(vec![Value::Integer(1)]));
    }

    #[test]
    fn test_value_ord_array() {
        let a = Value::Array(vec![Value::Integer(1), Value::Integer(2)]);
        let b = Value::Array(vec![Value::Integer(1), Value::Integer(3)]);
        assert!(a < b);
    }

    #[test]
    fn test_value_hash_consistent() {
        use std::collections::HashSet;
        let mut set = HashSet::new();
        set.insert(Value::Integer(1));
        set.insert(Value::Integer(1));
        assert_eq!(set.len(), 1);
    }

    #[test]
    fn test_value_hash_array() {
        use std::collections::HashSet;
        let mut set = HashSet::new();
        set.insert(Value::Array(vec![Value::Integer(1), Value::Integer(2)]));
        set.insert(Value::Array(vec![Value::Integer(1), Value::Integer(2)]));
        assert_eq!(set.len(), 1);
    }

    #[test]
    fn test_value_display() {
        assert_eq!(Value::Integer(42).to_string(), "42");
        assert_eq!(Value::String("x".into()).to_string(), "x");
        assert_eq!(Value::Null.to_string(), "NULL");
        assert_eq!(Value::Boolean(true).to_string(), "true");
    }

    #[test]
    fn test_value_display_array() {
        let arr = Value::Array(vec![Value::Integer(1), Value::Integer(2)]);
        assert_eq!(arr.to_string(), "[1, 2]");
    }

    #[test]
    fn test_value_display_empty_array() {
        assert_eq!(Value::Array(vec![]).to_string(), "[]");
    }

    #[test]
    fn test_value_is_numeric() {
        assert!(Value::Integer(1).is_numeric());
        assert!(Value::Float(1.0).is_numeric());
        assert!(!Value::String("1".into()).is_numeric());
        assert!(!Value::Null.is_numeric());
        assert!(!Value::Array(vec![Value::Integer(1)]).is_numeric());
    }

    #[test]
    fn test_value_array_numeric_value_returns_none() {
        assert_eq!(Value::Array(vec![Value::Integer(1)]).numeric_value(), None);
    }

    #[test]
    fn test_statement_variants_compile() {
        let _ = Statement::Select(SelectStmt::default());
        let _ = Statement::Noop;
    }

    #[test]
    fn test_table_constraint_columns() {
        let pk = TableConstraint::PrimaryKey {
            name: None,
            columns: vec!["a".into(), "b".into()],
        };
        assert_eq!(pk.columns(), vec!["a".to_string(), "b".to_string()]);

        let ck = TableConstraint::Check {
            name: Some("c1".into()),
            expression: Expr::Literal(Literal::Boolean(true)),
        };
        assert!(ck.columns().is_empty());
        assert_eq!(ck.name(), Some("c1"));
    }

    #[test]
    fn test_literal_param_roundtrip() {
        let e = Expr::Literal(Literal::Param(3));
        match e {
            Expr::Literal(Literal::Param(n)) => assert_eq!(n, 3),
            _ => panic!(),
        }
    }

    #[test]
    fn test_isolation_level_variants() {
        let _ = IsolationLevel::ReadCommitted;
        let _ = IsolationLevel::RepeatableRead;
        let _ = IsolationLevel::Serializable;
    }

    #[test]
    fn test_expr_binary_op() {
        let e = Expr::BinaryOp(
            Box::new(Expr::Column("a".into())),
            BinaryOp::Eq,
            Box::new(Expr::Literal(Literal::Number(1))),
        );
        match e {
            Expr::BinaryOp(_, BinaryOp::Eq, _) => {}
            _ => panic!(),
        }
    }

    #[test]
    fn test_data_type_derives_eq() {
        assert_eq!(DataType::Int, DataType::Int);
        assert_ne!(DataType::Int, DataType::Float);
    }
}