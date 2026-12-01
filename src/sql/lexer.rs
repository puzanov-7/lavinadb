// ============================================================================
// src/sql/lexer.rs – MVP tokenizer
// ============================================================================

use crate::sql::tokens::{Token, TokenKind};
use std::iter::Peekable;
use std::str::Chars;

pub struct Lexer<'a> {
    chars: Peekable<Chars<'a>>,
    pos: usize,
}

impl<'a> Lexer<'a> {
    pub fn new(input: &'a str) -> Self {
        Self {
            chars: input.chars().peekable(),
            pos: 0,
        }
    }

    pub fn tokenize(&mut self) -> Vec<Token> {
        let mut tokens = Vec::new();
        while let Some(tok) = self.next_token() {
            if matches!(tok.kind, TokenKind::Eof) {
                continue;
            }
            tokens.push(tok);
        }
        tokens
    }

    pub fn next_token(&mut self) -> Option<Token> {
        self.skip_whitespace();
        self.skip_comments();

        let start = self.pos;
        let c = self.chars.next()?;
        self.pos += c.len_utf8();

        let tok_kind = match c {
            c if c.is_alphabetic() || c == '_' => {
                let mut ident = String::new();
                ident.push(c);
                ident.push_str(&self.read_while(|ch| ch.is_alphanumeric() || ch == '_'));

                let upper = ident.to_uppercase();
                if is_sql_keyword(&upper) {
                    TokenKind::Keyword(upper)
                } else {
                    TokenKind::Identifier(ident)
                }
            }

            c if c.is_ascii_digit() => {
                let mut num_str = String::new();
                num_str.push(c);
                num_str.push_str(&self.read_while(|ch| ch.is_ascii_digit()));

                let mut is_float = false;

                if self.chars.peek() == Some(&'.') {
                    let mut clone = self.chars.clone();
                    clone.next();
                    if let Some(&next) = clone.peek() {
                        if next.is_ascii_digit() {
                            num_str.push('.');
                            self.chars.next();
                            self.pos += 1;
                            num_str.push_str(&self.read_while(|ch| ch.is_ascii_digit()));
                            is_float = true;
                        }
                    }
                }

                if let Some(&exp_ch) = self.chars.peek() {
                    if exp_ch == 'e' || exp_ch == 'E' {
                        let mut clone = self.chars.clone();
                        clone.next();

                        let mut sign: Option<char> = None;
                        if let Some(&s) = clone.peek() {
                            if s == '+' || s == '-' {
                                sign = Some(s);
                                clone.next();
                            }
                        }

                        if let Some(&d) = clone.peek() {
                            if d.is_ascii_digit() {
                                self.chars.next();
                                self.pos += 1;
                                num_str.push(exp_ch);
                                if let Some(s) = sign {
                                    self.chars.next();
                                    self.pos += 1;
                                    num_str.push(s);
                                }
                                num_str.push_str(&self.read_while(|ch| ch.is_ascii_digit()));
                                is_float = true;
                            }
                        }
                    }
                }

                if is_float {
                    match num_str.parse::<f64>() {
                        Ok(v) => TokenKind::Float(v),
                        Err(_) => TokenKind::Float(0.0),
                    }
                } else {
                    match num_str.parse::<i64>() {
                        Ok(v) => TokenKind::Integer(v),
                        Err(_) => match num_str.parse::<f64>() {
                            Ok(v) => TokenKind::Float(v),
                            Err(_) => TokenKind::Eof,
                        },
                    }
                }
            }

            '\'' => {
                let content = self.read_string_literal('\'');
                TokenKind::String(content)
            }

            '"' => {
                let content = self.read_quoted_identifier();
                TokenKind::QuotedIdentifier(content)
            }

            '$' => {
                if let Some(&ch) = self.chars.peek() {
                    if ch.is_ascii_digit() {
                        let num_str = self.read_while(|ch| ch.is_ascii_digit());
                        if let Ok(n) = num_str.parse::<usize>() {
                            TokenKind::DollarParameter(n)
                        } else {
                            TokenKind::DollarParameter(0)
                        }
                    } else {
                        TokenKind::Identifier("$".to_string())
                    }
                } else {
                    TokenKind::Identifier("$".to_string())
                }
            }

            ':' => {
                if self.chars.peek() == Some(&':') {
                    self.chars.next();
                    self.pos += 1;
                    TokenKind::DoubleColon
                } else if let Some(&ch) = self.chars.peek() {
                    if ch.is_alphabetic() || ch == '_' {
                        let name = self.read_while(|ch| ch.is_alphanumeric() || ch == '_');
                        TokenKind::NamedParameter(name)
                    } else {
                        TokenKind::Colon
                    }
                } else {
                    TokenKind::Colon
                }
            }

            '@' => {
                if let Some(&ch) = self.chars.peek() {
                    if ch.is_alphabetic() || ch == '_' {
                        let name = self.read_while(|ch| ch.is_alphanumeric() || ch == '_');
                        TokenKind::AtParameter(name)
                    } else {
                        TokenKind::Eof
                    }
                } else {
                    TokenKind::Eof
                }
            }

            '?' => TokenKind::QuestionParameter,

            '(' => TokenKind::LParen,
            ')' => TokenKind::RParen,
            ',' => TokenKind::Comma,
            ';' => TokenKind::Semicolon,
            '.' => TokenKind::Dot,

            '=' => {
                if self.chars.peek() == Some(&'=') {
                    self.chars.next();
                    self.pos += 1;
                }
                TokenKind::Eq
            }

            '!' => {
                if self.chars.peek() == Some(&'=') {
                    self.chars.next();
                    self.pos += 1;
                    TokenKind::Neq
                } else if self.chars.peek() == Some(&'~') {
                    self.chars.next();
                    self.pos += 1;
                    if self.chars.peek() == Some(&'*') {
                        self.chars.next();
                        self.pos += 1;
                        TokenKind::RegExpNotMatchCaseInsensitive
                    } else {
                        TokenKind::RegExpNotMatch
                    }
                } else {
                    TokenKind::Eof
                }
            }

            '<' => match self.chars.peek() {
                Some('=') => {
                    self.chars.next();
                    self.pos += 1;
                    TokenKind::Lte
                }
                Some('>') => {
                    self.chars.next();
                    self.pos += 1;
                    TokenKind::Neq
                }
                Some('<') => {
                    self.chars.next();
                    self.pos += 1;
                    TokenKind::BitShiftLeft
                }
                _ => TokenKind::Lt,
            },

            '>' => match self.chars.peek() {
                Some('=') => {
                    self.chars.next();
                    self.pos += 1;
                    TokenKind::Gte
                }
                Some('>') => {
                    self.chars.next();
                    self.pos += 1;
                    TokenKind::BitShiftRight
                }
                _ => TokenKind::Gt,
            },

            '+' => TokenKind::Plus,
            '-' => TokenKind::Minus,
            '*' => TokenKind::Star,
            '/' => TokenKind::Slash,
            '%' => TokenKind::Percent,

            '&' => TokenKind::BitAnd,

            '|' => {
                if self.chars.peek() == Some(&'|') {
                    self.chars.next();
                    self.pos += 1;
                    TokenKind::Concat
                } else {
                    TokenKind::BitOr
                }
            }

            '^' => TokenKind::BitXor,

            '~' => {
                if self.chars.peek() == Some(&'*') {
                    self.chars.next();
                    self.pos += 1;
                    TokenKind::RegExpMatchCaseInsensitive
                } else {
                    TokenKind::RegExpMatch
                }
            }

            _ => TokenKind::Eof,
        };

        Some(Token::new(tok_kind, start, self.pos))
    }

