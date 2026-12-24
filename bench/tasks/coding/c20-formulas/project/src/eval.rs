//! The value of a tree.
use crate::lexer::{error, Error};
use crate::parser::Node;
use std::collections::HashMap;

pub type Names = HashMap<String, f64>;

pub fn eval(n: &Node, names: &Names) -> Result<f64, Error> {
    Ok(match n {
        Node::Number(v) => *v,
        Node::Name { at, name } => match names.get(name) {
            Some(v) => *v,
            None => return error(*at, format!("unknown name '{name}'")),
        },
        Node::Minus(x) => -eval(x, names)?,
        Node::Two { at, sign, left, right } => {
            let (a, b) = (eval(left, names)?, eval(right, names)?);
            match sign {
                '+' => a + b,
                '-' => a - b,
                '*' => a * b,
                _ if b == 0.0 => return error(*at, "division by zero"),
                _ => a / b,
            }
        }
        Node::Call { at, name, values } => {
            let takes = match name.as_str() {
                "min" | "max" => 2,
                "abs" | "sqrt" => 1,
                _ => return error(*at, format!("unknown function '{name}'")),
            };
            if values.len() != takes {
                return error(*at, format!("{name} takes {takes} value{}", if takes == 1 { "" } else { "s" }));
            }
            let v = values.iter().map(|x| eval(x, names)).collect::<Result<Vec<_>, _>>()?;
            match name.as_str() {
                "min" => v[0].min(v[1]),
                "max" => v[0].max(v[1]),
                "abs" => v[0].abs(),
                _ => v[0].sqrt(),
            }
        }
    })
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
