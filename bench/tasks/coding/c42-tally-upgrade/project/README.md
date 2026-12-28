# tally

Sums up stock movements.

    tally FILE [--top N]

A line of the file is `article;quantity;unit price in cents`; the quantity is negative for a return. Empty lines
and lines that start with `#` are skipped, Windows line ends are fine.

Output: one line for each article, `article quantity value`, the value in euros with two decimals
(`lamp 3 -0.05`), the highest value first, equal values by name. With `--top N` only the first N of these lines.
The last line is `total value` over all articles.

Exit codes: 1 `tally: cannot read FILE`, 2 `tally: line N: bad line`, 64 wrong usage. Messages go to stderr,
and then nothing is printed on stdout.

Build: `zig build-exe main.zig`. Tests: `zig test parse.zig`.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
