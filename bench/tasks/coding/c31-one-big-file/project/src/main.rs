use std::path::Path;

use shelfscan::{Holder, ProcTree, count, plan_for, probe, usage};

fn main() {
    let dirs: Vec<String> = std::env::args().skip(1).collect();
    let tree = ProcTree::new();
    for d in &dirs {
        let path = Path::new(d);
        let held = match usage(path, &tree) {
            Holder::Free => "free".to_owned(),
            other => other.blocking().unwrap_or_default(),
        };
        match probe(path) {
            Ok(v) => println!("{d}: {:?}, {held}", plan_for(&v)),
            Err(e) => println!("{d}: {e}"),
        }
    }
    println!("{}", count(dirs.len() as u64, "folder", "folders"));
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
