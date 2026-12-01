// ============================================================================
// src/sql/functions.rs – MVP scalar functions and aggregates
// ============================================================================

use std::collections::HashMap;

use chrono::Utc;

use crate::sql::ast::Value;

pub type ScalarFunction =
    Box<dyn Fn(&[Value]) -> Result<Value, String> + Send + Sync>;

pub struct FunctionRegistry {
    functions: HashMap<String, ScalarFunction>,
}

impl FunctionRegistry {
    pub fn new() -> Self {
        let mut r = Self {
            functions: HashMap::new(),
        };
        r.register_all();
        r
    }

    fn register_all(&mut self) {
        self.register(
            "UPPER",
            Box::new(|a| {
                arg1(a, "UPPER")?;
                Ok(upper(&a[0]))
            }),
        );
        self.register(
            "LOWER",
            Box::new(|a| {
                arg1(a, "LOWER")?;
                Ok(lower(&a[0]))
            }),
        );
        self.register(
            "LENGTH",
            Box::new(|a| {
                arg1(a, "LENGTH")?;
                Ok(length(&a[0]))
            }),
        );
        self.register(
            "TRIM",
            Box::new(|a| {
                arg1(a, "TRIM")?;
                Ok(trim(&a[0]))
            }),
        );
        self.register(
            "SUBSTR",
            Box::new(|a| {
                if a.len() < 2 || a.len() > 3 {
                    return Err("SUBSTR requires 2-3 args".into());
                }
                let count = if a.len() == 3 { Some(&a[2]) } else { None };
                Ok(substring(&a[0], &a[1], count))
            }),
        );
        self.register(
            "SUBSTRING",
            Box::new(|a| {
                if a.len() < 2 || a.len() > 3 {
                    return Err("SUBSTRING requires 2-3 args".into());
                }
                let count = if a.len() == 3 { Some(&a[2]) } else { None };
                Ok(substring(&a[0], &a[1], count))
            }),
        );
        self.register("COALESCE", Box::new(|a| Ok(coalesce(a))));
        self.register(
            "NULLIF",
            Box::new(|a| {
                if a.len() != 2 {
                    return Err("NULLIF requires 2 args".into());
                }
                Ok(nullif(&a[0], &a[1]))
            }),
        );
        self.register(
            "ABS",
            Box::new(|a| {
                arg1(a, "ABS")?;
                Ok(abs(&a[0]))
            }),
        );
        self.register(
            "ROUND",
            Box::new(|a| {
                if a.is_empty() || a.len() > 2 {
                    return Err("ROUND requires 1-2 args".into());
                }
                let p = if a.len() == 2 { Some(&a[1]) } else { None };
                Ok(round(&a[0], p))
            }),
        );
        self.register("NOW", Box::new(|_| Ok(now())));
        self.register("CURRENT_TIMESTAMP", Box::new(|_| Ok(now())));
    }

    pub fn register(&mut self, name: &str, func: ScalarFunction) {
        self.functions.insert(name.to_uppercase(), func);
    }

    pub fn get(&self, name: &str) -> Option<&ScalarFunction> {
        self.functions.get(&name.to_uppercase())
    }

    pub fn contains(&self, name: &str) -> bool {
        self.functions.contains_key(&name.to_uppercase())
    }

    pub fn names(&self) -> Vec<String> {
        self.functions.keys().cloned().collect()
    }
}

impl Default for FunctionRegistry {
    fn default() -> Self {
        Self::new()
    }
}

#[inline]
fn arg1(args: &[Value], name: &str) -> Result<(), String> {
    if args.len() != 1 {
        return Err(format!("{} requires exactly 1 argument", name));
    }
    Ok(())
}

fn upper(s: &Value) -> Value {
    match s {
        Value::String(t) => Value::String(t.to_uppercase()),
        _ => Value::Null,
    }
}

fn lower(s: &Value) -> Value {
    match s {
        Value::String(t) => Value::String(t.to_lowercase()),
        _ => Value::Null,
    }
}

fn length(s: &Value) -> Value {
    match s {
        Value::String(t) => Value::Integer(t.chars().count() as i64),
        _ => Value::Null,
    }
}

fn trim(s: &Value) -> Value {
    match s {
        Value::String(t) => Value::String(t.trim().to_string()),
        _ => Value::Null,
    }
}