    fn skip_whitespace(&mut self) {
        while let Some(&c) = self.chars.peek() {
            if c.is_whitespace() {
                self.chars.next();
                self.pos += c.len_utf8();
            } else {
                break;
            }
        }
    }

    fn skip_comments(&mut self) {
        loop {
            if self.chars.peek() == Some(&'-') {
                let mut clone = self.chars.clone();
                clone.next();
                if clone.peek() == Some(&'-') {
                    self.chars.next();
                    self.chars.next();
                    self.pos += 2;
                    while let Some(&c) = self.chars.peek() {
                        if c == '\n' {
                            break;
                        }
                        self.chars.next();
                        self.pos += c.len_utf8();
                    }
                    continue;
                }
            }

            if self.chars.peek() == Some(&'/') {
                let mut clone = self.chars.clone();
                clone.next();
                if clone.peek() == Some(&'*') {
                    self.chars.next();
                    self.chars.next();
                    self.pos += 2;

                    let mut depth: usize = 1;
                    while depth > 0 {
                        match self.chars.next() {
                            None => break,
                            Some('*') => {
                                self.pos += 1;
                                if self.chars.peek() == Some(&'/') {
                                    self.chars.next();
                                    self.pos += 1;
                                    depth -= 1;
                                }
                            }
                            Some('/') => {
                                self.pos += 1;
                                if self.chars.peek() == Some(&'*') {
                                    self.chars.next();
                                    self.pos += 1;
                                    depth += 1;
                                }
                            }
                            Some(c) => {
                                self.pos += c.len_utf8();
                            }
                        }
                    }
                    continue;
                }
            }

            break;
        }
    }

