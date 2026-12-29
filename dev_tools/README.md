# Tools

Helpers for people working on Zinc. None of them is needed to run it. Each file's first lines say how to call it.

| Tool | What it does |
| --- | --- |
| `other_computers/amd-check.sh`, `other_computers/amd-check.ps1` | Try Zinc on an AMD or Intel card without the model and write down what came out ([docs/45](../docs/45-amd.md)) |
| `other_computers/win-check-kit.sh`, `other_computers/win-check.ps1` | The same for a real Windows PC |
| `agents/run.sh` | Runs one coding job without a screen, in its own worktree |
| `make_experts/alloc.sh` | Picks a format for each layer's experts on the real model |
| `drafter/` | Trains a small drafter; DSpine2 in NumPy, to check the engine against |
| `release/install_test.sh`, `release/release_test.sh` | Test the install and release scripts |
| `load_tests/needle.py` | Hides a fact in a long text, to check long context |
| `calib/`, `gate/` | Prepare calibration text and compare quality results; `calib/test_gate_table.py` tests the table |
| `golden/` | The reference model in Python, and the scripts that write the test data from it |
| `predict/` | Tests expert predictors on recorded traces; `predict/trace.py` reads the traces |
| `replay/`, `load_tests/loadgen.py`, `load_tests/serve_soak.py` | Send recorded, heavy or hours-long traffic to `zn serve` |
| `test_runner/stress.sh` | Repeats chosen tests on a busy computer, to find tests that depend on timing |
| `tune/` | Finds the fastest GPU kernel settings for a card |
| `experiments/bp3_lut_bench.c`, `experiments/xq_bench.c`, `experiments/split_bench.cu`, `experiments/twolink_bench.cu` | Small speed tests of one idea each |