fn substring(s: &Value, start: &Value, count: Option<&Value>) -> Value {
    match (s, start) {
        (Value::String(t), Value::Integer(start_pos)) => {
            let chars: Vec<char> = t.chars().collect();
            let start_idx = if *start_pos > 0 {
                (*start_pos - 1) as usize
            } else {
                0
            };
            let start_idx = start_idx.min(chars.len());
            let end_idx = match count {
                Some(Value::Integer(c)) if *c >= 0 => {
                    (start_idx + *c as usize).min(chars.len())
                }
                _ => chars.len(),
            };
            Value::String(chars[start_idx..end_idx].iter().collect())
        }
        _ => Value::Null,
    }
}

fn coalesce(args: &[Value]) -> Value {
    for a in args {
        if !a.is_null() {
            return a.clone();
        }
    }
    Value::Null
}

fn nullif(a: &Value, b: &Value) -> Value {
    if a == b {
        Value::Null
    } else {
        a.clone()
    }
}

fn abs(x: &Value) -> Value {
    match x {
        Value::Integer(i) => Value::Integer(i.abs()),
        Value::Float(d) => Value::Float(d.abs()),
        Value::Null => Value::Null,
        _ => Value::Null,
    }
}

fn round(x: &Value, precision: Option<&Value>) -> Value {
    let prec = match precision {
        Some(Value::Integer(p)) => *p as i32,
        Some(Value::Float(p)) => *p as i32,
        _ => 0,
    };
    let factor = 10.0_f64.powi(prec);
    match x.as_f64() {
        Some(v) => Value::Float((v * factor).round() / factor),
        None => Value::Null,
    }
}

fn now() -> Value {
    Value::String(Utc::now().to_rfc3339())
}

#[derive(Debug, Clone, PartialEq)]
pub enum AggregateFunction {
    Count,
    Sum,
    Avg,
    Min,
    Max,
}

impl AggregateFunction {
    pub fn from_name(name: &str) -> Option<Self> {
        match name.to_uppercase().as_str() {
            "COUNT" => Some(Self::Count),
            "SUM" => Some(Self::Sum),
            "AVG" => Some(Self::Avg),
            "MIN" => Some(Self::Min),
            "MAX" => Some(Self::Max),
            _ => None,
        }
    }

    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Count => "COUNT",
            Self::Sum => "SUM",
            Self::Avg => "AVG",
            Self::Min => "MIN",
            Self::Max => "MAX",
        }
    }
}

#[derive(Debug, Clone)]
pub struct AggregateState {
    pub count: usize,
    pub sum_int: i64,
    pub sum_f64: f64,
    pub has_float: bool,
    pub min: Option<Value>,
    pub max: Option<Value>,
}

impl AggregateState {
    pub fn new() -> Self {
        Self {
            count: 0,
            sum_int: 0,
            sum_f64: 0.0,
            has_float: false,
            min: None,
            max: None,
        }
    }

    pub fn add_value(&mut self, value: &Value) {
        if value.is_null() {
            return;
        }
        self.count += 1;

        match value {
            Value::Integer(i) => {
                self.sum_int = self.sum_int.saturating_add(*i);
                self.sum_f64 += *i as f64;
            }
            Value::Float(f) => {
                self.sum_f64 += *f;
                self.has_float = true;
            }
            _ => {}
        }

        self.min = Some(match &self.min {
            None => value.clone(),
            Some(cur) => {
                if value < cur {
                    value.clone()
                } else {
                    cur.clone()
                }
            }
        });
        self.max = Some(match &self.max {
            None => value.clone(),
            Some(cur) => {
                if value > cur {
                    value.clone()
                } else {
                    cur.clone()
                }
            }
        });
    }

    pub fn merge(&mut self, other: &AggregateState) {
        self.count += other.count;
        self.sum_int = self.sum_int.saturating_add(other.sum_int);
        self.sum_f64 += other.sum_f64;
        self.has_float |= other.has_float;

        if let Some(m) = &other.min {
            self.min = Some(match &self.min {
                None => m.clone(),
                Some(cur) => {
                    if m < cur {
                        m.clone()
                    } else {
                        cur.clone()
                    }
                }
            });
        }
        if let Some(m) = &other.max {
            self.max = Some(match &self.max {
                None => m.clone(),
                Some(cur) => {
                    if m > cur {
                        m.clone()
                    } else {
                        cur.clone()
                    }
                }
            });
        }
    }

