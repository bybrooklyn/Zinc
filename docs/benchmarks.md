# Benchmarks

One page for the numbers. Every cell is one of:

- **measured**: a run on the real model; the source commit or doc is named;
- **bench**: a synthetic or random-weights microbench, no real model (not a speed claim for `zn serve`);
- **modelled**: arithmetic from parts, never run;
- **TBD (measuring)**: a run is planned or in progress; nothing is claimed.

Rows move to "measured" only when a run record (`~/.zinc/perf/history.jsonl`, `~/.zinc/evals/history.jsonl`) backs them.

## Machine

| Field | Value |
|---|---|
| CPU | Ryzen 9700X (8 cores, one CCD). DDR5-6000 CL30 from 6 December 2026 to the BIOS update of 25 December, 4800 MT/s since (EXPO off), so for the 1.2 rows |
| GPU | RTX 3070 Ti, 8 GB |
| RAM | 30 GB, shared with a busy desktop (load ~9, 10 GB in swap during the runs below; `docs/22`) |
| OS | Linux 7.3.7 (CachyOS) |
| NVIDIA driver / CUDA | TBD (record `nvidia-smi` and `zn doctor` output with each run) |
| zn commit | per row below; `zn bench model` records it |
| Experts file | bitplane 3/4-bit, `~/.zinc/models/experts.q4x` (which variant: per row) |

A second machine: Ryzen 7 7800X3D, RTX 4070 Ti Super 16 GB, 64 GB RAM, Linux 7.3.10 (Fedora 44), NVIDIA driver 620.85.02. Its rows name it; every other row is the machine above.

## Decode (tok/s)

