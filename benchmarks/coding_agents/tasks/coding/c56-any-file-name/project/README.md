# Print shop helpers

`./apply.sh jobs/today.txt proofs -- wc -l` makes `proofs/menu.txt.out` and so on. Lines that start with `#` and empty lines in a list are not files. A line is a file name exactly as it stands.

`./in-dir.sh FOLDER COMMAND ...` runs something inside a folder.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