    fn read_while<F>(&mut self, mut pred: F) -> String
    where
        F: FnMut(char) -> bool,
    {
        let mut result = String::new();
        while let Some(&c) = self.chars.peek() {
            if pred(c) {
                result.push(c);
                self.chars.next();
                self.pos += c.len_utf8();
            } else {
                break;
            }
        }
        result
    }

    fn read_string_literal(&mut self, quote: char) -> String {
        let mut result = String::new();
        while let Some(c) = self.chars.next() {
            self.pos += c.len_utf8();
            if c == quote {
                if self.chars.peek() == Some(&quote) {
                    result.push(quote);
                    self.chars.next();
                    self.pos += 1;
                } else {
                    break;
                }
            } else if c == '\\' {
                if let Some(esc) = self.chars.next() {
                    self.pos += esc.len_utf8();
                    match esc {
                        'n' => result.push('\n'),
                        't' => result.push('\t'),
                        'r' => result.push('\r'),
                        '\\' => result.push('\\'),
                        '\'' => result.push('\''),
                        '"' => result.push('"'),
                        '0' => result.push('\0'),
                        'b' => result.push('\x08'),
                        'f' => result.push('\x0C'),
                        '\n' => {}
                        _ => result.push(esc),
                    }
                } else {
                    result.push(c);
                }
            } else {
                result.push(c);
            }
        }
        result
    }

    fn read_quoted_identifier(&mut self) -> String {
        let mut result = String::new();
        while let Some(c) = self.chars.next() {
            self.pos += c.len_utf8();
            if c == '"' {
                if self.chars.peek() == Some(&'"') {
                    result.push('"');
                    self.chars.next();
                    self.pos += 1;
                } else {
                    break;
                }
            } else {
                result.push(c);
            }
        }
        result
    }
}

