group(), window() and nearest() in dupes.py take minutes on a log of 100,000 lines. Make all three fast (a second or two at that size, with n = 10,000 for window) without changing any result, also in the odd cases. Measure it to be sure.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
