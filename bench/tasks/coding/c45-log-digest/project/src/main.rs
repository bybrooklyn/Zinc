use std::{env, fs, process};

fn main() {
    let files: Vec<String> = env::args().skip(1).collect();
    if files.is_empty() {
        eprintln!("usage: digest FILE...");
        process::exit(2);
    }
    let texts = files.iter().map(|f| fs::read_to_string(f).unwrap_or_default()).collect();
    let report = digest::digest(texts, 4, |t| Ok(t.lines().filter(|l| l.contains("ERROR")).count()));
    for (f, r) in files.iter().zip(&report.results) {
        match r {
            Ok(n) => println!("{f}: {n}"),
            Err(e) => println!("{f}: {e}"),
        }
    }
    println!("{} errors in {} files", report.total, report.done);
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
