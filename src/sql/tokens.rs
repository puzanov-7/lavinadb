#[derive(Debug, Clone, PartialEq)]
pub enum TokenKind {
    Identifier(String),
    Keyword(String),
    Integer(i64),
    Float(f64),
    String(String),
    QuotedIdentifier(String),
    DollarParameter(usize),
    NamedParameter(String),
    QuestionParameter,
    AtParameter(String),

    Plus,
    Minus,
    Star,
    Slash,
    Percent,
    Concat,

    Eq,
    Neq,
    Lt,
    Gt,
    Lte,
    Gte,

    BitAnd,
    BitOr,
    BitXor,
    BitShiftLeft,
    BitShiftRight,

    RegExpMatch,
    RegExpMatchCaseInsensitive,
    RegExpNotMatch,
    RegExpNotMatchCaseInsensitive,

    DoubleColon,
    Dot,

    LParen,
    RParen,
    Comma,
    Semicolon,
    Colon,

    Eof,
}

impl TokenKind {
    #[inline]
    pub fn is_join_keyword(&self) -> bool {
        let kw = match self {
            TokenKind::Keyword(kw) => kw,
            _ => return false,
        };
        matches!(
            kw.as_str(),
            "JOIN"
                | "INNER"
                | "LEFT"
                | "RIGHT"
                | "FULL"
                | "CROSS"
                | "NATURAL"
                | "ON"
                | "USING"
                | "WHERE"
                | "GROUP"
                | "HAVING"
                | "ORDER"
                | "LIMIT"
                | "OFFSET"
        )
    }
}

#[derive(Debug, Clone)]
pub struct Token {
    pub kind: TokenKind,
    pub span: (usize, usize),
}

impl Token {
    #[inline]
    pub fn new(kind: TokenKind, start: usize, end: usize) -> Self {
        Self {
            kind,
            span: (start, end),
        }
    }

    #[inline]
    pub fn is_keyword(&self, kw: &str) -> bool {
        if let TokenKind::Keyword(ref s) = self.kind {
            s.eq_ignore_ascii_case(kw)
        } else {
            false
        }
    }

    #[inline]
    pub fn is_identifier(&self, name: &str) -> bool {
        if let TokenKind::Identifier(ref s) = self.kind {
            s == name
        } else {
            false
        }
    }

    pub fn to_string(&self) -> String {
        format!("{:?}", self.kind)
    }
}

#[inline]
pub fn ident(name: &str, start: usize, end: usize) -> Token {
    Token::new(TokenKind::Identifier(name.to_string()), start, end)
}

#[inline]
pub fn keyword(kw: &str, start: usize, end: usize) -> Token {
    Token::new(TokenKind::Keyword(kw.to_uppercase()), start, end)
}

#[inline]
pub fn integer_lit(n: i64, start: usize, end: usize) -> Token {
    Token::new(TokenKind::Integer(n), start, end)
}

#[inline]
pub fn float_lit(f: f64, start: usize, end: usize) -> Token {
    Token::new(TokenKind::Float(f), start, end)
}

#[inline]
pub fn string_lit(s: &str, start: usize, end: usize) -> Token {
    Token::new(TokenKind::String(s.to_string()), start, end)
}

#[inline]
pub fn quoted_ident(s: &str, start: usize, end: usize) -> Token {
    Token::new(TokenKind::QuotedIdentifier(s.to_string()), start, end)
}

#[inline]
pub fn dollar_param(n: usize, start: usize, end: usize) -> Token {
    Token::new(TokenKind::DollarParameter(n), start, end)
}

#[inline]
pub fn named_param(name: &str, start: usize, end: usize) -> Token {
    Token::new(TokenKind::NamedParameter(name.to_string()), start, end)
}

#[inline]
pub fn at_param(name: &str, start: usize, end: usize) -> Token {
    Token::new(TokenKind::AtParameter(name.to_string()), start, end)
}

