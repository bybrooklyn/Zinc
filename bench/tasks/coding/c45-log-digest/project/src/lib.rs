//! Reads many logs at once and counts in each what `parse` counts.

use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::thread;

#[derive(Debug, Default)]
pub struct Report {
    /// One for each input, in the order of the inputs.
    pub results: Vec<Result<usize, String>>,
    /// The sum over the inputs that could be read.
    pub total: usize,
    /// How many inputs could be read.
    pub done: usize,
}

/// `workers` threads work side by side. An input that `parse` refuses, or panics on, gets its own Err; the others
/// go on.
pub fn digest<F>(inputs: Vec<String>, workers: usize, parse: F) -> Report
where
    F: Fn(&str) -> Result<usize, String> + Send + Sync + 'static,
{
    let count = inputs.len();
    let queue = Arc::new(Mutex::new(inputs.into_iter().enumerate().rev().collect::<Vec<_>>()));
    let parse = Arc::new(parse);
    let total = Arc::new(Mutex::new(0usize));
    let (tx, rx) = mpsc::channel();

    for id in 0..workers {
        let queue = queue.clone();
        let parse = parse.clone();
        let total = total.clone();
        let tx = tx.clone();
        thread::spawn(move || {
            while let Some((_, input)) = queue.lock().unwrap().pop() {
                let r = parse(&input);
                if let Ok(n) = r {
                    let before = *total.lock().unwrap();
                    log(&format!("worker {id}: {before} + {n}"));
                    *total.lock().unwrap() = before + n;
                }
                tx.send(r).unwrap();
            }
        });
    }

    let mut report = Report::default();
    for r in rx {
        report.done += r.is_ok() as usize;
        report.results.push(r);
    }
    report.total = *total.lock().unwrap();
    debug_assert_eq!(report.results.len(), count);
    report
}

fn log(line: &str) {
    if std::env::var_os("DIGEST_LOG").is_some() {
        eprintln!("{line}");
    }
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
