# Contributing to Zinc

Contributions are welcome: code, kernels, docs, tests, bug reports and benchmarks from your machine.

- **Sign off every commit** under the Developer Certificate of Origin: `git commit -s` ([DCO.md](DCO.md)).
- **AI-assisted contributions are welcome.** You are responsible for what you submit: read it, run it, and make sure it passes `zig build test-all`.
- **Keep changes small,** one change a commit, with a test for anything that changes behaviour.
- **Speed and quality claims need a measurement:** the machine, the command and the numbers.

## Branches

- **`main`** is the stable version. Each state of `dev` that has passed the whole check goes there. Releases are its tags.
- **`dev`** is where work comes together. Start here, and open pull requests against it.
- **Your branch** starts from `dev` and does one bounded thing, such as `fix/slow-first-run`. Merge it into `dev` when every check passes, then delete it. Look at `test-windows` too: a run can be green while that job failed.
- **Tags** are for releases only. An idea goes in [TODO.md](TODO.md). A result goes in `docs/reports/` or `docs/research/`, also when it did not work.

Contributing does not mean you will be named in the Zinc paper.
