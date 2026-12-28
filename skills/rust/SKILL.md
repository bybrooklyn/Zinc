---
name: rust
description: Rust (edition 2024) code, Cargo and borrow checker errors. Use before writing or fixing any .rs file or Cargo.toml.
---
# Rust, edition 2024

Read `edition` and `rust-version` in Cargo.toml first and stay inside them. `cargo --version` says what is here.

## 1. What edition 2024 changed

```rust
// WRONG: extern "C" { fn abs(x: i32) -> i32; }
unsafe extern "C" {
    safe fn abs(x: i32) -> i32; // or leave `safe` out and call it in `unsafe`
}

#[unsafe(no_mangle)] // WRONG: #[no_mangle]
pub extern "C" fn twice(x: i32) -> i32 {
    x * 2
}

fn main() {
    assert_eq!(abs(-3), 3);
    // SAFETY: no other thread reads the environment yet
    unsafe { std::env::set_var("K", "v") }; // set_var and remove_var are unsafe now
    let r#gen = twice(2); // `gen` is a reserved word
    assert_eq!(r#gen, 4);
}
```

`static mut` references are refused: use an atomic, `Mutex`, `LazyLock` or `OnceLock`.

## 2. Newer forms worth using

```rust
use std::sync::{LazyLock, Mutex};

// std has these: no lazy_static or once_cell needed
static SEEN: LazyLock<Mutex<Vec<u32>>> = LazyLock::new(|| Mutex::new(Vec::new()));

fn first_even(v: Option<&[u32]>) -> u32 {
    // let chains (edition 2024)
    if let Some(s) = v && let Some(n) = s.iter().find(|n| **n % 2 == 0) {
        return *n;
    }
    0
}

fn main() {
    SEEN.lock().unwrap().push(1);
    assert_eq!(first_even(Some(&[1, 4])), 4);
    let Some(last) = [1, 2].last() else { panic!("empty") };
    assert_eq!(*last, 2);
    let add = async |x: u32| x + 1; // async closure
    let _not_run = add(1);
}
```

## 3. Borrow errors and the usual fix

```rust
use std::collections::HashMap;

fn main() {
    // E0502: a reference into the list is held while the list changes. Copy the value out.
    let mut v = vec![1, 2];
    let first = v[0]; // WRONG: let first = &v[0];
    v.push(3);
    assert_eq!(first, 1);

    // one lookup, not contains_key then get_mut
    let mut m: HashMap<String, u32> = HashMap::new();
    *m.entry("a".to_string()).or_insert(0) += 1;

    // E0382: moved, then used. Borrow in the loop.
    let names = vec![String::from("x")];
    for n in &names {
        assert_eq!(n, "x");
    }
    assert_eq!(names.len(), 1);

    // two mutable parts of one slice
    let mut a = [1, 2, 3, 4];
    let (l, r) = a.split_at_mut(2);
    l[0] += r[0];
    assert_eq!(a[0], 4);

    // take a field out of &mut without cloning
    let mut o = Some(String::from("y"));
    assert_eq!(o.take().as_deref(), Some("y"));
}
```

`E0515`/`E0597` (returns or keeps a reference to a local): return the owned value. Do not add `.clone()` or `'static` only to silence the compiler; fix who owns the data.

## 4. Errors

```rust
use std::fmt;

#[derive(Debug)]
enum Error {
    Parse(std::num::ParseIntError),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Parse(e) => write!(f, "not a number: {e}"),
        }
    }
}

impl std::error::Error for Error {}

impl From<std::num::ParseIntError> for Error {
    fn from(e: std::num::ParseIntError) -> Self {
        Error::Parse(e)
    }
}

fn double(s: &str) -> Result<u32, Error> {
    Ok(s.trim().parse::<u32>()? * 2) // ? converts through From
}

#[test]
fn doubles() {
    assert_eq!(double(" 2 ").unwrap(), 4);
    assert!(double("x").is_err());
}
```

No `unwrap()` on input the program does not control. Use `thiserror`/`anyhow` only if Cargo.toml already has them.

## 5. Build, test, read

- `cargo check` (fast), `cargo test name_part`, `cargo clippy --all-targets`, `cargo fmt --check`
- Read the first error. `rustc --explain E0502` explains a code. The `help:` line is often right, but not when it says to add `clone`.
- Add crates with `cargo add name`; do not write versions from memory.
