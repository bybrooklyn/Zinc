use calc::{calc, Names};

fn names() -> Names {
    Names::from([("x".to_string(), 3.0), ("rate_2".to_string(), 0.5)])
}

fn value(text: &str) -> f64 {
    calc(text, &names()).unwrap()
}

fn why(text: &str) -> String {
    calc(text, &names()).unwrap_err().to_string()
}

#[test]
fn values() {
    assert_eq!(value("1 + 2*x"), 7.0);
    assert_eq!(value("10 - 2 - 3"), 5.0);
    assert_eq!(value("-(2 - 5) * rate_2"), 1.5);
    assert_eq!(value("max(1, min(x, 2)) + sqrt(16)"), 6.0);
}

#[test]
fn errors() {
    assert_eq!(why("1 +"), "column 4: unexpected end");
    assert_eq!(why("(1 + 2"), "column 7: unexpected end");
    assert_eq!(why("1 / (x - 3)"), "column 3: division by zero");
    assert_eq!(why("y"), "column 1: unknown name 'y'");
    assert_eq!(why("min(1)"), "column 1: min takes 2 values");
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
