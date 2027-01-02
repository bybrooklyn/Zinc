# Measured dead ends

Ideas that were built and measured on this machine (Ryzen 9700X, RTX 3070 Ti 8 GB, 30 GB RAM)
and did not pay. Recorded so they are not tried again blind.

**Lookup update:** Indexed prompt lookup at depth 8 later measured about 10% higher throughput on a code rewrite and no change on an essay. It is now the default for `gen` and `serve`. Use `--spec 0` to disable it. The table records the earlier runs.

| Idea | Result | Why |
|---|---|---|
| Speculative decoding with prompt-lookup drafts (`--spec N`) | 10.8 -> 6.1 tok/s on an edit-this-code request, 62% of drafts accepted | Verifying k tokens reads about k tokens' worth of experts on the CPU, and each round copies the recurrent state. Needs a much cheaper verify (experts on the GPU) first. |
| int8 activations with AVX-512 VNNI for the expert matvec | 117 -> 124 us (3-bit 1024x2048, one thread) | The kernel is bound by unpacking the packed codes, not by the multiplies. Reverted. |
| `MADV_POPULATE_READ` on the experts file at load | 37 -> 33 ms/token in experts (noise); 10 s or more at startup, and under memory pressure it pushed the desktop into swap | Removed. |
| 4x4 register tiling in the batched expert multiply | 54 -> 54 GMAC/s | Row decode, not the FMAs, was the cost; a vectorized decode gave 1.7-3.2x instead. |
| Dynamic top-k: skip routed experts whose weight is below a threshold (the switch is removed) | 0.06: 1.5% skipped, KL 0.102 -> 0.111; 0.10: 25% skipped, KL 0.244, same top token 77.5% | The router spreads its weight too evenly: any threshold that saves real bytes costs too much. Kept as an option, off. |
| `MADV_WILLNEED` on each routed expert's bytes before it runs (bitplane file) | MoE 4.3 -> 5.1 s and 7.9 -> 13.1 s for 120 tokens under memory pressure | Read-ahead pushes other hot expert pages out of the page cache. Removed. |
| 2 or 4 rows a warp in the int8 x int8 matvec (x loaded once for all rows) | `zn bench gpu`, cold weights: 8192x2048 35-39 us and 2048x4096 20-23 us either way; 4 rows slows 1024x2048 7 -> 10.5 us | The kernel already reads 430-500 GB/s; the small shapes are bound by launch and ramp. Reverted. |
| Warp kernel instead of the block kernel for 512x2048 (int8) | 5.2 us both, cold | The 15.6 us the event profiler showed was its own launch latency. |
| Detecting a client's clean TCP close while its request waits (`POLLRDHUP`) | Also fired for clients that half-close after sending; one such client broke | Queued requests see a reset, streams notice on their next write (`22`, API-03). Dropped. |
| 2-bit or mixed 2/3-bit experts | KL 0.394 / 0.312 nats, 71-74% same top token | Too lossy; calibrated 3-bit gate_up is the floor (g64: 0.110; bitplane BP3 + Q4 down: 0.108). |
| Faster CPU expert decode (2026-12-07): THP vs 4 KB pages, software prefetch, NT loads, pinning, 1/2/4 parts, 16 threads | Read pattern of a layer (8 cold 1.36 MB chunks, 8 threads): median 53-55, best 62-64 GB/s; 1 thread already 50; THP, prefetch, NT within 1 GB/s. `zn bench experts` kernel = its read line (54-56 GB/s best), 16 threads 2x slower | Bound by the single CCD's fabric link (~64 GB/s), not DRAM, pages or the kernel: ~7.8 ms of experts a token is the floor without fewer bytes (VRAM cache) or overlap (prefetch.zig). X3D L3 (96 MB) turns over every ~9 layers, so nothing survives to the next token. |

VRAM expert cache (`xcache.zig`, built 2026-12-06): what VRAM is left after the int8 trunk
holds 3-4 experts a layer, which serve 14-22% of expert uses (KL 0.108 vs 0.102). No speedup
shows above the page-fault noise of a loaded desktop. It turns on by itself when VRAM is free
(`ZINC_XCACHE_MB` sets the size, 0 turns it off); with the desktop's 2.7 GB freed it would hold
~15 a layer, about half the expert work.

## Dropped or parked features (archive)

Nothing is thrown away. What was built stands on a branch `archive/NAME`; its last commit says why it
is not in. Look at one with `git fetch origin archive/NAME && git log -5 FETCH_HEAD`. "Replay" means
worked out from recorded runs, not timed on the model.

