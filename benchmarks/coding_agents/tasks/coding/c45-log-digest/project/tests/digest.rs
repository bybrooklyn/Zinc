#[test]
fn one_input() {
    let r = digest::digest(vec!["ab".into()], 1, |s| Ok(s.len()));
    assert_eq!((r.total, r.done), (2, 1));
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
