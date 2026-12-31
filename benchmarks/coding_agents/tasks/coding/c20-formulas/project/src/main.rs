use std::process::ExitCode;

fn main() -> ExitCode {
    let mut args = std::env::args().skip(1);
    let Some(text) = args.next() else {
        eprintln!("usage: calc FORMULA [name=value ...]");
        return ExitCode::from(2);
    };
    let mut names = calc::Names::new();
    for a in args {
        match a.split_once('=').map(|(n, v)| (n, v.parse())) {
            Some((n, Ok(v))) => names.insert(n.to_string(), v),
            _ => {
                eprintln!("calc: not name=value: {a}");
                return ExitCode::from(2);
            }
        };
    }
    match calc::calc(&text, &names) {
        Ok(v) => println!("{v}"),
        Err(e) => {
            eprintln!("{e}");
            return ExitCode::FAILURE;
        }
    }
    ExitCode::SUCCESS
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