    pub fn result(&self, func: &AggregateFunction) -> Value {
        match func {
            AggregateFunction::Count => Value::Integer(self.count as i64),
            AggregateFunction::Sum => {
                if self.count == 0 {
                    Value::Null
                } else if self.has_float {
                    Value::Float(self.sum_f64)
                } else {
                    Value::Integer(self.sum_int)
                }
            }
            AggregateFunction::Avg => {
                if self.count == 0 {
                    Value::Null
                } else {
                    Value::Float(self.sum_f64 / self.count as f64)
                }
            }
            AggregateFunction::Min => self.min.clone().unwrap_or(Value::Null),
            AggregateFunction::Max => self.max.clone().unwrap_or(Value::Null),
        }
    }
}

impl Default for AggregateState {
    fn default() -> Self {
        Self::new()
    }
}

pub struct AggregateManager {
    functions: HashMap<String, AggregateFunction>,
}

impl AggregateManager {
    pub fn new() -> Self {
        let mut functions = HashMap::new();
        for name in &["COUNT", "SUM", "AVG", "MIN", "MAX"] {
            if let Some(f) = AggregateFunction::from_name(name) {
                functions.insert(name.to_string(), f);
            }
        }
        Self { functions }
    }

    pub fn get(&self, name: &str) -> Option<AggregateFunction> {
        self.functions.get(&name.to_uppercase()).cloned()
    }

    pub fn is_aggregate(&self, name: &str) -> bool {
        self.functions.contains_key(&name.to_uppercase())
    }
}

impl Default for AggregateManager {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn call(reg: &FunctionRegistry, name: &str, args: &[Value]) -> Value {
        let f = reg.get(name).expect("function not registered");
        f(args).expect("function returned error")
    }

    #[test]
    fn test_registry_contains_all_mvp_functions() {
        let reg = FunctionRegistry::new();
        for name in &[
            "UPPER", "LOWER", "LENGTH", "TRIM", "SUBSTR", "SUBSTRING", "COALESCE",
            "NULLIF", "ABS", "ROUND", "NOW", "CURRENT_TIMESTAMP",
        ] {
            assert!(reg.contains(name), "missing function: {}", name);
        }
    }

    #[test]
    fn test_registry_case_insensitive() {
        let reg = FunctionRegistry::new();
        assert!(reg.contains("upper"));
        assert!(reg.contains("Upper"));
        assert!(reg.get("upper").is_some());
    }

    #[test]
    fn test_upper() {
        let reg = FunctionRegistry::new();
        assert_eq!(
            call(&reg, "UPPER", &[Value::String("hello".into())]),
            Value::String("HELLO".into())
        );
    }

    #[test]
    fn test_lower() {
        let reg = FunctionRegistry::new();
        assert_eq!(
            call(&reg, "LOWER", &[Value::String("HELLO".into())]),
            Value::String("hello".into())
        );
    }

    #[test]
    fn test_upper_null() {
        let reg = FunctionRegistry::new();
        assert_eq!(call(&reg, "UPPER", &[Value::Null]), Value::Null);
    }

    #[test]
    fn test_length_ascii() {
        let reg = FunctionRegistry::new();
        assert_eq!(
            call(&reg, "LENGTH", &[Value::String("abc".into())]),
            Value::Integer(3)
        );
    }

    #[test]
    fn test_length_unicode_chars_not_bytes() {
        let reg = FunctionRegistry::new();
        assert_eq!(
            call(&reg, "LENGTH", &[Value::String("Привет".into())]),
            Value::Integer(6)
        );
    }

    #[test]
    fn test_length_null() {
        let reg = FunctionRegistry::new();
        assert_eq!(call(&reg, "LENGTH", &[Value::Null]), Value::Null);
    }

    #[test]
    fn test_trim() {
        let reg = FunctionRegistry::new();
        assert_eq!(
            call(&reg, "TRIM", &[Value::String("  hi  ".into())]),
            Value::String("hi".into())
        );
    }

    #[test]
    fn test_substr_two_args() {
        let reg = FunctionRegistry::new();
        assert_eq!(
            call(
                &reg,
                "SUBSTR",
                &[Value::String("abcdef".into()), Value::Integer(3)]
            ),
            Value::String("cdef".into())
        );
    }

    #[test]
    fn test_substr_three_args() {
        let reg = FunctionRegistry::new();
        assert_eq!(
            call(
                &reg,
                "SUBSTRING",
                &[
                    Value::String("abcdef".into()),
                    Value::Integer(2),
                    Value::Integer(3),
                ]
            ),
            Value::String("bcd".into())
        );
    }

