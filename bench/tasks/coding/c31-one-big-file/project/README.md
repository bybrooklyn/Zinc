# shelfscan

A small library (and a command) that looks at an album folder: which drive it is on and how it could be
compressed there, what kind of data its files hold, and whether a program has something in it open.

    cargo run -- FOLDER...
    cargo test --offline

Other tools of ours use the library through `shelfscan::...`. No packages from outside.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
