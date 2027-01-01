# Testing

Which tests to run, and when. The tiers are one test binary; the runner
(`dev_tools/test_runner/`) picks a tier's tests by name (`tiers.zig`).

| Command | What | When |
|---|---|---|
| `just test` (`zig build test`) | unit tier: no GPU (hidden from it), no spawned servers | while iterating |
| `just test-gpu` | GPU tier: every test that uses the GPU | after GPU or engine changes |
| `just test-e2e` | forked `zn serve`, `zn eval --local`, signals and shutdown | after server/CLI changes |
| `just test-all` | every test (the union of the three) | before reporting work done |
| `just test-safe` | fuzz targets and parser tests with safety checks on | after a change to anything that reads outside bytes |
| `just ci` | format, `test-all`, `test-safe`, release build, cross builds for macOS, Windows and aarch64 Linux | before a push (the gate) |

`-Dtest-filter=TEXT` (repeatable) narrows any of them. All use `--release=fast` and `nice`.
The unit tests run in several processes beside each other by default (CPU count, at most 6;
0.7 GB of memory each): `-Dtest-parts=N` overrides it, `-Dtest-parts=1` is the old serial run.
With that, a full unit run here takes minutes instead of about twenty minutes serial.

A plain `zig build test` is a debug build, and `--release=safe` an optimized one with the same
safety checks: a read past the end stops the test. In `--release=fast`, which is what ships, it goes on.
That is why the gate runs `just test-safe` too. Its `ZN_REQUIRE_SAFE=1` makes a test fail if the
build came out without the checks.

## Fuzz targets

What reads other people's bytes has a target in a `*_fuzz.zig` (listed in `src/tests/broken_input/fuzz_tests.zig`):
web pages, search results, PDF, zip, pictures, a provider's or an MCP server's answers, a
project's own files, program output, text for the terminal, requests to our servers. They are unit
tests that run a few hundred changed inputs each. Longer, and with the checks on:

- `just fuzz 600`: each target for 600 seconds, with new inputs each time. After a crash
  `.zig-cache/fuzz/<target>.bin` is the input that did it; `ZN_FUZZ_INPUT=.zig-cache/fuzz`
  runs those files alone.
- A failure names its input: `ZN_FUZZ_SEED=<s> ZN_FUZZ_FROM=<n> ZN_FUZZ_ITERS=1` runs that one alone.

A target checks more than that nothing crashes: a reply goes into a chat and out again as valid
JSON, text for the terminal has no escape sequence but ours. A new one is a function over bytes
and a few seeds, with `words` that the format is made of. An input that found a bug becomes a test
of its own.

## After a run

A report step prints every skipped test with its reason, any unit-tier test that tried
the GPU (add it to `gpu` in `tiers.zig`), and the slowest tests (`ZINC_TEST_SLOWEST=20`).
Per-test lines are in `.zig-cache/tmp/test-<step>-<binary>-<tier>.tsv`.

- **GPU skips.** A GPU test skips with a reason when there is no device or less than
  `ZINC_TEST_VRAM_MIB` (1024) free. `ZINC_REQUIRE_GPU=1` turns those skips, and a mid-test
  `error.GpuOom`, into failures: `just ci` sets it where `nvidia-smi` sees a GPU, so a green
  gate means the GPU tests ran. It also runs the GPU tier on the sm_61 PTX (`ZINC_PTX=61`).
- **Opt-in tests** skip unless asked: `ZINC_OOM_TESTS=1` (real OOM kills; pops desktop
  warnings), `ZINC_NET_TEST=1`, and the `ZINC_*_BENCH=1` timings.

## Writing tests

- No sleeps as synchronisation: wait for a condition with a generous timeout, or hold the
  scheduler (`hold` plus `pause`/`tick`, see `server/chat_history/conv_http_test.zig`).
- Skip with `testkit.skip("why", .{})` (`src/tests/testkit.zig`), GPU unavailability with
  `testkit.noGpu`; a bare `error.SkipZigTest` shows as "no reason given".
- Small memory; temp files with `std.testing.tmpDir` (under `.zig-cache/tmp`, on disk;
  `TMPDIR` points there too: `/tmp` may be a ramdisk).
- Restore globals and env vars you change (`defer`), so test order does not matter.
- A spawned `zn` gets `zinc.child.mark(&env)` (or `child.environ`): it dies with its parent,
  even a SIGKILLed one (`src/operating_systems/child.zig`). Kill other children on every exit path.
- A test that needs the GPU goes in the GPU tier; one that forks a server goes in e2e.
- The library's test binary has some defaults of `zn serve` off (`builtin.is_test`): GPU attention,
  pinned threads, `zn tune`'s and the first run's kernel picks, the caches of the trunk and of
  expert counts. A test of one of them sets it itself. `src/tests/whole_program/e2e_defaults_test.zig` starts the real
  program with nothing set, twice, so all of them run together, with a card on the card.
- The tier comes from the test's name: a title with "device", "on the GPU", "run_code" or "in the sandbox"
  (all in `tiers.zig`) leaves the unit tier, and `zig build test` does not run it. The runner fails on
  such a title until it is changed or its line stands in `dev_tools/test_runner/by_title.txt`.