    #[test]
    fn test_substr_start_zero_treated_as_one() {
        let reg = FunctionRegistry::new();
        assert_eq!(
            call(
                &reg,
                "SUBSTR",
                &[Value::String("abc".into()), Value::Integer(0)]
            ),
            Value::String("abc".into())
        );
    }

    #[test]
    fn test_substr_beyond_end() {
        let reg = FunctionRegistry::new();
        assert_eq!(
            call(
                &reg,
                "SUBSTR",
                &[Value::String("abc".into()), Value::Integer(10)]
            ),
            Value::String("".into())
        );
    }

    #[test]
    fn test_substr_wrong_arity() {
        let reg = FunctionRegistry::new();
        let f = reg.get("SUBSTR").unwrap();
        assert!(f(&[Value::String("x".into())]).is_err());
        assert!(f(&[
            Value::String("x".into()),
            Value::Integer(1),
            Value::Integer(2),
            Value::Integer(3),
        ])
        .is_err());
    }

    #[test]
    fn test_coalesce_first_non_null() {
        let reg = FunctionRegistry::new();
        assert_eq!(
            call(
                &reg,
                "COALESCE",
                &[Value::Null, Value::Integer(1), Value::Integer(2)]
            ),
            Value::Integer(1)
        );
    }

    #[test]
    fn test_coalesce_all_null() {
        let reg = FunctionRegistry::new();
        assert_eq!(
            call(&reg, "COALESCE", &[Value::Null, Value::Null]),
            Value::Null
        );
    }

    #[test]
    fn test_nullif_equal_returns_null() {
        let reg = FunctionRegistry::new();
        assert_eq!(
            call(&reg, "NULLIF", &[Value::Integer(1), Value::Integer(1)]),
            Value::Null
        );
    }

    #[test]
    fn test_nullif_not_equal_returns_first() {
        let reg = FunctionRegistry::new();
        assert_eq!(
            call(&reg, "NULLIF", &[Value::Integer(1), Value::Integer(2)]),
            Value::Integer(1)
        );
    }

    #[test]
    fn test_abs_integer() {
        let reg = FunctionRegistry::new();
        assert_eq!(
            call(&reg, "ABS", &[Value::Integer(-5)]),
            Value::Integer(5)
        );
    }

    #[test]
    fn test_abs_float() {
        let reg = FunctionRegistry::new();
        assert_eq!(call(&reg, "ABS", &[Value::Float(-1.5)]), Value::Float(1.5));
    }

    #[test]
    fn test_abs_null() {
        let reg = FunctionRegistry::new();
        assert_eq!(call(&reg, "ABS", &[Value::Null]), Value::Null);
    }

    #[test]
    fn test_round_no_precision() {
        let reg = FunctionRegistry::new();
        match call(&reg, "ROUND", &[Value::Float(3.7)]) {
            Value::Float(f) => assert!((f - 4.0).abs() < 1e-9),
            other => panic!("expected Float, got {:?}", other),
        }
    }

    #[test]
    fn test_round_with_precision() {
        let reg = FunctionRegistry::new();
        match call(&reg, "ROUND", &[Value::Float(3.14159), Value::Integer(2)]) {
            Value::Float(f) => assert!((f - 3.14).abs() < 1e-9),
            other => panic!("expected Float, got {:?}", other),
        }
    }

    #[test]
    fn test_now_returns_string() {
        let reg = FunctionRegistry::new();
        match call(&reg, "NOW", &[]) {
            Value::String(s) => {
                assert!(!s.is_empty());
                assert!(s.contains('T'));
            }
            other => panic!("expected String, got {:?}", other),
        }
    }

    #[test]
    fn test_current_timestamp_alias() {
        let reg = FunctionRegistry::new();
        match call(&reg, "CURRENT_TIMESTAMP", &[]) {
            Value::String(s) => assert!(!s.is_empty()),
            other => panic!("expected String, got {:?}", other),
        }
    }

    #[test]
    fn test_aggregate_from_name() {
        assert_eq!(
            AggregateFunction::from_name("count"),
            Some(AggregateFunction::Count)
        );
        assert_eq!(
            AggregateFunction::from_name("SUM"),
            Some(AggregateFunction::Sum)
        );
        assert_eq!(
            AggregateFunction::from_name("Avg"),
            Some(AggregateFunction::Avg)
        );
        assert_eq!(
            AggregateFunction::from_name("MIN"),
            Some(AggregateFunction::Min)
        );
        assert_eq!(
            AggregateFunction::from_name("max"),
            Some(AggregateFunction::Max)
        );
        assert_eq!(AggregateFunction::from_name("VARIANCE"), None);
    }