#[inline]
pub fn question_param(start: usize, end: usize) -> Token {
    Token::new(TokenKind::QuestionParameter, start, end)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_token_new() {
        let t = Token::new(TokenKind::Integer(42), 0, 2);
        assert_eq!(t.kind, TokenKind::Integer(42));
        assert_eq!(t.span, (0, 2));
    }

    #[test]
    fn test_is_keyword_case_insensitive() {
        let t = Token::new(TokenKind::Keyword("SELECT".to_string()), 0, 6);
        assert!(t.is_keyword("SELECT"));
        assert!(t.is_keyword("select"));
        assert!(t.is_keyword("SeLeCt"));
        assert!(!t.is_keyword("INSERT"));
    }

    #[test]
    fn test_is_identifier() {
        let t = Token::new(TokenKind::Identifier("users".to_string()), 0, 5);
        assert!(t.is_identifier("users"));
        assert!(!t.is_identifier("Users"));
    }

    #[test]
    fn test_factory_ident() {
        let t = ident("users", 0, 5);
        assert_eq!(t.kind, TokenKind::Identifier("users".to_string()));
    }

    #[test]
    fn test_factory_keyword_uppercases() {
        let t = keyword("select", 0, 6);
        assert_eq!(t.kind, TokenKind::Keyword("SELECT".to_string()));
    }

    #[test]
    fn test_factory_integer() {
        let t = integer_lit(42, 0, 2);
        assert_eq!(t.kind, TokenKind::Integer(42));
    }

    #[test]
    fn test_factory_float() {
        let t = float_lit(3.14, 0, 4);
        assert_eq!(t.kind, TokenKind::Float(3.14));
    }

    #[test]
    fn test_factory_string() {
        let t = string_lit("hello", 0, 7);
        assert_eq!(t.kind, TokenKind::String("hello".to_string()));
    }

    #[test]
    fn test_factory_quoted_ident() {
        let t = quoted_ident("my table", 0, 10);
        assert_eq!(t.kind, TokenKind::QuotedIdentifier("my table".to_string()));
    }

    #[test]
    fn test_factory_dollar_param() {
        let t = dollar_param(42, 0, 3);
        assert_eq!(t.kind, TokenKind::DollarParameter(42));
    }

    #[test]
    fn test_factory_named_param() {
        let t = named_param("name", 0, 5);
        assert_eq!(t.kind, TokenKind::NamedParameter("name".to_string()));
    }

    #[test]
    fn test_factory_at_param() {
        let t = at_param("name", 0, 5);
        assert_eq!(t.kind, TokenKind::AtParameter("name".to_string()));
    }

    #[test]
    fn test_factory_question_param() {
        let t = question_param(0, 1);
        assert_eq!(t.kind, TokenKind::QuestionParameter);
    }

    #[test]
    fn test_token_to_string() {
        let t = Token::new(TokenKind::Integer(42), 0, 2);
        assert_eq!(t.to_string(), "Integer(42)");
    }

    #[test]
    fn test_token_clone() {
        let t = Token::new(TokenKind::String("x".to_string()), 0, 3);
        let t2 = t.clone();
        assert_eq!(t.kind, t2.kind);
        assert_eq!(t.span, t2.span);
    }

    #[test]
    fn test_keyword_empty() {
        let t = Token::new(TokenKind::Keyword("".to_string()), 0, 0);
        assert!(t.is_keyword(""));
    }

    #[test]
    fn test_is_join_keyword_for_join_types() {
        for kw in &[
            "JOIN", "INNER", "LEFT", "RIGHT", "FULL", "CROSS", "NATURAL", "ON", "USING",
        ] {
            let kind = TokenKind::Keyword(kw.to_string());
            assert!(kind.is_join_keyword(), "{} должен быть join-keyword", kw);
        }
    }

    #[test]
    fn test_is_join_keyword_for_clauses() {
        for kw in &["WHERE", "GROUP", "HAVING", "ORDER", "LIMIT", "OFFSET"] {
            let kind = TokenKind::Keyword(kw.to_string());
            assert!(kind.is_join_keyword(), "{} должен быть clause-keyword", kw);
        }
    }

    #[test]
    fn test_is_join_keyword_for_non_keywords() {
        assert!(!TokenKind::Identifier("users".to_string()).is_join_keyword());
        assert!(!TokenKind::Integer(42).is_join_keyword());
        assert!(!TokenKind::Comma.is_join_keyword());
        assert!(!TokenKind::RParen.is_join_keyword());
        assert!(!TokenKind::Eof.is_join_keyword());
    }

    #[test]
    fn test_is_join_keyword_negative_cases() {
        assert!(!TokenKind::Keyword("AS".to_string()).is_join_keyword());
        assert!(!TokenKind::Keyword("AND".to_string()).is_join_keyword());
        assert!(!TokenKind::Keyword("SELECT".to_string()).is_join_keyword());
        assert!(!TokenKind::Keyword("UNION".to_string()).is_join_keyword());
        assert!(!TokenKind::Keyword("INTERSECT".to_string()).is_join_keyword());
        assert!(!TokenKind::Keyword("EXCEPT".to_string()).is_join_keyword());
    }
}