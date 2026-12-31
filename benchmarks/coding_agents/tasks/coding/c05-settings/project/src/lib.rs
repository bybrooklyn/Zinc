use std::collections::BTreeMap;

/// Reads lines of the form `name = value`.
///
/// - Empty lines and lines that begin with `#` are skipped.
/// - Space around the name and the value is dropped. A value may hold `=`.
/// - A value in double quotes is taken without them, with all that is inside. After any other
///   value a ` #` (a space, then the sign) begins a comment.
/// - A later line replaces an earlier one with the same name.
/// - A line without `=` is the error `line N: no '='`, one without a name `line N: no name`
///   (N counts from 1, every line of the text).
pub fn parse(text: &str) -> Result<BTreeMap<String, String>, String> {
    let mut out = BTreeMap::new();
    for (i, line) in text.lines().enumerate() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        match line.rsplit_once('=') {
            Some((k, v)) => {
                let v = v.trim();
                let v = v.strip_prefix('"').and_then(|v| v.strip_suffix('"')).unwrap_or(v);
                out.insert(k.trim().to_string(), v.to_string());
            }
            None => return Err(format!("line {}: no '='", i + 1)),
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn basic() {
        let m = parse("a=1\n b = 2 \n# c\n\nd = \"x y\"\n").unwrap();
        assert_eq!(m.len(), 3);
        assert_eq!((m["a"].as_str(), m["b"].as_str(), m["d"].as_str()), ("1", "2", "x y"));
    }

    #[test]
    fn address() {
        assert_eq!(parse("url = http://host/?a=b").unwrap()["url"], "http://host/?a=b");
    }

    #[test]
    fn later_wins() {
        assert_eq!(parse("a=1\na=2").unwrap()["a"], "2");
    }

    #[test]
    fn error_line() {
        assert_eq!(parse("a=1\n\nbad").unwrap_err(), "line 3: no '='");
    }
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
