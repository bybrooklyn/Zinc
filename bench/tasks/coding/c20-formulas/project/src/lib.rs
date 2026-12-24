pub mod eval;
pub mod lexer;
pub mod parser;

pub use eval::Names;
pub use lexer::Error;

/// The value of a formula.
pub fn calc(text: &str, names: &Names) -> Result<f64, Error> {
    eval::eval(&parser::parse(&lexer::tokens(text)?)?, names)
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