    #[test]
    fn test_aggregate_count() {
        let mut s = AggregateState::new();
        s.add_value(&Value::Integer(1));
        s.add_value(&Value::Integer(2));
        s.add_value(&Value::Integer(3));
        assert_eq!(s.result(&AggregateFunction::Count), Value::Integer(3));
    }

    #[test]
    fn test_aggregate_count_skips_nulls() {
        let mut s = AggregateState::new();
        s.add_value(&Value::Integer(1));
        s.add_value(&Value::Null);
        s.add_value(&Value::Integer(2));
        assert_eq!(s.result(&AggregateFunction::Count), Value::Integer(2));
    }

    #[test]
    fn test_aggregate_sum_int() {
        let mut s = AggregateState::new();
        s.add_value(&Value::Integer(10));
        s.add_value(&Value::Integer(20));
        assert_eq!(s.result(&AggregateFunction::Sum), Value::Integer(30));
    }

    #[test]
    fn test_aggregate_sum_float_promotes() {
        let mut s = AggregateState::new();
        s.add_value(&Value::Integer(10));
        s.add_value(&Value::Float(2.5));
        match s.result(&AggregateFunction::Sum) {
            Value::Float(f) => assert!((f - 12.5).abs() < 1e-9),
            other => panic!("expected Float, got {:?}", other),
        }
    }

    #[test]
    fn test_aggregate_avg() {
        let mut s = AggregateState::new();
        s.add_value(&Value::Integer(10));
        s.add_value(&Value::Integer(20));
        match s.result(&AggregateFunction::Avg) {
            Value::Float(f) => assert!((f - 15.0).abs() < 1e-9),
            other => panic!("expected Float, got {:?}", other),
        }
    }

    #[test]
    fn test_aggregate_min_max() {
        let mut s = AggregateState::new();
        s.add_value(&Value::Integer(5));
        s.add_value(&Value::Integer(1));
        s.add_value(&Value::Integer(9));
        assert_eq!(s.result(&AggregateFunction::Min), Value::Integer(1));
        assert_eq!(s.result(&AggregateFunction::Max), Value::Integer(9));
    }

    #[test]
    fn test_aggregate_empty_returns_null_except_count() {
        let s = AggregateState::new();
        assert_eq!(s.result(&AggregateFunction::Count), Value::Integer(0));
        assert_eq!(s.result(&AggregateFunction::Sum), Value::Null);
        assert_eq!(s.result(&AggregateFunction::Avg), Value::Null);
        assert_eq!(s.result(&AggregateFunction::Min), Value::Null);
        assert_eq!(s.result(&AggregateFunction::Max), Value::Null);
    }

    #[test]
    fn test_aggregate_merge() {
        let mut a = AggregateState::new();
        a.add_value(&Value::Integer(1));
        a.add_value(&Value::Integer(2));

        let mut b = AggregateState::new();
        b.add_value(&Value::Integer(3));
        b.add_value(&Value::Integer(4));

        a.merge(&b);

        assert_eq!(a.result(&AggregateFunction::Count), Value::Integer(4));
        assert_eq!(a.result(&AggregateFunction::Sum), Value::Integer(10));
        assert_eq!(a.result(&AggregateFunction::Min), Value::Integer(1));
        assert_eq!(a.result(&AggregateFunction::Max), Value::Integer(4));
    }

    #[test]
    fn test_aggregate_manager() {
        let m = AggregateManager::new();
        assert!(m.is_aggregate("COUNT"));
        assert!(m.is_aggregate("sum"));
        assert!(!m.is_aggregate("UPPER"));
        assert_eq!(m.get("avg"), Some(AggregateFunction::Avg));
        assert_eq!(m.get("nonexistent"), None);
    }

    #[test]
    fn test_aggregate_function_as_str() {
        assert_eq!(AggregateFunction::Count.as_str(), "COUNT");
        assert_eq!(AggregateFunction::Sum.as_str(), "SUM");
        assert_eq!(AggregateFunction::Avg.as_str(), "AVG");
        assert_eq!(AggregateFunction::Min.as_str(), "MIN");
        assert_eq!(AggregateFunction::Max.as_str(), "MAX");
    }
}