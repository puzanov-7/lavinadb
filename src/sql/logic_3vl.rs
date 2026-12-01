//! SQL three-valued logic (3VL) — single source of truth for
//! NULL-propagation rules.

use crate::sql::ast::{BinaryOp, Value};

#[inline]
pub fn propagates_null(op: &BinaryOp) -> bool {
    matches!(
        op,
        BinaryOp::Eq
            | BinaryOp::Neq
            | BinaryOp::Lt
            | BinaryOp::Gt
            | BinaryOp::Lte
            | BinaryOp::Gte
            | BinaryOp::And
            | BinaryOp::Or
            | BinaryOp::Plus
            | BinaryOp::Minus
            | BinaryOp::Mul
            | BinaryOp::Div
            | BinaryOp::Mod
            | BinaryOp::BitAnd
            | BinaryOp::BitOr
            | BinaryOp::BitXor
            | BinaryOp::BitShiftLeft
            | BinaryOp::BitShiftRight
            | BinaryOp::Concat
            | BinaryOp::RegExpMatch
            | BinaryOp::RegExpNotMatch
            | BinaryOp::RegExpMatchCaseInsensitive
            | BinaryOp::RegExpNotMatchCaseInsensitive
    )
}

#[inline]
pub fn eval_3vl_and(a: &Value, b: &Value) -> Value {
    let a_false = matches!(a, Value::Boolean(false));
    let b_false = matches!(b, Value::Boolean(false));
    if a_false || b_false {
        Value::Boolean(false)
    } else {
        Value::Null
    }
}

#[inline]
pub fn eval_3vl_or(a: &Value, b: &Value) -> Value {
    let a_true = matches!(a, Value::Boolean(true));
    let b_true = matches!(b, Value::Boolean(true));
    if a_true || b_true {
        Value::Boolean(true)
    } else {
        Value::Null
    }
}

#[inline]
pub fn eval_3vl_propagate(_a: &Value, _b: &Value) -> Value {
    Value::Null
}

