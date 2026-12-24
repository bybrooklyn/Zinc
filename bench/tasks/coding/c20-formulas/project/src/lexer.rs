//! Text to tokens.

#[derive(Debug, Clone, PartialEq)]
pub enum Kind {
    Number(f64),
    Name(String),
    Sign(char),
    End,
}

/// A token and its column, counted from 1 in characters.
#[derive(Debug, Clone, PartialEq)]
pub struct Token {
    pub kind: Kind,
    pub at: usize,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Error {
    pub at: usize,
    pub why: String,
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        write!(f, "column {}: {}", self.at, self.why)
    }
}

pub fn error<T>(at: usize, why: impl Into<String>) -> Result<T, Error> {
    Err(Error { at, why: why.into() })
}

pub fn tokens(text: &str) -> Result<Vec<Token>, Error> {
    let c: Vec<char> = text.chars().collect();
    let mut out = Vec::new();
    let mut i = 0;
    while i < c.len() {
        let start = i;
        let kind = match c[i] {
            ' ' | '\t' => {
                i += 1;
                continue;
            }
            '0'..='9' | '.' => {
                while i < c.len() && (c[i].is_ascii_digit() || c[i] == '.') {
                    i += 1;
                }
                let s: String = c[start..i].iter().collect();
                match s.parse() {
                    Ok(v) => Kind::Number(v),
                    Err(_) => return error(start + 1, format!("not a number '{s}'")),
                }
            }
            'a'..='z' | 'A'..='Z' | '_' => {
                while i < c.len() && (c[i].is_ascii_alphanumeric() || c[i] == '_') {
                    i += 1;
                }
                Kind::Name(c[start..i].iter().collect())
            }
            s @ ('+' | '-' | '*' | '/' | '(' | ')' | ',') => {
                i += 1;
                Kind::Sign(s)
            }
            s => return error(start + 1, format!("unexpected '{s}'")),
        };
        out.push(Token { kind, at: start + 1 });
    }
    out.push(Token { kind: Kind::End, at: c.len() + 1 });
    Ok(out)
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