| Row | Value | State | Source |
|---|---|---|---|
| 39-token prompt, 200 tokens, GPU attention | 52.6-54.1 | measured | 615ca4d6, `docs/22` |
| 39-token prompt, CPU attention (`ZINC_GPU_ATTN=0`) | 50.0-50.4 | measured | 615ca4d6, `docs/22` |
| After an 8,029-token prompt, GPU attention | 48.6-51.5 | measured | 615ca4d6, `docs/22` |
| After an 8,029-token prompt, CPU attention | 37.0-37.7 | measured | 615ca4d6, `docs/22` |
| Web UI, real use | 25-48 (46 avg) | measured | README |
| Short-context decode, chat / code / prose, median of 3, night of 2026-12-08/09 | 84-88 / 82-85 / 91-97 | measured, no run record kept | `docs/07` line 5 (the README quoted this until 2026-12-21) |
| Agentic coding runs, median, same night | 62-64 | measured, no run record kept | `docs/07` line 5 |
| v1.1.1, 15-token prompt, 128 tokens, median of 3, two rounds, 2026-12-16 (Discord closed, 5.8 GB VRAM free) | 83.6 / 83.3 | measured, run record not in the repo | `zn bench model` |
| v1.1.1, after an 8,192-token prompt, same runs | 81.3 / 79.0 | measured, run record not in the repo | same |
| v1.0.0, same night and settings, short / after 8K | 80.3, 78.6 / 71.9, 71.4 | measured, run record not in the repo | same |
| b63af430 with Discord and a browser open (~4.4 GB VRAM free), 2026-12-13, short, two runs | 55.2 / 66.1 | measured, run record not in the repo | `zn bench model` (the README's 55 to 66) |
| MTP depth 4 on ordinary text, 2026-12-16 | 73.3 (plain 82.0; 1.23 tokens a round, 56% accepted) | measured, run record not in the repo | same; code text not timed |
| After a 42K / 80K / 162K / 325K prompt, one run each, 580739aa, 2026-12-09 | 48.0 / 43.2 / 34.9 / 27.4 | measured, run record not in the repo | `zn gen`; the hidden fact was found each time |
| Decode after a 650K prompt | did not run: out of RAM on this 30 GB machine | | 2026-12-09 |
| Decode after a 1M prompt | TBD | | |
| Decode with NVFP4 KV (`ZINC_KV=nvfp4`) | TBD (measuring) | | |
| MTP head on a warm `zn serve`, code / prose, short prompts, four runs a side, 2026-12-22 | 80, 101, 100, 99 / 71, 86, 86, 85 (plain 74, 87, 75, 81 / 87, 87, 75, 80) | measured, run record not in the repo | 384-token replies, temperature 0, other programs running |
| The same after a 14.5K code / 17.6K prose prompt | 72, 81, 80, 81 / 70, 70, 66, 71 (plain 77, 81, 46, 75 / 75, 81, 73, 73) | measured, run record not in the repo | with a 2,048-entry window before the first draft (now 256) |
| Agent-like chat on a warm `zn serve`: eight turns, each adding ~1,000 tokens of a file and answered in up to 140, tok/s after the first word, by drafting window, two runs, 2026-12-22 | 256: 82.7, 83.6; 1,024: 72.2, 72.5; head off: 83.1, 84.0 | measured, run record not in the repo | 0db1ed7d; the whole turn, prompt included, took 18.9, 18.8 / 20.8, 21.1 / 19.0, 18.6 ms a token |
| The same chat over twelve turns, time to the first word of the three turns that cross a multiple of 4,096, two runs by turns, 2026-12-22 | 0.79, 0.82, 0.81 / 0.79, 0.82, 0.81 s (before, the multiple ending the slice: 1.31, 1.33, 1.40 / 1.34, 1.26, 1.39) | measured, run record not in the repo | 6ff19f17 against 0db1ed7d, window 256; the other nine turns 0.75-0.96 s on both |
| 384-token replies in the same runs, mean of eight (short code, 5K, 14.5K code, 17.6K prose, each asked twice) | 256: 91.2 (second run not used: it slowed down halfway, cause not found); 1,024: 87.8, 89.5; head off: 86.5, 87.1 | measured, run record not in the repo | short code alone: 103 / 101 / 90 |
| The same chat with the attention mirror's unbuilt VRAM lent to the expert cache (`ZINC_MIRROR_BORROW`, on by default since), six runs a side by turns, 2026-12-22 | lent: 87.2, 76.0, 85.0, 90.1, 90.7, 82.5 (median 86.1); not: 82.2, 79.0, 86.0, 82.5, 66.5, 74.2 (median 80.6) | measured, run record not in the repo | half of each side with a 64-entry drafting window, which gave no gain |
| 384-token replies in the same runs, medians of six: short code, 5K, 14.5K code, 17.6K prose, each asked twice | lent: 105.5, 109.4, 94.9, 94.9, 93.2, 97.2, 86.8, 87.2; not: 96.8, 104.8, 88.0, 87.2, 93.5, 93.8, 81.9, 86.8 | measured, run record not in the repo | first word of a new 5K prompt 2.16 s against 2.03; the other prompts within noise |
| 1.1.2 against 4a123b2f, both as shipped, four runs a side by turns, medians, 2026-12-22: 384-token replies to short code, 5K, 14.5K code, 17.6K prose, each asked twice | 101.5, 109.3, 86.9, 97.7, 99.0, 94.2, 84.7, 86.4 (1.1.2: 97.8, 100.9, 73.3, 85.2, 88.8, 95.1, 77.7, 84.2) | measured, run record not in the repo | SSD trims slowed parts of both sides |
| 1.1.2, 0c43c318 and the 1.1.3 code (cd2fcb9e), as shipped, three runs each by turns, medians, 2026-12-22 evening: first word of a chat turn that adds ~5K tokens, a new 5K prompt, a new 14.5K code prompt; then tok/s in a chat with small turns, and 384-token replies to 5K and 14.5K code | 3.60 / 3.05 / 3.01 s, 2.37 / 2.18 / 2.21, 4.87 / 4.29 / 4.54; 76.0 / 88.1 / 87.2, 65.7 / 81.7 / 87.8, 85.0 / 100.5 / 102.7 | measured, [run record](reports/runs/2026-12-22-serve.csv) | the README's table until 1.2; SSD trims slowed one run of each version |
| 1.2.1 and the 1.3 code (34d6fabf), experts not pinned (`--ram 10`) in both, three runs each by turns, medians, 2027-01-01 on an RTX 3070 Ti: first word of a new 5K-token prompt, a new 16.8K-token code prompt, and a small next turn; then tok/s over 384, 384 and 256 tokens | first word 4.84 / 5.23, 5.61 / 5.58, 0.33 / 0.33 s; 90.5 / 93.5, 97.5 / 115.5, 84.7 / 100.0 tok/s | measured, run record not in the repo | 5K first word varied 4.4 to 5.8 s in 1.3 between rounds |
| v1.1.3 and 04fca48c (1.2 before its last fixes), as shipped, three runs each by turns, medians, 2026-12-26, memory at DDR5-4800: first word of a chat turn that adds ~5K tokens, a new 5K prompt, a new 14.5K code prompt; then tok/s in a chat with small turns, and 384-token replies to 5K and 14.5K code | 2.92 / 2.97 s, 2.53 / 2.91, 5.06 / 5.45; 83.7 / 95.6, 76.8 / 92.5, 92.9 / 104.6 | measured, [run record](reports/runs/2026-12-26-serve.csv) | before the fix for reading, see the next row |
| v1.1.3 and the 1.2 code (8f51cc25), as shipped, five runs each by turns, medians, 2026-12-27, memory at DDR5-4800: first word of a chat turn that adds ~5K tokens, a new 5K prompt, a new 14.5K code prompt, and the last two again with another ending; then tok/s in a chat with small turns, and 384-token replies to 5K and 14.5K code | 2.86 / 2.76 s, 2.44 / 2.35, 4.78 / 5.03, 0.97 / 0.96, 1.01 / 1.00; 77.1 / 91.5, 87.6 / 86.1, 95.3 / 108.8 | measured, [run record](reports/runs/2026-12-27-serve.csv) | the README's table; a new 14.5K prompt is still read 5 % slower than by 1.1.3 |
| Work with `zinc`, 24 December 2026, 48 minutes, the DSpine2 drafter: 192 replies, 151K tokens over the time they took; with under 20K tokens of context; at 85K and 94K | 77.3; 92.1; 64.8, 64.6 | measured, [run record](reports/runs/2026-12-24-agent.csv) | the README's session; a build between 1.1.3 and `dev`, other programs running |
| The same runs, first word: new 5K / 14.5K / 17.6K prompt; a chat turn adding ~5K tokens | 2.14 / 4.50 / 5.89 s; 2.46 s (1.1.2: 2.28 / 4.84 / 7.35; 3.06) | measured, run record not in the repo | the 140-token replies after those ~5K turns took longer: 2.04 s against 1.87 |
| 7800X3D + 4070 Ti Super, 400-token replies on a warm `zn serve`, medians of three fresh servers, 2026-12-29: chat / code / a file of 38 lines written again with two changes, temperature 1 (top_k 20, top_p 0.95) | 145 / 185 / 448 (runs: 128-161 / 175-220 / 433-500) | measured, run record not in the repo | 950eaaf6, 4-bit trellis experts (GPTQ), DSpine2 drafting, thinking off, desktop running, `ZINC_XCACHE_FILLS=16 ZINC_XCACHE_EMPTY_FILLS=32` |
| The same at temperature 0 | 160 / 217 / 437 (143-167 / 191-219 / 399-462) | measured, run record not in the repo | same runs |
| The same machine, 250-token replies after a new prompt of 5.3K / 15K / 59K / 129K tokens, temperature 1 | 161 / 165 / 146 / 129 (140-182 / 164-166 / 144-175 / 122-135) | measured, run record not in the repo | same runs |

Reproduce: `just perf` (runs `zn bench model`: decode after a short and an 8K prompt, 3 repeats, median and spread, machine facts; INVALID and exit 2 when the box is too loaded). Add `--mtp FILE` or `--spec N` for rounds, `--long 32768` for a longer prompt.

## Prefill (tok/s)

| Row | Value | State | Source |
|---|---|---|---|
| 8,029 tokens, before rounds 2-3 | 242-254 | measured | 615ca4d6, `docs/22` |
| 8K, night of 2026-12-08/09 (RTX 3070 Ti + Ryzen 9700X) | ~2,600 | measured, no run record kept | `docs/07` line 5 (the README quoted this until 2026-12-21). The commit is not named |
| 8,192 tokens, v1.1.1, median of 3, two rounds, 2026-12-16 | 3,444 / 3,513 | measured, run record not in the repo | `zn bench model` (the README's ~3,500 until 2026-12-21; repeats, not a new prompt). v1.0.0 the same night: 2,429 / 2,386 |
| 8,192 tokens never read before, 403d42ed and 1d06bff4, 2026-12-21, first pass of seven runs, the PLE table (q8g32) out of the page cache, the SSD's link at PCIe Gen1 | 2,070-2,496, median 2,212 | measured, run record not in the repo | `zn bench model`, repeat 1 of 3. Repeats 2 and 3, rows in RAM: 2,600-3,460. An eighth run is left out: 176, the machine's load jumped to 23 |
| New prompts on a warm `zn serve`, time to the first word, two runs a side, 2026-12-22: 3.2K / 5.0K / 14.5K / 17.6K tokens | 1.8, 2.0 / 2.2, 2.3 / 5.4, 5.6 / 7.7, 7.8 s (a slice ended at every restart point, `ZINC_PF_MARKS=0`: 3.0, 3.0 / 3.8, 3.9 / 8.6, 8.8 / 10.6, 10.9) | measured, run record not in the repo | 5ac238fd, `--ctx 32768`, the MTP head drafting, the PLE table out of the page cache before each run |
| The same with the next slice's PLE rows read ahead, chunk buffers kept between slices and the last restart point inside its chunk, 2026-12-22 | 3.2K: 1.2, 1.2 s (before 1.8, 1.8); 5.0K: 2.1, 2.3 (2.2, 2.3); 8.1K: 2.8, 2.9 (3.6, 3.8) | measured, run record not in the repo | 0db1ed7d against f5658380, two runs a side |
| The same two builds at 14.5K / 17.6K on a busy SSD (trims all through, reads 1-5 ms), three runs a side, by turns | 4.2, 7.6, 5.3 / 6.1, 10.5, 7.7 s (before 6.4, 7.1, 7.8 / 12.6, 12.9, 12.2) | measured, run record not in the repo | an earlier pair was dropped: one new run waited 38 s for the disk (46 s to the first word), as did steps neither build changes |
| The 14.5K and 17.6K prompts asked again with a line added at the end, time to the first word | 1.2-1.3 / 0.8-0.9 s, 12,288 / 16,384 tokens reused | measured, run record not in the repo | the same four runs; 4.2-4.5 / 5.5 s with 6,144 reused before points past ~6.5K tokens were kept (two runs, the same night) |
| 6,000 random 4 KiB direct reads of the PLE table, by reads in flight (32 / 128 / 256), ~835 batches each by turns over 25 minutes, SSD at PCIe Gen1, 2026-12-22 | while the SSD trims: mean 453 / 192 / 130 ms, slowest 1% 3.7 / 1.2 / 0.6 s; no trims: median 39 / 32 / 32 ms | measured, run record not in the repo | btrfs with `discard=async`; prefill reads its rows at up to 256 since (32 with `--ram` or `--lite`: 256 threads raise zn's peak memory by ~300 MB while they read) |
| A new 17.6K prose prompt / the 14.5K code prompt asked again, with and without the RAM governor cutting the PLE row cache at 7-8 GB free (its old rule), two runs a side, by turns, 2026-12-22 | 6.0, 5.5 / 0.92, 0.98 s (old rule: 7.1, 5.9 / 1.25, 1.23) | measured, run record not in the repo | its rule: `26-scheduler-design.md` §5.1 |
| The same, rows read from a zstd-compressed btrfs checkpoint (no table extracted) | 380-402 | measured | two runs. The `v1.1.1` row above is a median of 3 and hides its first pass |
| 42K / 80K / 162K / 325K tokens, one run each, 580739aa, 2026-12-09 | 2,009 / 1,915 / 1,465 / 747 | measured, run record not in the repo | `zn gen` |
| 8K after round 2 (tensor-core int8 GEMM, chunk-parallel GDN, tiled indexer, streamed experts) | TBD (measuring) | | `docs/22` M1, `docs/33` |
| 8K after round 3 (m16n8k32 GEMM, GPU selection, tensor-core attend, GPU routing) | TBD (measuring) | | `docs/33` |
| 7800X3D + 4070 Ti Super, new prompts of 5.3K / 15K / 59K / 129K tokens (this repository's docs) on a warm `zn serve`, medians of three fresh servers, 2026-12-29 | 3,189 / 4,441 / 4,720 / 4,490; first word after 1.7 / 3.4 / 12.5 / 28.7 s | measured, run record not in the repo | 950eaaf6, prompt tokens over the time to the first word; settings as in the decode row |
| 32K, 128K on v1.1.1 | TBD (measuring) | | |
| Round 3 projection, 8K, 3070 Ti, 2048 chunks | ~3,100 | modelled, from parts; do not quote | cd1859fa, `docs/33` |
| Round 3 projection, 8K, 4070 Ti Super, 4096 chunks | ~4,500-5,500 | modelled | cd1859fa, `docs/33` |
| One layer at 2048 tokens (GDN GEMMs 3.4-3.8 ms, routing 0.12-0.19 ms, ...) | see `docs/33` | bench (random weights, 3070 Ti) | `docs/33` |

Reproduce: `just perf --long 8192`, `just perf --long 32768` (history record). Split inside a chunk: `ZINC_TTFT_PROF=1 zn gen --model M --prompt-file P --max-tokens 1`. Parts without a model: `zn bench prefill`, `zn bench experts --prefill-gpu`.

## Quality: KL against the BF16 model

`zn kld` on 511 positions of `docs/04`, same text each row; KL in nats, lower is better. Gate target: mean KL under 0.050 (hard fail), aim 0.040.

| Experts | KL | top-1 | ppl (ref 6.340) | State | Source |
|---|---|---|---|---|---|
| Bitplane 3/4-bit, imatrix scales, CPU attention | 0.1019 | 86.9% | 6.374 | measured | `docs/22` |
| Same, GPU attention | 0.1037 | 86.3% | 6.375 | measured | `docs/22` |
| ZIR package, q8 PLE | 0.108 | 86.5% | 6.399 | measured | `docs/22` (first ZIR package) |
| All 4-bit experts (15.47 GiB) | 0.0586 | 87.9% | 6.454 | measured | 8af0bbf6 |
| GPTQ | 0.0794 | 86.1% | 6.272 | measured | 4c186c68 |
| GPTQ + Hadamard rotation (default experts here) | 0.0675 | 89.0% | 6.387 | measured | ecf798a9 |
| GPTQ + rotation, PLE as q8g32 with hot rows | 0.06425 (BF16 PLE: 0.06512) | | | reported by the owner; no run record in the repo | pending a `zn kld` rerun to cite |
| Trunk int8 vs true bf16 (prose, 512 tokens) | 0.0291 all int8; 0.0015 with hyper+GDN bf16 | | | measured | `docs/22` |
| K/V format, KL after 32,768 tokens (code / prose, 1,023 positions each): BF16, int8, NVFP4 | 0.0111 / 0.0185, 0.0109 / 0.0190, 0.0195 / 0.0284 | | | measured 2026-12-23 | `docs/35`; the reference is the exact-table bf16-trunk run, so BF16 is not 0 |
| Per-layer mixed precision (`zn compile`) | TBD (measuring). Not yet run on the real model | | | | |
| Trellis / LUT formats (`docs/30`) | TBD (measuring). Synthetic only | | | | |

`zn gate` on v1.1.1, 511 positions a set against the BF16 model, 2026-12-16 (run record not in the repo): code 0.0329, math 0.0186, prose 0.1229, all three 0.0581. The gate fails on prose. These are the README's quality numbers; the table's 1.1.3 has not been through the gate. No first-token time exists for v1.1.1; `zn bench --share` on 7820958b (2026-12-10) gave 1.296 s for a 512-token prompt.

Quality gate (`zn gate`, 512 tokens a set, bitplane experts, first real run, exit 3, `docs/22`, 75e3445d): code KL 0.063, math 0.041, prose 0.222, tools 1.10 (the tools KL is not a usable number: its reference had perplexity 1885, which `docs/04` calls a stale file and `docs/22` ties to chat-format tokens, unconfirmed. The same run also started later sets from the previous set's device state, fixed in 75e3445d; prose read 0.95 before the fix and 0.222 after, `docs/22`). Not rerun on the GPTQ + rotation experts: TBD (measuring).

Reproduce:

    just kld-ref                    # BF16 reference logits, once (~/.zinc/ref.logits)
    just kld                        # zn kld --model M --experts F --ref ref.logits
    just gate-refs && just gate     # the four-set gate; exit 3 on a hard fail

## Task quality (`zn eval`)

Run once on the real model, the quick public suite (`zn eval --suite quick`, `docs/40`; build v1.1.1-373, 22 December 2026, the original Qwen4-35B-A3B with compressed experts, thinking off, 102 items, 5 minutes): GSM8K 30 of 30, HumanEval+ 19 of 20, LiveCodeBench 6 of 10 (two answers cut at the token limit), BFCL simple 8 of 10, multiple 9 of 10, parallel 5 of 10, RULER at 4K and 16K 12 of 12. So few items show a broken model and no more. The record does not name the experts file, and the original weights did not run beside it. The full suites and the rows below have not run.

| Category | Score | State |
|---|---|---|
| Coding (55 HumanEval + 13 original) | TBD (measuring) | |
| Tool calls (22 scenarios) | TBD (measuring) | |
| Long-context recall, 8K / 32K | TBD (measuring) | |
| Long-context recall, 128K (`--long`) and 1M needle (`dev_tools/load_tests/needle.py`) | TBD (measuring). Tools exist; no real-model run | |
| Math (100 GSM8K + 16 harder) | TBD (measuring) | |

Reproduce: `just eval` (full, ~1 h; `just eval --quick` ~5-10 min) against a running `zn serve`, or `zn eval --local DIR`. Records go to `~/.zinc/evals/history.jsonl`, 95% intervals included. Needle: `just needle 40000 0.5`.

## Other

| Row | Value | State | Source |
|---|---|---|---|
| Expert kernels | 176-189 GMAC/s a core in L2 | measured | `docs/22` |
| Expert reads at 8 threads | 51-64 GB/s, DRAM-bound | bench | `docs/30` |
| Speculative round, 9 rows vs a plain step (4 layers) | 9.6 vs 2.5 ms | bench (random weights) | 0320c79e; `zn bench round` |
| MTP acceptance (`zn mtp-accept`, 400 tokens) | prose 49.5%, code 81.2% at depth 1 | measured | 47a2bbfb, `docs/22` |
| `zinc` itself when it opens, without server and model (resident memory; 25 December 2026, v1.1.3-547, twice) | 9.1, 9.2 MB | measured | 0.9 MB of it its own data, the rest pages of the program |
| Apple Silicon (M4, Metal, NEON) | TBD. Tests, NEON kernels and `zn metal-check` ran on an M4 on 2026-12-08; no decode speed or KL was measured (`docs/32` §7) | | |

## Adding a run

1. Quiet box (`zn bench model` marks a loaded one INVALID; do not edit that out).
2. Run the command in the section; keep the history line.
3. Fill the cell with the value, the commit (`git rev-parse --short HEAD`), the date, the machine fields above, and change State to measured.

## Running them

- `zn bench model` (`just perf`) measures speed and quality on your machine (history, KL, load/RAM/VRAM validity). It is for comparing builds. The README's speeds are from `zn serve` ([the runs](reports/runs/README.md)), its quality numbers from `zn gate`.
- To share numbers other people can compare, run:

```sh
zn bench --share
```

It runs a short, fixed, deterministic suite on the installed model (built-in frozen prompts, greedy decoding, temperature 0, no thinking): prefill at 512 and 4,096 tokens, 256-token single-stream decode with `--spec 0` and with the default speculation, and first-token latency — median of 3 runs each — and prints ONE Markdown table (GPU/VRAM/driver, CPU/cores/ISA level, RAM, OS, zn version, model and expert format, expert-cache placement) to stdout; progress goes to stderr. It finishes in a few minutes on an 8 GB card (`--model`, `--experts`, `--gpu`, `--threads`, `--spec`, `--mtp` and `--dry` are accepted). Paste the table into an issue or PR.
