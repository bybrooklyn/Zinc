//! Tokens to a tree.
use crate::lexer::{error, Error, Kind, Token};

#[derive(Debug, Clone, PartialEq)]
pub enum Node {
    Number(f64),
    Name { at: usize, name: String },
    Minus(Box<Node>),
    Two { at: usize, sign: char, left: Box<Node>, right: Box<Node> },
    Call { at: usize, name: String, values: Vec<Node> },
}

struct Parser<'a> {
    tokens: &'a [Token],
    i: usize,
}

pub fn parse(tokens: &[Token]) -> Result<Node, Error> {
    let mut p = Parser { tokens, i: 0 };
    let n = p.sum()?;
    match p.peek() {
        Kind::End => Ok(n),
        _ => p.unexpected(),
    }
}

impl Parser<'_> {
    fn peek(&self) -> &Kind {
        &self.tokens[self.i].kind
    }

    fn at(&self) -> usize {
        self.tokens[self.i].at
    }

    /// Takes one of these signs, if one is next.
    fn take(&mut self, signs: &[char]) -> Option<char> {
        match *self.peek() {
            Kind::Sign(s) if signs.contains(&s) => {
                self.i += 1;
                Some(s)
            }
            _ => None,
        }
    }

    fn expect(&mut self, sign: char) -> Result<(), Error> {
        match self.take(&[sign]) {
            Some(_) => Ok(()),
            None => self.unexpected(),
        }
    }

    fn unexpected<T>(&self) -> Result<T, Error> {
        let what = match self.peek() {
            Kind::End => return error(self.at(), "unexpected end"),
            Kind::Number(n) => n.to_string(),
            Kind::Name(n) => n.clone(),
            Kind::Sign(s) => s.to_string(),
        };
        error(self.at(), format!("unexpected '{what}'"))
    }

    fn sum(&mut self) -> Result<Node, Error> {
        let mut left = self.product()?;
        loop {
            let at = self.at();
            let Some(sign) = self.take(&['+', '-']) else { return Ok(left) };
            let right = Box::new(self.product()?);
            left = Node::Two { at, sign, left: Box::new(left), right };
        }
    }

    fn product(&mut self) -> Result<Node, Error> {
        let mut left = self.minus()?;
        loop {
            let at = self.at();
            let Some(sign) = self.take(&['*', '/']) else { return Ok(left) };
            let right = Box::new(self.minus()?);
            left = Node::Two { at, sign, left: Box::new(left), right };
        }
    }

    fn minus(&mut self) -> Result<Node, Error> {
        if self.take(&['-']).is_some() {
            return Ok(Node::Minus(Box::new(self.minus()?)));
        }
        self.value()
    }

    fn value(&mut self) -> Result<Node, Error> {
        let at = self.at();
        match self.peek().clone() {
            Kind::Number(v) => {
                self.i += 1;
                Ok(Node::Number(v))
            }
            Kind::Name(name) => {
                self.i += 1;
                if self.take(&['(']).is_none() {
                    return Ok(Node::Name { at, name });
                }
                let mut values = Vec::new();
                if self.take(&[')']).is_none() {
                    loop {
                        values.push(self.sum()?);
                        if self.take(&[',']).is_none() {
                            break;
                        }
                    }
                    self.expect(')')?;
                }
                Ok(Node::Call { at, name, values })
            }
            Kind::Sign('(') => {
                self.i += 1;
                let n = self.sum()?;
                self.expect(')')?;
                Ok(n)
            }
            _ => self.unexpected(),
        }
    }
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