fn is_sql_keyword(upper: &str) -> bool {
    matches!(
        upper,
        "ALL"
            | "AND"
            | "AS"
            | "ASC"
            | "AVG"
            | "BEGIN"
            | "BETWEEN"
            | "BOOL"
            | "BOOLEAN"
            | "BY"
            | "CASE"
            | "CAST"
            | "CHECK"
            | "COALESCE"
            | "COMMIT"
            | "CONSTRAINT"
            | "COUNT"
            | "CREATE"
            | "CROSS"
            | "CURRENT_TIMESTAMP"
            | "DEFAULT"
            | "DELETE"
            | "DESC"
            | "DISTINCT"
            | "DROP"
            | "ELSE"
            | "END"
            | "EXISTS"
            | "FALSE"
            | "FIRST"
            | "FLOAT"
            | "FROM"
            | "FULL"
            | "GROUP"
            | "HAVING"
            | "IF"
            | "ILIKE"
            | "IN"
            | "INDEX"
            | "INNER"
            | "INSERT"
            | "INT"
            | "INTEGER"
            | "INTO"
            | "IS"
            | "JOIN"
            | "KEY"
            | "LAST"
            | "LEFT"
            | "LIKE"
            | "LIMIT"
            | "MAX"
            | "MIN"
            | "NATURAL"
            | "NOT"
            | "NOW"
            | "NULL"
            | "NULLIF"
            | "NULLS"
            | "OFFSET"
            | "ON"
            | "OR"
            | "ORDER"
            | "OUTER"
            | "PRIMARY"
            | "READ"
            | "RIGHT"
            | "ROLLBACK"
            | "ROUND"
            | "SELECT"
            | "SET"
            | "START"
            | "SUBSTR"
            | "SUBSTRING"
            | "SUM"
            | "TABLE"
            | "TEXT"
            | "THEN"
            | "TRANSACTION"
            | "TRIM"
            | "TRUE"
            | "UNIQUE"
            | "UNKNOWN"
            | "UPDATE"
            | "UPPER"
            | "USING"
            | "VALUES"
            | "WHEN"
            | "WHERE"
            | "WORK"
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn kinds(input: &str) -> Vec<TokenKind> {
        Lexer::new(input).tokenize().into_iter().map(|t| t.kind).collect()
    }

    #[test]
    fn test_empty_input() {
        assert!(Lexer::new("").tokenize().is_empty());
    }

    #[test]
    fn test_whitespace_only() {
        assert!(Lexer::new("   \n\t  ").tokenize().is_empty());
    }

    #[test]
    fn test_select_1() {
        let k = kinds("SELECT 1");
        assert_eq!(k.len(), 2);
        assert_eq!(k[0], TokenKind::Keyword("SELECT".to_string()));
        assert_eq!(k[1], TokenKind::Integer(1));
    }

    #[test]
    fn test_keyword_case_insensitive() {
        let k = kinds("select");
        assert_eq!(k[0], TokenKind::Keyword("SELECT".to_string()));
    }

    #[test]
    fn test_identifiers_lowercased_are_kept_as_is() {
        let k = kinds("foo");
        assert_eq!(k[0], TokenKind::Identifier("foo".to_string()));
    }

    #[test]
    fn test_quoted_identifier() {
        let k = kinds("\"my table\"");
        assert_eq!(k[0], TokenKind::QuotedIdentifier("my table".to_string()));
    }

    #[test]
    fn test_string_literal() {
        let k = kinds("'hello'");
        assert_eq!(k[0], TokenKind::String("hello".to_string()));
    }

    #[test]
    fn test_string_escape() {
        let k = kinds(r"'a\nb'");
        assert_eq!(k[0], TokenKind::String("a\nb".to_string()));
    }

    #[test]
    fn test_string_doubled_quote() {
        let k = kinds("'it''s'");
        assert_eq!(k[0], TokenKind::String("it's".to_string()));
    }

    #[test]
    fn test_integer() {
        let k = kinds("42");
        assert_eq!(k[0], TokenKind::Integer(42));
    }

    #[test]
    fn test_negative_is_minus_then_int() {
        let k = kinds("-7");
        assert_eq!(k[0], TokenKind::Minus);
        assert_eq!(k[1], TokenKind::Integer(7));
    }

    #[test]
    fn test_overflow_integer_falls_back_to_float() {
        let k = kinds("9223372036854775808");
        assert_eq!(k.len(), 1);
        match k[0] {
            TokenKind::Float(f) => assert!(f > 9.0e18),
            other => panic!("expected Float, got {:?}", other),
        }
    }

    #[test]
    fn test_float() {
        let k = kinds("3.14");
        assert_eq!(k[0], TokenKind::Float(3.14));
    }

    #[test]
    fn test_float_exponent() {
        let k = kinds("1e10");
        assert_eq!(k[0], TokenKind::Float(1e10));
    }

    #[test]
    fn test_float_exponent_signed() {
        let k = kinds("1e-3");
        assert_eq!(k[0], TokenKind::Float(1e-3));
    }

    #[test]
    fn test_dollar_param() {
        let k = kinds("$1");
        assert_eq!(k[0], TokenKind::DollarParameter(1));
    }

    #[test]
    fn test_named_param() {
        let k = kinds(":name");
        assert_eq!(k[0], TokenKind::NamedParameter("name".to_string()));
    }

    #[test]
    fn test_question_param() {
        let k = kinds("?");
        assert_eq!(k[0], TokenKind::QuestionParameter);
    }

    #[test]
    fn test_at_param() {
        let k = kinds("@name");
        assert_eq!(k[0], TokenKind::AtParameter("name".to_string()));
    }

    #[test]
    fn test_double_colon() {
        let k = kinds("x::int");
        assert_eq!(k[0], TokenKind::Identifier("x".to_string()));
        assert_eq!(k[1], TokenKind::DoubleColon);
        assert_eq!(k[2], TokenKind::Keyword("INT".to_string()));
    }

    #[test]
    fn test_comparison_ops() {
        assert_eq!(kinds("=")[0], TokenKind::Eq);
        assert_eq!(kinds("<>")[0], TokenKind::Neq);
        assert_eq!(kinds("!=")[0], TokenKind::Neq);
        assert_eq!(kinds("<")[0], TokenKind::Lt);
        assert_eq!(kinds(">")[0], TokenKind::Gt);
        assert_eq!(kinds("<=")[0], TokenKind::Lte);
        assert_eq!(kinds(">=")[0], TokenKind::Gte);
    }

    #[test]
    fn test_double_equals_lexes_as_eq() {
        let k = kinds("==");
        assert_eq!(k.len(), 1);
        assert_eq!(k[0], TokenKind::Eq);
    }

    #[test]
    fn test_bitwise_ops() {
        assert_eq!(kinds("&")[0], TokenKind::BitAnd);
        assert_eq!(kinds("|")[0], TokenKind::BitOr);
        assert_eq!(kinds("^")[0], TokenKind::BitXor);
        assert_eq!(kinds("<<")[0], TokenKind::BitShiftLeft);
        assert_eq!(kinds(">>")[0], TokenKind::BitShiftRight);
    }

    #[test]
    fn test_concat_op() {
        assert_eq!(kinds("||")[0], TokenKind::Concat);
    }

    #[test]
    fn test_regexp_ops() {
        assert_eq!(kinds("~")[0], TokenKind::RegExpMatch);
        assert_eq!(kinds("~*")[0], TokenKind::RegExpMatchCaseInsensitive);
        assert_eq!(kinds("!~")[0], TokenKind::RegExpNotMatch);
        assert_eq!(kinds("!~*")[0], TokenKind::RegExpNotMatchCaseInsensitive);
    }

    #[test]
    fn test_plus_minus_no_compound() {
        let k = kinds("+=");
        assert_eq!(k[0], TokenKind::Plus);
        assert_eq!(k[1], TokenKind::Eq);

        let k = kinds("-=");
        assert_eq!(k[0], TokenKind::Minus);
        assert_eq!(k[1], TokenKind::Eq);
    }

    #[test]
    fn test_punctuation() {
        let k = kinds("(a, b; c.d)");
        assert_eq!(k[0], TokenKind::LParen);
        assert_eq!(k[1], TokenKind::Identifier("a".to_string()));
        assert_eq!(k[2], TokenKind::Comma);
        assert_eq!(k[5], TokenKind::Semicolon);
        assert_eq!(k[7], TokenKind::Dot);
        assert_eq!(k[9], TokenKind::RParen);
    }

    #[test]
    fn test_line_comment_skipped() {
        let k = kinds("SELECT 1 -- comment\nFROM t");
        assert_eq!(k[0], TokenKind::Keyword("SELECT".to_string()));
        assert_eq!(k[1], TokenKind::Integer(1));
        assert_eq!(k[2], TokenKind::Keyword("FROM".to_string()));
    }

    #[test]
    fn test_block_comment_skipped() {
        let k = kinds("SELECT /* hi */ 1");
        assert_eq!(k[0], TokenKind::Keyword("SELECT".to_string()));
        assert_eq!(k[1], TokenKind::Integer(1));
    }

    #[test]
    fn test_nested_block_comment() {
        let k = kinds("SELECT /* a /* b */ c */ 1");
        assert_eq!(k[0], TokenKind::Keyword("SELECT".to_string()));
        assert_eq!(k[1], TokenKind::Integer(1));
    }

    #[test]
    fn test_removed_keyword_is_identifier() {
        assert_eq!(kinds("merge")[0], TokenKind::Identifier("merge".to_string()));
        assert_eq!(kinds("vacuum")[0], TokenKind::Identifier("vacuum".to_string()));
        assert_eq!(kinds("explain")[0], TokenKind::Identifier("explain".to_string()));
        assert_eq!(kinds("savepoint")[0], TokenKind::Identifier("savepoint".to_string()));
        assert_eq!(kinds("show")[0], TokenKind::Identifier("show".to_string()));
        assert_eq!(kinds("copy")[0], TokenKind::Identifier("copy".to_string()));
        assert_eq!(kinds("grant")[0], TokenKind::Identifier("grant".to_string()));
        assert_eq!(kinds("revoke")[0], TokenKind::Identifier("revoke".to_string()));
        assert_eq!(kinds("trigger")[0], TokenKind::Identifier("trigger".to_string()));
        assert_eq!(kinds("view")[0], TokenKind::Identifier("view".to_string()));
        assert_eq!(kinds("schema")[0], TokenKind::Identifier("schema".to_string()));
        assert_eq!(kinds("sequence")[0], TokenKind::Identifier("sequence".to_string()));
        assert_eq!(kinds("returning")[0], TokenKind::Identifier("returning".to_string()));
        assert_eq!(kinds("conflict")[0], TokenKind::Identifier("conflict".to_string()));
        assert_eq!(kinds("alter")[0], TokenKind::Identifier("alter".to_string()));
        assert_eq!(kinds("truncate")[0], TokenKind::Identifier("truncate".to_string()));
    }

    #[test]
    fn test_kept_keyword() {
        assert_eq!(kinds("select")[0], TokenKind::Keyword("SELECT".to_string()));
        assert_eq!(kinds("where")[0], TokenKind::Keyword("WHERE".to_string()));
        assert_eq!(kinds("group")[0], TokenKind::Keyword("GROUP".to_string()));
        assert_eq!(kinds("join")[0], TokenKind::Keyword("JOIN".to_string()));
        assert_eq!(kinds("primary")[0], TokenKind::Keyword("PRIMARY".to_string()));
        assert_eq!(kinds("count")[0], TokenKind::Keyword("COUNT".to_string()));
        assert_eq!(kinds("begin")[0], TokenKind::Keyword("BEGIN".to_string()));
        assert_eq!(kinds("commit")[0], TokenKind::Keyword("COMMIT".to_string()));
        assert_eq!(kinds("rollback")[0], TokenKind::Keyword("ROLLBACK".to_string()));
    }

    #[test]
    fn test_update_set_is_keyword() {
        let k = kinds("UPDATE t SET v = 1");
        assert_eq!(k[0], TokenKind::Keyword("UPDATE".to_string()));
        assert_eq!(k[1], TokenKind::Identifier("t".to_string()));
        assert_eq!(k[2], TokenKind::Keyword("SET".to_string()));
        assert_eq!(k[3], TokenKind::Identifier("v".to_string()));
    }

    #[test]
    fn test_exists_is_keyword() {
        let k = kinds("IF NOT EXISTS");
        assert_eq!(k[0], TokenKind::Keyword("IF".to_string()));
        assert_eq!(k[1], TokenKind::Keyword("NOT".to_string()));
        assert_eq!(k[2], TokenKind::Keyword("EXISTS".to_string()));
    }

    #[test]
    fn test_read_is_keyword() {
        let k = kinds("READ COMMITTED");
        assert_eq!(k[0], TokenKind::Keyword("READ".to_string()));
        assert_eq!(k[1], TokenKind::Identifier("committed".to_string()));
    }

    #[test]
    fn test_underscore_identifier() {
        let k = kinds("_foo_bar_");
        assert_eq!(k[0], TokenKind::Identifier("_foo_bar_".to_string()));
    }

    #[test]
    fn test_unicode_identifier() {
        let k = kinds("привет");
        assert_eq!(k[0], TokenKind::Identifier("привет".to_string()));
    }

    #[test]
    fn test_bracket_stops_tokenization() {
        let k = kinds("SELECT [1]");
        assert_eq!(k.len(), 1);
        assert_eq!(k[0], TokenKind::Keyword("SELECT".to_string()));
    }

    #[test]
    fn test_curly_stops_tokenization() {
        let k = kinds("SELECT {1}");
        assert_eq!(k.len(), 1);
        assert_eq!(k[0], TokenKind::Keyword("SELECT".to_string()));
    }
}