| Feature | What was found | Where |
|---|---|---|
| A Mac prompt's attention on the GPU (`ZINC_METAL_PFATTN`, `ZINC_METAL_PFGDN`) | `k_pf_attend` alone: 57 GMAC/s on a base M4 (computed from 301 ms), under the processor; a `simd_sum` over 32 lanes per head per key. The end-to-end arms were not run | `archive/mac-gpu-attn` |
| Move or copy lines by naming them (`ZINC_MOVE`) | replay, 253 runs: 0.4 to 1.2 % of the time, bar 2 %; about 120 more tokens in each chat. Parked: one test on splitting a large file is owed | `archive/move-tool` |
| Read experts ahead into the L3 cache | built with a bench, not decided: still one arm of the next speed run | `archive/l3-ahead` |
| Work on the round's time: replays, `bench step repeat`, fill patterns | the useful parts are in; the rest is measuring | `archive/pcspeed` |
| Reference windows read in the ways `serve` may read them (`ZINC_KLD_FEED`) | a measuring tool, not for users | `archive/kld-feed`, `archive/speed-kl` |
| Fill the expert cache between requests | finished, never landed | `archive/warmstart` |
| The drafter gets its memory later | finished, never landed | `archive/late-draft` |
| Short prompts on a way of their own | finished, never landed | `archive/short-turn` |
| Place experts on the card by the drafts' next tokens | replay: +1.4 % at best, and the replay is kind. In the first pack of small gains, to be measured together | idea only |
| Refill the card's experts after a long prompt | replay: saves 45 to 60 ms a reply, costs 49 ms | idea only |
| Draft a tool call from the command in the thinking | replay: 0.4 %; the call leaves the thinking's wording after about 6 tokens | idea only |
| Coarse and fine experts by the router's rank | worked out: 67 to 84 % of today's bytes, bar 50 %; does not fit a 16 GB Mac | idea only |
| Let the whole Mac wire 58 % of its memory, not 48 (M4, 16 GB) | with 11 GB free 19.8 against 20.3 tok/s, two turns each; +5 to 9 % only on a Mac with everything closed. A turn swapped out 50 MB | `archive/mac-wired` |
| Keep what DSpine2's cost fit learned between starts (`ZINC_SPEC_KEEP`) | RTX 3070 Ti, 8 tasks, two turns: the same speed as `ZINC_SPEC_FIT` alone (0.994 without the long prompt, whose one slow run, 54 beside 116 tok/s, is likely a stall, not proven) | `archive/spec-keep` |
| Rounds of up to 16 rows for copied text on a Mac's GPU (`ZINC_COPY_ROWS`) | M4 16 GB, a file rewrite, two turns: 4 rows 35.0 and 35.4 tok/s, 8 rows 31.1 and 34.0, 16 rows 33.3 and 34.1; rounds 186, 103, 65. About 28 ms a row, nearly no fixed part to share | `archive/copy-rows` |
| Read experts that several rows use only once (Mac) | 0.7 ms of a round of about 100 ms | idea only |
| DSpine2 as the drafter on a Mac | estimate: 26 against 28.6 tok/s for the small head | idea only |
| DSpine2 on the Mac's Neural Engine (also the small draft head there) | worked out, not run: a pass reads 763 to 948 MB of int8 weights, about 25 ms at the measured 40 GB/s: -7 to +7 % against the small head, bar +10 %. Would need a pass under 11 ms at 3 drafts. It cannot run beside the round it drafts for | idea only |
| Run the last test ahead in a copy of the project after an edit | 188 benchmark runs, 799 commands: the next command was the last test again 78 times, 16.5 s in all (median 116 ms, longest 624 ms). Small test suites; count again on a project with slow tests | idea only |
| Run a read-only call while its arguments are still written | the same runs: 491 `read_file` 0.2 s in all, 107 `search` 0.0 s; after the last argument only the closing tags are still to be written | idea only |
| Read the next layer's experts early while writing (Mac, `ZINC_PEEK`: the next router on this layer's input) | M4 16 GB, two answers of 320 tokens an arm, 28 December: 4 guesses a row +0.5 and -6.1 % against the neighbouring off arms, 8 about -10 %, bar +4 %. At 4: 36,000 guessed, 62 % used, nearly all in memory when their layer came, yet the wait for missing experts stayed about 15 s: much of it is not the drive (guess) | `archive/mac-peek` |
| A prompt's trunk matrices on the Neural Engine through Core ML (M4, `ZINC_ANE=1`) | beside the matrix unit, without its least exact size (2048x4096): 100 and 94 tok/s against 96 and 84, the runs overlap. With all sizes and each row scaled: KL to the BF16 original +0.0010 over 7 windows (processor 0.0945), bar +0.0005. Both computed in fp16. Stays off | `archive/ane-trunk` |
| The experts' 4-bit product of a prompt on Apple's SME2 matrix unit (M4) | all 10 threads 1.00x of today with one or two on the unit, 32 rows, 690 G multiply-adds a second both ways; one thread 1.9x to 2.0x; same bits. Memory is the limit. Bar 1.5x | `archive/sme-experts` |
| DBlaze-V4 as the drafter, plain and tuned for tool work (both DFlash2) | RTX 3070 Ti, `zn gen`, greedy, six prompts: 104.1 and 104.9 tok/s pooled against DSpine2's 114.1 (0.91 and 0.92; worst prompt 0.77 and 0.78), MTP 107.7. Slowest against it on agent and tool turns (0.77 to 0.85), ahead only on prose (1.14) | measured, no code |
| "Plan in a few words, take the first way" in the instructions | one task fell to 1 of 3; no text that shortens thinking comes back | removed |
| A rule for bulk edits by `sed` in the instructions | no gain in 6 of 6 runs | removed |
| Early designs no program reached: `gpu/kernels.zig` with its five PTX files, `sched/router.zig`, `sched/expert_cache.zig`, `trace/trace.zig` (`.qtrace`), `kv/store.zig` (content-addressed prefix store) | the engine has its own router, expert cache and prefix cache; only their own tests ran these | `archive/unused-modules` |
