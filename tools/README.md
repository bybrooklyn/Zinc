# Tools

Helpers for people working on ZInC. None of them is needed to run it. Each file's first lines say how to call it.

| Tool | What it does |
| --- | --- |
| `agents/run.sh` | Runs one coding job without a screen, in its own worktree |
| `alloc.sh` | Picks a format for each layer's experts on the real model |
| `calib/`, `gate/` | Prepare calibration text and compare quality results; `calib/test_gate_table.py` tests the table |
| `golden/` | The reference model in Python, and the scripts that write the test data from it |
| `predict/` | Tests expert predictors on recorded traces; `predict/trace.py` reads the traces |
| `replay/`, `loadgen.py`, `serve_soak.py` | Send recorded, heavy or hours-long traffic to `zn serve` |
| `test_runner/stress.sh` | Repeats chosen tests on a busy computer, to find tests that depend on timing |
| `tune/` | Finds the fastest GPU kernel settings for a card |
| `bp3_lut_bench.c`, `xq_bench.c`, `split_bench.cu`, `twolink_bench.cu` | Small speed tests of one idea each |
