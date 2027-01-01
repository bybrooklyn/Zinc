Our rollout script, ops/rollout.py, cannot be trusted. Last month the power went during a deploy: the shop had no `current` at all, and after that every new attempt said another rollout was running. Another time a deploy was run twice and `rollback` then did nothing useful.

The README lists what the script promises. Make it keep all of those promises, including when it is cut off at any point or run again. It has to stay a Python script with the same commands, using only the standard library, and it has to work with what is on the server today (same layout, same state files or a take-over from them). Please test the cut-off cases, not only the normal run, and tell me what was wrong.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
