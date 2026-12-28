// expect: E0502
fn main() { let mut v = vec![1]; let f = &v[0]; v.push(2); println!("{f}"); }
