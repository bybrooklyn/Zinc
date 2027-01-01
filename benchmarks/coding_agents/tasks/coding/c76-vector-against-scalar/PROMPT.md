The AVX2 versions in fast.c passed `make test` and then gave wrong numbers (and once crashed) on real files. scalar.c is correct. Please fix fast.c so it agrees with it on any input, and keep it actually vectorised.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
