# Zinc overnight audit

Base commit: 48c24d7 (main + owner's 19 Dec work). Branch: claude/brave-cannon-fsv8x7.
Read-only audit. Nothing under src/, tools/, ui/ or docs/ was changed.

Status: IN PROGRESS. Findings are appended as each area is read.

## Method

- Docs first (decisions, then status), then code by area: build, CLI, server, engine, GPU kernels, CPU kernels, quant, tokenizer, ZIR/pack, tools, UI, install/CI.
- Each finding: severity /10, confidence /10, type, one-line summary, file:line, explanation.
- "Verified" means I re-read the code path end to end or ran it. Everything else says "suspected".
- GPU kernels cannot run here (no GPU). They are reviewed by reading only.

## Findings

### A. Build, CPU dispatch, kernels (CPU)

#### A1. CPU kernel choice is fixed at compile time, not "picked at run time" as the header says
- Severity 6/10, Confidence 9/10, type: design / portability / misleading comment
- `src/cpu/kern.zig:1-4`, `src/cpu/kern.zig:69-75`, `src/quant/bp3.zig:34-47`
- The header says the kernels are "picked once at run time". Every gate (`gemm_ok`, `zen5`, `avx2_ok`, `tcq3_ok`, `gemvBest`) reads `builtin.cpu.features`, i.e. the `-Dcpu` the binary was compiled for. Nothing reads CPUID. Consequences: (1) the release has to ship two x86 binaries (`-v3`, `-avx512`) per OS and the installer has to guess right; (2) an `-avx512` binary on a CPU without AVX-512 dies with SIGILL anywhere, not just in the kernels, because Zig is free to emit AVX-512 in all code; (3) the `-v3` binary never uses AVX-512 even when the CPU has it. Why not one binary with per-file target flags for the kernel objects and a CPUID dispatch (what llama.cpp's `GGML_CPU_ALL_VARIANTS` and most BLAS libraries do)? The kernels are already isolated C/asm files behind a function-pointer table, so this is mostly a build.zig change. At minimum fix the comment.

#### A2. `asm_table` is the same as `table`; the "not the default until measured" comment is false
- Severity 3/10, Confidence 9/10, type: dead code / misleading comment
- `src/cpu/kern.zig:113-142`, `src/cpu/kern.zig:177`, `src/quant/bp3.zig:34-47`
- `table` already uses the Zen 5 asm whenever `zen5` is true: `.q4 = if (zen5) zinc_gemv_q4_zen5`, `.mm_bp2/.mm_bp3/.mm_q4 = if (zen5) ..._zen5`, and `.bp3 = bp3Best` -> `gemvBest`, which calls `quarry_gemv_bp3_zen5_asm` on any AVX-512 VBMI build. So the asm is the default on the release `-avx512` binary, and `asm_table` differs from `table` only in its `isa` tag. Line 177 ("not the default until measured on the real model") is wrong. Either the asm is trusted (delete `asm_table` and the comment) or it is not (take it out of `table`). Also `gemvBest` checks a different feature set (no `avx512vl`, no `bmi2`) than `zen5` does: two gates for the same asm.

#### A3. The AVX2 branch of `gemv_bp3_avx512.c` is a near-scalar kernel exported under an AVX-512 name
- Severity 3/10, Confidence 8/10, type: naming / dead code / performance trap
- `src/cpu/gemv_bp3_avx512.c:86-125`
- On a non-AVX-512 build `quarry_gemv_bp3_avx512` is a per-row, per-bit scalar unpack (lines 104-113) with one 8-byte `maddubs` per step. The real AVX2 kernel is `quarry_gemv_bp3_avx2` in `gemv_avx2.c`. The only way to reach this branch is `ZINC_ISA=x86` on a v3 build, or `gemvBest`'s else branch. It is a second, slower AVX2 implementation that nothing measures and that silently runs if dispatch ever falls through. Delete it (fall to the oracle like the `#else`) or make it call the real AVX2 kernel.

#### A4. Two naming prefixes for one project: `quarry_*` and `zinc_*`
- Severity 2/10, Confidence 10/10, type: code health
- `src/quant/quant_bp3.h:12-47`, `src/cpu/gemv_bp3_avx512.c:23`, `src/cpu/kern.zig:60`
- BP3 symbols are `quarry_*` (an older project name), everything else is `zinc_*`. `QuarryBp3Matrix`, `quarry_f16_to_f32`, `quarry_fwht_*` are used by Zinc code paths. Grep-ability and ownership suffer; rename once.

#### A5. `catch unreachable` is undefined behaviour in the shipped build mode
- Severity 5/10, Confidence 9/10, type: correctness / robustness
- `src/engine/qch.zig:38`, `src/engine/gpu.zig:1199,1232,1286,1346`, `src/engine/xadapt.zig:228`, `src/engine/xslab.zig:45-54`, `src/engine/spec.zig:581,586,613,639,645`, `src/engine/session.zig:1970-1971,2775-2776`
- Releases are built `--release=fast`. In ReleaseFast `unreachable` is not a panic, it is UB: the optimizer assumes the error path never happens. Several of these sites can fail at run time: `qch.zig:38` is a `page_allocator.alloc` (OOM), `gpu.zig` `insertRegion` is an `ArrayList.insert` (OOM), `xslab` `resize` maps memory. On OOM the process does not crash cleanly, it runs on with garbage. Use `catch @panic("...")` or propagate. Also `session.zig:1970-1971/2775-2776` call `std.testing.expectEqualSlices` inside test helpers in a non-test file; they compile into nothing in production only because the helpers are unused there, but it is the wrong file for them.

#### A6. `Qch.applyRows` maps and unmaps memory on every call for wide heads, and drops batching
- Severity 3/10, Confidence 7/10, type: performance
- `src/engine/qch.zig:31-41`, callers `src/engine/prefill.zig:166`, `src/engine/batch.zig:135`
- When `H + r > 8192` the scratch comes from `std.heap.page_allocator` (an mmap + munmap per call) and the rows are then applied one at a time (`q.apply(1, ...)`), so the batched path loses its batch exactly when the head is widest. A per-thread scratch buffer sized once at load fixes both. (Today H=2048, so this path may be latent; it is a trap for the next model.)

### B. Project-level design decisions

#### B1. The shipped experts fail the project's own hard quality gate, and the gate does not stop anything
- Severity 7/10, Confidence 9/10, type: KL / quality / process
- `README.md` "Speed and quality" table (KL 0.0675), `docs/04-quality-pipeline.md:262` (mean KLD target <= 0.040, hard fail > 0.050), `docs/01-decisions.md` D15 ("A pack that fails the gate is never installed"), D15 *Built* note ("Nothing refuses to install on it")
- D15 is a settled decision that a pack failing the gate never ships. The README's own number (0.0675) is 35% over the hard fail, and docs/09 item 7 records prose 0.099 and math 0.086. The gate exists (`zn gate`, exit 3) but no install, pull or release step runs it. Either the threshold is wrong (then change docs/04 and say why) or the default package should not be offered as the default. Right now the docs promise a guarantee the code does not give. Why ship before the gate passes? If the answer is "it is still useful", D15 should say so instead of claiming the opposite.

#### B2. The default model is an "abliterated" checkpoint
- Severity 6/10, Confidence 10/10, type: design / policy / risk
- `src/config.zig:80`, `src/cli/pull.zig:4`, `install.sh:32`, `docs/01-decisions.md` D3
- `OBLITERATUS/Qwen4-35B-A3B-OBLITERATED` is a third-party edit of Qwen's weights with refusal behaviour removed. It is the default for `zn pull`, `zn setup` and the installer, and it is the KL teacher. Questions the docs never answer: (1) why a third-party edit rather than `Qwen/Qwen4-35B-A3B`, which the project already needs for the MTP head (docs/09 item 3)? (2) who audits that checkpoint (it is pulled by name from a personal HF account with no pinned revision hash in the code I found)? (3) the server exposes this model to every Tailscale peer keyless (access.zig) and to tools that fetch the web: a model with refusals removed plus web tools plus a code sandbox is a different risk profile than the base model. At minimum pin the revision and say in the README which model this is and what was removed.

#### B3. 335 `ZINC_*` environment variables are the real configuration surface
- Severity 6/10, Confidence 9/10, type: design / maintainability / testability
- Count: `grep -rhoE "ZINC_[A-Z0-9_]+" src tools scripts install.sh justfile build.zig | sort -u | wc -l` = 335. About 420 `getenv`-style reads in `src/`.
- Most are experiment switches that stayed after the experiment ("off until measured", e.g. `ZINC_ROUTE_BIAS` `src/engine/moe.zig:79-100`, `ZINC_MIN_EXPERT_W`, `ZINC_BF16_DOWN` `src/engine/moe.zig:45-50`). Each one is a branch in a hot path, an untested combination, and a way for a user's shell to silently change numerics. Nobody can test 2^335 configurations; the test suite tests defaults. docs/16 documents a handful. Proposal: one typed config struct read once at startup, `zn config --dump` to show effective values, experiments behind a single `ZINC_EXPERIMENT=name[,name]` with a registry, and a policy that a switch is deleted (or made a real flag) within N days of the measurement that decided it.

#### B4. 342 mutable globals, many lazily initialised from the environment without synchronisation
- Severity 5/10, Confidence 8/10, type: race condition / design
- Count: `grep -rnE "^(pub )?var |^var " src --include=*.zig | grep -v _test | grep -v std.atomic` = 342; 42 of them are `?bool/?f32/?usize = null` caches.
- Pattern, e.g. `src/engine/moe.zig:45-50` (`bf16_down`), `src/engine/moe.zig:94-100` (`route_bias_env`): `if (x == null) x = getenv(...)`. These are read from pool worker threads, connection threads and the scheduler at once. A plain read/write race on a Zig optional is undefined behaviour (the payload and the tag are two stores; a reader can see the tag set and the payload stale). The values are the same every time, so it "works", but it is UB and TSan would flag every one. Worse are globals that are not constants: `src/engine/kv_room.zig:84` `last_fit` is written by whichever thread last refused a request and read in `src/server/scheduler.zig:1434` and as the fallback in `refusalText` (`kv_room.zig:92`): with two slots, one client can get another request's "at most N tokens fit" number. Fix: read all env once at startup into an immutable struct; make cross-thread state atomic or per-request.

#### B5. The server passes request state through `threadlocal` globals
- Severity 4/10, Confidence 8/10, type: design / latent bug
- `src/server/http.zig:73-87, 280-293, 358, 740-745, 1122, 1419`
- `reply_truncated`, `reply_stop`, `reply_usage`, `created_at`, `reply_id`, `front`, `active_sessions`, `request_tools`, the keep-alive state and `eof_means_gone` are hidden parameters of the formatters. This works only while one request runs start to finish on one OS thread. Any change that moves part of a request to another thread (the scheduler's lanes, an async writer, a pool task) silently reads another request's or a stale value. `active_sessions` is a fixed `[8]` stack where `sessionFor` skips the push past depth 8 but `doneWith` always pops (`http.zig:259-263, 295-301`): at depth 9 the pop clears the wrong session's `cancel`. Pass a per-request context struct instead.

#### B6. `src/engine/` is one flat directory of 243 files and ~85k lines with cryptic names
- Severity 4/10, Confidence 10/10, type: code health / architecture
- `src/engine/` (`xsim_pol.zig`, `xtier3.zig`, `pf_xcache.zig`, `tlsplit.zig`, `bpx.zig`, `xpf_stage.zig`, `gdn_round_bench.zig`, ...)
- Decode, prefill, quantisation research (GPTQ, AWQ, AutoRound, GPTAQ), simulators (`xsim*`), benches, vision and speculative decoding all live side by side. The `x`/`pf_` prefixes are the only structure. A newcomer cannot tell production code from research code from simulators. Suggest `engine/{decode,prefill,experts,attn,spec,vision}`, `quant/research`, `sim/`, and moving `*_bench.zig` out of the engine.

#### B7. 35 MB of generated PTX is committed and nothing checks it matches the CUDA source
- Severity 5/10, Confidence 8/10, type: build / supply chain / reproducibility
- `src/gpu/matvec.ptx` (18 MB), `matvec_sm61.ptx` (14 MB), `matvec_sm80.ptx`, `matvec_sm120.ptx`; regenerated by hand with `zig build ptx` (`build.zig:364-401`), which needs nvcc 13.x and clang++.
- CI has no CUDA toolchain, so a `.cu` change without a PTX rebuild ships stale kernels, and a PTX change without a `.cu` change is invisible in review (nobody reads 18 MB of PTX). I checked the kernel entry names: they agree today (`sm75` has 11 tensor-core entries `sm61` lacks, by `__CUDA_ARCH__` guard), but names agreeing says nothing about bodies. Options: build PTX in CI in an nvcc container and fail if `git diff` is non-empty; or record the source hash in a comment at the top of each PTX file and have `zig build` refuse a mismatch; or compile at first run with NVRTC (the driver API is already used).

#### B8. `docs/01-decisions.md` contradicts the code it governs
- Severity 4/10, Confidence 9/10, type: docs
- `docs/01-decisions.md` D21 ("CUDA is the only backend ... Vulkan/OpenCL/Metal rejected") vs README ("CUDA, Vulkan, HIP and Metal GPU backends") and `src/gpu/vk/*.comp`, `docs/32-apple-silicon.md`, `docs/37-hip.md`. D18 (2.2 GB cache) and D24 (fixed 40 of 256 slots) vs the planner now filling all of VRAM. The header says "Status 2026-12-07"; the project moved a lot since. A decisions log that is wrong is worse than none, because people cite it ("we do not re-litigate"). Each superseded row should say "superseded by ... on date, because ...".

#### B9. Doc numbering collides and dated status notes pile up inside paragraphs
- Severity 2/10, Confidence 10/10, type: docs
- `docs/34-evals.md` + `docs/34-windows.md`, `docs/35-long-context.md` + `docs/35-predictor-lab.md`, `docs/36-inventions.md` + `docs/36-low-ram-and-idle.md`, `docs/37-hip.md` + `docs/37-qch.md`; `docs/09-open-questions.md` items 1-3 (four layers of `*2026-12-0x:*` notes per item, newest first, oldest last, in one paragraph); `NOTES.md` at the repo root is a branch report ("Branch `all-resident`") that says its own items 1, 2, 3 and 5 describe the pre-merge branch.
- Readers cannot tell what is true now. Rewrite each item to its current state and move history to git or a changelog. Delete or move `NOTES.md`.

#### B10. README claims the signed package path; the code comments say it is not published
- Severity 3/10, Confidence 6/10, type: docs / stale comments
- `README.md` ("on the first `zn setup`: the signed model package via `zn pull`"), `src/cli/zir_pull.zig:10-16` ("TODO(owner): set it once the package is published ... until then `zn pull` with no repository and `zn setup` keep to the raw checkpoint"), `src/zir/sign.zig:17-19` ("TODO(owner): put the release public key here ... Until then nothing verifies")
- Both TODOs are stale: `official_repo` is set and a trusted key is present. Either the comments are wrong (delete them) or the README is (the package is not public). I could not reach Hugging Face from here to check which. `sign.zig:21` also records where the private key lives on the build machine; that is not secret, but it does not belong in source.

#### B11. Model package signing has one hard-coded key and no rotation or revocation
- Severity 4/10, Confidence 8/10, type: security / design
- `src/zir/sign.zig:20-23`
- `trusted` is a compiled-in list with one key. If that key leaks, every shipped binary trusts the attacker forever and the only fix is a new binary, which users get through the same channel. Consider: a root key offline that signs short-lived release keys (or a key list signed by the root), an expiry in the signature file, and a revocation list fetched with the manifest.

### C. Install and release

#### C1. Release binaries are checked against a checksum file from the same place, not a signature
- Severity 6/10, Confidence 9/10, type: security / supply chain
- `install.sh:155-175`, `install.ps1` (same design), `.github/workflows/release.yml` "Checksums" step
- `zn-...` and `SHA256SUMS` both come from `$ZINC_RELEASE_URL`. Whoever can replace one can replace the other, so the check catches corruption, not tampering. The project already has Ed25519 signing for model packages (`src/zir/sign.zig`); sign `SHA256SUMS` with it (or use minisign/sigstore) and verify in the installer. The same applies to Zig: `install.sh:237` takes the expected hash from `ziglang.org/download/index.json`, same origin as the tarball; Zig publishes minisign signatures and a public key that could be pinned.

#### C2. The "trap" guard for building from the current directory does not guard anything
- Severity 4/10, Confidence 8/10, type: security
- `install.sh:99-104`, `install.sh:276-280`, `install.sh:216`
- `is_zinc_checkout` decides that the current directory is a Zinc checkout if its `build.zig.zon` says `.name = .zinc`. The comment says "Any other build.zig (another project, a trap) is not built". A trap can name itself `.zinc`. Running the documented `curl ... | bash` from inside any cloned repository that does so runs that repository's `build.zig` and `scripts/get-ui.sh` (and whatever `bun install` pulls). Only build from cwd when the user asked for it (`ZINC_FROM_SOURCE=1` or `--here`), never by sniffing.

#### C3. `curl | bash` script is not wrapped in a function
- Severity 2/10, Confidence 8/10, type: robustness
- `install.sh:274-331`
- Top-level statements run as the bytes arrive. A connection cut mid-download runs a prefix of the script (e.g. it can stop after the `rm -f "$ZINC_BIN_DIR/q4z"`). Standard fix: put everything in `main() { ... }` and call `main "$@"` on the last line.

#### C4. The legacy `zinc` symlink is recreated on every install although it "goes away next release"
- Severity 1/10, Confidence 9/10, type: stale code
- `install.sh:284-299`
- Each run (re)creates `~/.local/bin/zinc -> zn` and prints "it goes away next release". Nothing ever removes it. Same for the `~/.q4z` data-dir fallback (`install.sh:22`). Pick a release and delete both.

#### C5. The model repository name is duplicated in three places
- Severity 1/10, Confidence 10/10, type: code health
- `src/config.zig:80`, `src/cli/pull.zig:4`, `install.sh:32`
- Three copies of `OBLITERATUS/Qwen4-35B-A3B-OBLITERATED`. `pull.zig` should use `config.repo_id`; the installer can ask `zn` once it is installed.