#[inline]
pub fn eval_3vl_null(op: &BinaryOp, left: &Value, right: &Value) -> Value {
    match op {
        BinaryOp::And => eval_3vl_and(left, right),
        BinaryOp::Or => eval_3vl_or(left, right),
        _ => eval_3vl_propagate(left, right),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_propagates_null_for_comparisons() {
        for op in &[
            BinaryOp::Eq,
            BinaryOp::Neq,
            BinaryOp::Lt,
            BinaryOp::Gt,
            BinaryOp::Lte,
            BinaryOp::Gte,
        ] {
            assert!(propagates_null(op), "comparison {:?} must propagate", op);
        }
    }

    #[test]
    fn test_propagates_null_for_boolean_ops() {
        assert!(propagates_null(&BinaryOp::And));
        assert!(propagates_null(&BinaryOp::Or));
    }

    #[test]
    fn test_propagates_null_for_arithmetic() {
        for op in &[
            BinaryOp::Plus,
            BinaryOp::Minus,
            BinaryOp::Mul,
            BinaryOp::Div,
            BinaryOp::Mod,
        ] {
            assert!(propagates_null(op), "arithmetic {:?} must propagate", op);
        }
    }

    #[test]
    fn test_propagates_null_for_bitwise() {
        for op in &[
            BinaryOp::BitAnd,
            BinaryOp::BitOr,
            BinaryOp::BitXor,
            BinaryOp::BitShiftLeft,
            BinaryOp::BitShiftRight,
        ] {
            assert!(propagates_null(op), "bitwise {:?} must propagate", op);
        }
    }

    #[test]
    fn test_propagates_null_for_concat() {
        assert!(propagates_null(&BinaryOp::Concat));
    }

    #[test]
    fn test_propagates_null_for_regexp() {
        for op in &[
            BinaryOp::RegExpMatch,
            BinaryOp::RegExpNotMatch,
            BinaryOp::RegExpMatchCaseInsensitive,
            BinaryOp::RegExpNotMatchCaseInsensitive,
        ] {
            assert!(propagates_null(op), "regexp {:?} must propagate", op);
        }
    }

    #[test]
    fn test_propagates_null_excludes_like() {
        assert!(!propagates_null(&BinaryOp::Like));
        assert!(!propagates_null(&BinaryOp::ILike));
    }

    #[test]
    fn test_and_null_null_returns_null() {
        assert_eq!(eval_3vl_and(&Value::Null, &Value::Null), Value::Null);
    }

    #[test]
    fn test_and_null_true_returns_null() {
        assert_eq!(
            eval_3vl_and(&Value::Null, &Value::Boolean(true)),
            Value::Null
        );
        assert_eq!(
            eval_3vl_and(&Value::Boolean(true), &Value::Null),
            Value::Null
        );
    }

    #[test]
    fn test_and_null_false_returns_false() {
        assert_eq!(
            eval_3vl_and(&Value::Null, &Value::Boolean(false)),
            Value::Boolean(false)
        );
        assert_eq!(
            eval_3vl_and(&Value::Boolean(false), &Value::Null),
            Value::Boolean(false)
        );
    }

    #[test]
    fn test_and_false_false_returns_false() {
        assert_eq!(
            eval_3vl_and(&Value::Boolean(false), &Value::Boolean(false)),
            Value::Boolean(false)
        );
    }

    #[test]
    fn test_or_null_null_returns_null() {
        assert_eq!(eval_3vl_or(&Value::Null, &Value::Null), Value::Null);
    }

    #[test]
    fn test_or_null_false_returns_null() {
        assert_eq!(
            eval_3vl_or(&Value::Null, &Value::Boolean(false)),
            Value::Null
        );
        assert_eq!(
            eval_3vl_or(&Value::Boolean(false), &Value::Null),
            Value::Null
        );
    }

    #[test]
    fn test_or_null_true_returns_true() {
        assert_eq!(
            eval_3vl_or(&Value::Null, &Value::Boolean(true)),
            Value::Boolean(true)
        );
        assert_eq!(
            eval_3vl_or(&Value::Boolean(true), &Value::Null),
            Value::Boolean(true)
        );
    }

    #[test]
    fn test_or_true_true_returns_true() {
        assert_eq!(
            eval_3vl_or(&Value::Boolean(true), &Value::Boolean(true)),
            Value::Boolean(true)
        );
    }

    #[test]
    fn test_propagate_always_null() {
        for (a, b) in &[
            (Value::Null, Value::Null),
            (Value::Null, Value::Integer(1)),
            (Value::Integer(1), Value::Null),
            (Value::Null, Value::String("x".into())),
            (Value::Boolean(true), Value::Null),
            (Value::Null, Value::Boolean(false)),
        ] {
            assert_eq!(eval_3vl_propagate(a, b), Value::Null);
        }
    }

    #[test]
    fn test_dispatcher_and() {
        assert_eq!(
            eval_3vl_null(&BinaryOp::And, &Value::Null, &Value::Boolean(false)),
            Value::Boolean(false)
        );
        assert_eq!(
            eval_3vl_null(&BinaryOp::And, &Value::Null, &Value::Boolean(true)),
            Value::Null
        );
    }

    #[test]
    fn test_dispatcher_or() {
        assert_eq!(
            eval_3vl_null(&BinaryOp::Or, &Value::Null, &Value::Boolean(true)),
            Value::Boolean(true)
        );
        assert_eq!(
            eval_3vl_null(&BinaryOp::Or, &Value::Null, &Value::Boolean(false)),
            Value::Null
        );
    }

    #[test]
    fn test_dispatcher_arithmetic_propagates() {
        for op in &[
            BinaryOp::Plus,
            BinaryOp::Minus,
            BinaryOp::Mul,
            BinaryOp::Div,
            BinaryOp::Mod,
        ] {
            assert_eq!(
                eval_3vl_null(op, &Value::Integer(1), &Value::Null),
                Value::Null,
                "arithmetic {:?} must return NULL",
                op
            );
            assert_eq!(
                eval_3vl_null(op, &Value::Null, &Value::Integer(1)),
                Value::Null,
                "arithmetic {:?} must return NULL",
                op
            );
        }
    }

    #[test]
    fn test_dispatcher_comparisons_propagate() {
        for op in &[
            BinaryOp::Eq,
            BinaryOp::Neq,
            BinaryOp::Lt,
            BinaryOp::Gt,
            BinaryOp::Lte,
            BinaryOp::Gte,
        ] {
            assert_eq!(
                eval_3vl_null(op, &Value::Null, &Value::Integer(3)),
                Value::Null,
                "comparison {:?} must return NULL",
                op
            );
            assert_eq!(
                eval_3vl_null(op, &Value::Integer(3), &Value::Null),
                Value::Null,
                "comparison {:?} must return NULL",
                op
            );
        }
    }

    #[test]
    fn test_dispatcher_concat_propagates() {
        assert_eq!(
            eval_3vl_null(&BinaryOp::Concat, &Value::Null, &Value::String("x".into())),
            Value::Null
        );
        assert_eq!(
            eval_3vl_null(&BinaryOp::Concat, &Value::String("x".into()), &Value::Null),
            Value::Null
        );
    }

    #[test]
    fn test_dispatcher_bitwise_propagates() {
        for op in &[
            BinaryOp::BitAnd,
            BinaryOp::BitOr,
            BinaryOp::BitXor,
            BinaryOp::BitShiftLeft,
            BinaryOp::BitShiftRight,
        ] {
            assert_eq!(
                eval_3vl_null(op, &Value::Null, &Value::Integer(1)),
                Value::Null,
                "bitwise {:?} must return NULL",
                op
            );
        }
    }

    #[test]
    fn test_dispatcher_regexp_propagates() {
        for op in &[
            BinaryOp::RegExpMatch,
            BinaryOp::RegExpNotMatch,
            BinaryOp::RegExpMatchCaseInsensitive,
            BinaryOp::RegExpNotMatchCaseInsensitive,
        ] {
            assert_eq!(
                eval_3vl_null(op, &Value::Null, &Value::String("p".into())),
                Value::Null,
                "regexp {:?} must return NULL",
                op
            );
        }
    }

    #[test]
    fn test_all_propagating_ops_return_null_or_bool() {
        let null = Value::Null;
        let t = Value::Boolean(true);
        let f = Value::Boolean(false);

        for op in &[
            BinaryOp::Eq,
            BinaryOp::Neq,
            BinaryOp::Lt,
            BinaryOp::Gt,
            BinaryOp::Lte,
            BinaryOp::Gte,
            BinaryOp::And,
            BinaryOp::Or,
            BinaryOp::Plus,
            BinaryOp::Minus,
            BinaryOp::Mul,
            BinaryOp::Div,
            BinaryOp::Mod,
            BinaryOp::BitAnd,
            BinaryOp::BitOr,
            BinaryOp::BitXor,
            BinaryOp::BitShiftLeft,
            BinaryOp::BitShiftRight,
            BinaryOp::Concat,
            BinaryOp::RegExpMatch,
            BinaryOp::RegExpNotMatch,
            BinaryOp::RegExpMatchCaseInsensitive,
            BinaryOp::RegExpNotMatchCaseInsensitive,
        ] {
            assert!(propagates_null(op), "op {:?} must be in propagates_null", op);
            for (a, b) in &[
                (null.clone(), t.clone()),
                (f.clone(), null.clone()),
                (null.clone(), null.clone()),
            ] {
                let r = eval_3vl_null(op, a, b);
                assert!(
                    matches!(r, Value::Null | Value::Boolean(_)),
                    "eval_3vl_null({:?}, {:?}, {:?}) = {:?}: expected Null or Boolean",
                    op,
                    a,
                    b,
                    r
                );
            }
        }
    }
}