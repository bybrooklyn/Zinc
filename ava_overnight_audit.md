# Zinc overnight audit

Base commit: 48c24d7 (main + owner's 19 Dec work). Branch: claude/brave-cannon-fsv8x7.
Read-only audit. Nothing under src/, tools/, ui/ or docs/ was changed.

Status: complete for this pass (see "Coverage" at the end for what was not read line by line).

Checks run here (x86_64 Linux, no GPU, Zig 0.17.1):
- `zig fmt --check src build.zig tools/uipack.zig tools/test_runner`: pass.
- `zig build check -Dcpu=x86_64_v4+avx512vnni+gfni`: pass (2m40s).
- `zig build test-all -Dcpu=x86_64_v3 --release=fast --summary all --test-timeout 10m` in a minimal environment: **15/15 steps, 1997/2378 passed, 381 skipped, 0 failed** (18 min). In my normal 12 KiB shell environment the same command gives 95 failed and 19 crashed: that is a test-runner bug, E6, not the engine.
- GPU tiers skip here (no device), as they do in CI (E2).

## Verdict

The engineering inside the hot paths is careful: the access-control layer, the SSRF checks, the sandbox, the content-addressed package format and the sampler are better than most projects of this size, and the full test tier passes (in a normal-sized environment). The problems are around it:

1. **What ships is not what is tested or claimed.** Releases are ReleaseFast with no runtime safety anywhere, including the parsers of web pages, PDFs and HTTP (J1); CI tests also run ReleaseFast, so fuzzing and bounds tests cannot see memory errors (J2); nothing that touches a GPU runs in CI (E2); tests run a different configuration from production (E1); the README's speed numbers are ~1.7x and ~10x the project's own measured figures (G1); the shipped experts fail the project's own quality gate (B1); macOS ships unrun (G3).
2. **Configuration and state are global.** 335 environment variables (B3), 342 mutable globals with unsynchronised lazy init (B4), thread-local request state in the HTTP layer (B5), spin-only locks and polling loops in the scheduler (K1-K3, K6).
3. **Errors are swallowed in places that change state.** A failed GPU state copy is ignored and decoding continues on stale recurrent state (H1); persistence failures are dropped (H9); `catch unreachable` is UB in the shipped mode (A5).
4. **Docs drift from code.** Decisions log, status lines, comments and claims contradict the code in several places (B8, B9, B10, J3, L1-L4).

## Top 10 (by severity x confidence)

| # | Id | Finding | Sev | Conf |
|---|----|---------|-----|------|
| 1 | J2 | CI tests and fuzz targets run in ReleaseFast: memory errors are invisible to them | 7 | 9 |
| 2 | J1 | Shipped binary is ReleaseFast end to end, parsers of untrusted input included | 7 | 9 |
| 3 | B1 | Shipped experts fail the project's own hard KL gate (0.0675 > 0.050) | 7 | 9 |
| 4 | G1 | README 84-88 tok/s / 2,600 tok/s prefill vs measured ~50 / ~250 | 7 | 8 |
| 5 | B2 | Default model is a third-party abliterated checkpoint, unpinned | 6 | 10 |
| 6 | E2 | No GPU test in CI; releases do not wait for tests | 6 | 9 |
| 7 | E1 | Tests run a different configuration from production | 6 | 9 |
| 8 | C1 | Installer checks a same-origin checksum, not a signature | 6 | 9 |
| 9 | D1 | Conversations and attachments written world-readable | 6 | 8 |
| 10 | F1 | llama.cpp's NonCommercial logo used as Zinc's app logo | 6 | 8 |

Next tier: B3 (env-var sprawl), A1 (false run-time dispatch), G2 (no task eval on the real model), H1 (stale GDN state on a swallowed error), K1 (image requests starve behind decode), I1 (MCP children get the API key), E6 (test runner breaks in large environments), N1 (eval gate blind to <10-point regressions).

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
- `docs/01-decisions.md` D21 ("CUDA is the only backend ... Vulkan/OpenCL/Metal rejected") vs README ("CUDA, Vulkan, HIP and Metal GPU backends") and `src/gpu/vk/*.comp`, `docs/32-apple-silicon.md`, `docs/37-hip.md`; D18 (2.2 GB cache) and D24 (fixed 40 of 256 slots) vs the VRAM planner
- D18 and D24 are contradicted by the planner now filling all of VRAM. The header says "Status 2026-12-07"; the project moved a lot since. A decisions log that is wrong is worse than none, because people cite it ("we do not re-litigate"). Each superseded row should say "superseded by ... on date, because ...".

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

### D. Server, access control, data at rest

#### D1. Chat transcripts and attachments are written world-readable, against the project's own rule
- Severity 6/10, Confidence 8/10, type: security / privacy
- `src/server/conv_store.zig:67,78,185,198` (`createDirPath` and `createFile` with default modes), `src/tools/files.zig:40-48,93,119-135,197-247` (attachments, extracted text, meta), `src/server/capture.zig:91-114`; compare `src/engine/disk_cache.zig:86` and `src/engine/conv_file.zig:109` (explicit `0o600`, "prompts and KV: the owner only") and `src/server/settings_api.zig:85-118` (`privateDir`, 0700)
- The KV cache and conversation KV files are 0600 because they hold prompts. The JSONL transcripts (the same prompts, in plain text) and every uploaded file are created with the process umask: usually 0644 files in 0755 directories. `install.sh:63` creates `~/.zinc` with `mkdir -p` (0755), and `privateDir` deliberately leaves an existing directory's mode alone. On any multi-user machine, or a home directory shared over NFS/SMB, other users can read every conversation and attachment. Fix: one helper that creates every file under the data dir 0600 and every directory 0700, and chmod `~/.zinc` to 0700 at startup.

#### D2. Every local process is fully trusted: keyless loopback can read all conversations and change the system prompt
- Severity 5/10, Confidence 9/10, type: security / design
- `src/server/access.zig:80-90` (loopback passes every route except `PUT /zinc/mcp` and `POST /zinc/admin/restart`), `src/server/http.zig:2221-2246`, `src/server/settings_api.zig:129-160`
- From 127.0.0.1 or any AF_UNIX peer (`access.zig:34`), with no key: `GET /zinc/conversations` (every transcript), `/zinc/files`, `PUT /zinc/settings` (rewrite the system prompt and tools mode that every later chat, including Tailscale peers', runs with), `PUT /zinc/admin` (context, RAM/VRAM, the experts path loaded at next start; only host/tailscale need the key). On a single-user laptop this is fine. On a shared workstation, a dev box with other users, a container with host networking, or any local process that a web page or another tool can steer, it is not. The DNS-rebinding and Origin checks (`hostsOk`, `access.zig:294-315`) are good and stop browsers; they do nothing about other local processes. Recommend: settings/admin/conversation writes need the key always (as MCP already does), and the key is generated at `zn setup` (it already is, per `no_key_body`), so this costs the UI nothing if the UI gets the key from a 0600 file or a cookie.

#### D3. API key check leaks the key length through timing
- Severity 2/10, Confidence 8/10, type: security (minor)
- `src/server/access.zig:318-333`
- `if (val.len != key.len) continue;` returns early for a wrong length before the constant-time compare. Length is a small leak for a random key; fix by hashing both sides (e.g. SHA-256) and comparing the digests in constant time.

#### D4. Thread per connection, one request per connection, 16 MiB per request
- Severity 3/10, Confidence 8/10, type: performance / design
- `src/server/http.zig:2770-2830` (`max_connections = 64`, `loopback_reserve = 16`), `src/server/http.zig:2814-2830` (`max_req_bytes` 16 MiB)
- Every connection is an OS thread with a full Zig default stack, and every connection carries one request then closes (no keep-alive). The chat UI polls `/zinc/stats`, `/health` and conversation streams; each poll is a TCP handshake and a thread spawn. 48 authorised remote connections can hold 48 x 16 MiB = 768 MiB of request buffers plus thread stacks on a machine whose whole design is about squeezing RAM for experts. Why not keep-alive plus an event loop (the code is already on `std.Io`) for everything except the one generating request?

#### D5. `script-src 'unsafe-inline'` in the UI's CSP
- Severity 2/10, Confidence 7/10, type: security hardening
- `src/server/static_ui.zig:8`
- The markdown path is carefully sanitised (`safeHref`, DOMPurify for SVG, remote images turned into links in `resolve-attachment-images.ts`), which is good. But the CSP allows inline scripts, so the CSP adds nothing if one of those layers ever slips. SvelteKit can emit hashes/nonces for its bootstrap script; with that, drop `'unsafe-inline'` from `script-src`.

#### D6. `zn pull --run` builds a shell command and runs it with `system()`, which breaks on Windows
- Severity 4/10, Confidence 7/10, type: bug (Windows) / design
- `src/cli/pull.zig:54-73`, `src/cli/pull_mtp.zig:73-80`
- The command quotes the URL and path in single quotes (`'https://...' -o '...'`). On Windows `system()` runs `cmd.exe`, where single quotes are literal characters, so curl gets a URL that starts with `'` and a file name with quotes in it. The inputs are validated (`isSafeRepo`, `isSafeShardName`), so this is not an injection, but the raw-checkpoint path does not work on the platform the README now advertises. `src/cli/setup.zig:187` already moved to argv without a shell ("as system() did"); do the same here, or use `std.http` as `src/tools/web.zig` does. Also: shards are fetched from `resolve/main` with no revision pin and no hash check (only "the header parses and tensors fit", `pull.zig:76-80`), so a silent bit flip in the middle of a 5 GB shard is never caught; Hugging Face serves the LFS SHA-256 in the `X-Linked-Etag` header.

### E. Tests and CI

#### E1. Tests run a different configuration from production by default
- Severity 6/10, Confidence 9/10, type: testing gap
- `src/engine/devstep.zig:339-342` (`gpu_attn` defaults to true in production, false under `is_test`), `src/engine/state.zig:36-37` (KV codec forced to bf16 in tests), `src/engine/pool.zig:65` (no core pinning in tests), `src/engine/gpu.zig:578` (kernel autotune off in tests), `src/engine/xfreq.zig:19`, `src/engine/trunk_cache.zig:31` (both return null in tests), `src/server/kv_share.zig:153` (wait bookkeeping skipped in tests)
- 43 `is_test` branches in non-test files. Most only silence prints, but the ones above change what runs. The decode path a user gets (GPU attention, autotuned kernels, pinned pool, trunk cache) is not the one the default test run exercises; GPU attention is covered only by tests that opt in. Each such switch should be a parameter the tests set explicitly to the production value in at least one test per path, and the production defaults should be asserted by a test that builds a `Dev` the way `serve` does.

#### E2. Nothing that touches a GPU runs in CI, and releases do not wait for it
- Severity 6/10, Confidence 9/10, type: testing / release process
- `.github/workflows/ci.yml` header ("no GPU: the GPU tests skip"), `docs/TESTING.md` (`just ci` sets `ZINC_REQUIRE_GPU=1` only where `nvidia-smi` sees a GPU, i.e. on the owner's machine), `.github/workflows/release.yml` (builds and publishes on tag with no test job at all)
- The product is a GPU inference engine. The CUDA/Vulkan/HIP/Metal kernels, the device decode step, the expert cache and GPU prefill are verified only when someone runs `just ci` locally on a box with a GPU. A tag push publishes binaries without even running the CPU test tier. Options: a self-hosted GPU runner (the 3070 Ti box) labelled for the GPU tier; make `release.yml` depend on a green `ci.yml` run for the same SHA; at minimum run `zig build test` in the release job before publishing.

#### E3. Windows CI is report-only, so Windows can regress silently while the README advertises it
- Severity 4/10, Confidence 9/10, type: testing / process
- `.github/workflows/ci.yml` `test-windows` (`continue-on-error: true`; step name cites results "on captain/win-port-b20", another branch)
- README offers a one-line Windows install. The Windows job never fails the build. The step's name hard-codes a pass count from another branch, which will go stale. Either make it blocking with a skip list, or stop advertising Windows in the README.

#### E4. A test assertion that cannot fail
- Severity 1/10, Confidence 10/10, type: test quality
- `src/cli/telemetry.zig:1474`
- `try testing.expect(!builtin.is_test or true);` is always true. The rest of that test does check state; delete the line or replace it with what it meant (that `State.active` is false in tests).

#### E5. CI tests the AVX2 build only; the AVX-512/Zen 5 kernels the release defaults to are compiled but not run
- Severity 4/10, Confidence 7/10, type: testing gap
- `.github/workflows/ci.yml` (`zig build check -Dcpu=x86_64_v4+avx512vnni+gfni` compiles; `test-all -Dcpu=x86_64_v3` runs)
- The `-avx512` release binary runs the `x86`/Zen 5 asm tables (A2), which only the developer's machine tests. GitHub's `ubuntu-latest` runners are often AVX-512 capable (Azure Ice Lake / Sapphire Rapids, and AMD Genoa); a job that checks `/proc/cpuinfo` and runs `kern_test`/`zen5_test` with the v4 target when the flags are present would cover them most of the time and skip cleanly otherwise. Note GFNI+VBMI asm is Zen 4/5 and Ice Lake+, so it would run on most of those hosts.

#### E6. The test runner's environment snapshot overflows at 8 KiB and then deletes variables mid-suite
- Severity 5/10, Confidence 9/10, type: test infrastructure bug
- `tools/test_runner/runner.zig:80-84` (`max_env = 512`, `env_buf: [8192]u8`), `:103-116` (`envSnapshot` silently `break`s when the buffer is full), `:157-171` (`restoreEnv` calls `unsetenv` on every variable not in the snapshot, while iterating `environ` by index), `:186-212` (`checkLeaks` marks the test failed)
- Verified by running it. My shell environment is 12,140 bytes (194 variables). `zig build test-all -Dcpu=x86_64_v3 --release=fast` in that environment: **1881/2366 passed, 95 failed, 19 crashed**; the failures are "leaked env NODE_PATH / _JAVA_OPTIONS / ZINC_TEST_TIER ... set by '<test>'" for variables that were there before the test started. The same build under `env -i PATH=... HOME=...`: **1997/2378 passed, 381 skipped, 0 failed, 15/15 steps**. What happens: the snapshot keeps only the first 8 KiB; every variable after the cut looks "leaked" by whatever test runs first; `restoreEnv` then `unsetenv`s them (so later tests run without them, including `ZINC_TEST_TIER`, which changes which tests run); and because `unsetenv` compacts `environ` while the loop walks it by index, every other variable is skipped, so the "leak" trickles across the next few tests (the log shows 4, then 2, then 1 leaked names). `unsetenv`/`setenv` are also not thread-safe against `getenv` in threads a previous test left running (the runner itself warns about thread growth), which is the likely source of the 19 crashes. GitHub runners' environments are usually under 8 KiB, which is why CI is green; a developer with a large shell environment (or a different CI) gets a red suite that is not the code's fault. Fix: size the snapshot dynamically (or fail loudly when it does not fit), and restore by collecting names first, then unsetting.

### F. Chat UI (ui/)

#### F1. The UI shows llama.cpp's logo as Zinc's app logo, outside that logo's licence
- Severity 6/10, Confidence 8/10, type: licensing / trademark
- `ui/apps/chat/src/lib/llama-ui/components/app/misc/Logo.svelte:2` (imports `@ggml-org/llama-brand/logo/svg/icon/icon-light.svg`), used as the sidebar's home/toggle icon in `ui/apps/chat/src/lib/components/app/navigation/SidebarNavigation/SidebarNavigation.svelte:393-396`; `ui/apps/chat/package.json` (`@ggml-org/llama-brand` 0.1.0); `ui/apps/chat/src/lib/llama-ui/assets/fonts/LlamaSans.woff2`, `LlamaMono.woff2`
- I fetched `@ggml-org/llama-brand@0.1.0` from npm. Its logo assets are CC BY-NC 4.0; `BRAND-USAGE.md` adds a permission only "for the purpose of identifying or referring to Llama.app and Llama.cpp", and excludes "any use that implies sponsorship, endorsement, or affiliation". Using the llama mark as the logo of a different product does both. The fonts carry the same mark as glyphs (U+E000-E002) under the logo licence. Zinc has its own mark (`assets/logo/zinc-z.svg`). The project's README licence section lists Wuffs but not this NonCommercial asset; the binary embeds the UI, so every release redistributes it. Swap in `zinc-z.svg`, and either drop the Llama fonts or confirm their icon glyphs are never rendered.

#### F2. Rendering hardening is good; one gap is the CSP (see D5)
- Severity 1/10, Confidence 7/10, type: note
- `ui/apps/chat/src/lib/utils/safe-url.ts`, `.../plugins/rehype/resolve-attachment-images.ts:7-19`, `.../plugins/remark/literal-html.ts`, `ui/apps/chat/src/lib/utils/sanitize-svg.ts`
- Raw HTML from the model stays literal text, links are scheme-filtered, remote images become click-through links (blocking the image-URL exfiltration trick), SVG goes through DOMPurify. I found no XSS path. Recorded so the next audit does not redo it.

### G. Performance and quality claims

#### G1. README headline numbers are not backed by the project's own evidence page
- Severity 7/10, Confidence 8/10, type: performance claims / docs
- `README.md` ("It runs at 84-88 tokens a second", table: prefill 8K "~2,600 tok/s", first token "0.2 s"), `docs/benchmarks.md` (rule: "Rows move to measured only when a run record backs them"; Decode measured 48.6-54.1 tok/s at 615ca4d6, web UI 25-48; Prefill 8K measured 242-254, "~3,100 modelled, from parts; do not quote"; no first-token row), `docs/07-runtime-throughput.md:5` and `docs/09-open-questions.md` "Known unknowns" (84-88, night of 2026-12-08/09, no commit)
- On the same machine the evidence page says ~50 tok/s decode and ~250 tok/s prefill, with provenance. The README says 84-88 and 2,600, with none. One of them is wrong. The README is the page people quote. Rule of thumb that the project already wrote for itself: a number in the README must be a `measured` row in `docs/benchmarks.md` with a commit. Either add those rows with their run records or change the README to the measured figures.

#### G2. No task-quality evaluation has been run on the real model
- Severity 6/10, Confidence 9/10, type: quality / process
- `docs/benchmarks.md` "Task quality (`zn eval`)": "Not run on the real model at all yet" (coding, tool calls, long-context recall, math all TBD)
- The only real-model quality numbers are KL against BF16 (which fails the gate, B1) and one MTP acceptance run. Nothing says the quantised model still solves tasks, follows tool formats, or recalls at long context. `zn eval` exists and the README describes it in detail. Run it once and publish it before adding features; KL is a proxy that can hide task cliffs (the gate's first real run scored the tools set at KL 1.10; `docs/04:57` blames a state bug and `docs/benchmarks.md:74` blames untrained chat-format tokens, two different explanations, and it was never rerun).

#### G3. The macOS binary is offered by the installer but has never run on a Mac
- Severity 5/10, Confidence 9/10, type: release / portability
- `docs/benchmarks.md` "Apple Silicon (M4, Metal, NEON): TBD. Cross-compiled only; never run on a Mac (`docs/32`)"; `install.sh:76`, `.github/workflows/release.yml` (macOS job builds; `install-test` on `macos-latest` only checks `--version` and `doctor` with `ZINC_SKIP_SETUP=1`)
- The Metal backend and the NEON kernels ship untested on hardware. The installer and README present macOS as supported. Either label it experimental in both, or run at least the unit tier on a `macos-14` (Apple Silicon) runner; GitHub provides them.

#### G4. "1M context by default" is not something the reference machine can hold, and was never run
- Severity 5/10, Confidence 8/10, type: claims / design
- `README.md` ("The context window is 1M tokens by default."), `docs/01-decisions.md` D8 (BF16 KV, 20 KiB a token), `docs/09-open-questions.md` item 4 ("1M context has not been attempted"), `docs/benchmarks.md` (32K/128K/1M all TBD), `src/engine/kv_room.zig:75-110` (NVFP4 only past 131072 tokens and only when BF16 would not fit; otherwise refuse)
- At 20 KiB a token, 1M tokens is ~20 GB of KV on a 30 GB box that already holds ~13 GB of experts. In practice requests are refused well before 1M. "Default" here means "the number we put in the config", not "what you get". Say "up to 1M where memory allows; tested to N" and add the long-context rows before quoting the figure.


### H. Sampler and server runtime

#### H1. A failed GDN state land is swallowed; the host trunk then decodes on stale state
- Severity 5/10, Confidence 7/10, type: correctness / error handling
- `src/server/decode.zig:611` (`if (s.bd) |*b| b.landGdn(st) catch {};`), `src/engine/batch_dev.zig:109-120` (`landGdn` does `plePull` and `gpu.get` copies of every layer's GDN `s` and `hist`)
- The comment above says the slotted stream's GDN "lives in VRAM: land it ... so the host trunk runs on current state". If any of those device-to-host copies fails (device lost, OOM in a staging buffer, a backend error), the error is dropped and line 613 runs `decodeBatchStreams` on whatever the host copy held: an old recurrent state. Recurrent state errors do not wash out like a bad KV row; every later token of that stream is conditioned on it. The request then returns fluent but wrong text with a 200. This is exactly the failure that should be loud. `try` it (the function already returns errors) and let `fail` retire the ticket.

#### H2. `Scheduler.fail` drops a detach error too
- Severity 3/10, Confidence 6/10, type: error handling
- `src/server/scheduler.zig:1327` (`if (s.bd) |*b| b.detach(&ss.st) catch {};`)
- On the failure path the slot's device state is detached and errors are ignored, then `ss.forget()` reuses the session. If detach failed half way, the device slot can stay bound to a session that is now reused for the next ticket. At minimum log it; better, mark the batch device slot unusable so the next attach rebuilds it.

#### H3. `penaliseRow` returns a shorter slice than it allocated; callers free the shorter slice
- Severity 2/10, Confidence 8/10, type: memory safety (latent)
- `src/tok/sampler.zig:134` (allocates `c.map.count()` entries), `:144` (`return saved[0..n]`, where ids `>= logits.len` are skipped), freed by length at `:201`, `:441`, `src/server/scheduler.zig:1100`, `src/engine/session.zig:858`
- Zig allocators require `free` with the exact length that was allocated. Whenever a counted id is outside the row (any compact row, a vocab mismatch, a test with a short row), `n < count` and `free(saved)` passes a wrong length: a safety panic in Debug, heap corruption with allocators that use the length (e.g. a FixedBufferAllocator or arena-like allocator would mis-account; `c_allocator` happens to ignore it). Return the full allocation plus `n`, or `realloc`/`shrink` before returning.

#### H4. `session.zig` sample path leaves the logit row penalised and leaks on error
- Severity 2/10, Confidence 8/10, type: error handling
- `src/engine/session.zig:854-858`
- `penaliseRow` mutates the row, then `try sampler.samplePenalised(...)`. If that `try` returns (it allocates; OOM, `EmptyLogits`), `restoreRow` and `free` never run: the session's logits stay penalised and `saved` leaks. The scheduler path (`scheduler.zig:1097-1101`) uses `defer` correctly; this one does not. Use the same `defer`.

#### H5. Mutating a row typed `[]const f32` via `@constCast`
- Severity 3/10, Confidence 5/10, type: design / aliasing
- `src/server/scheduler.zig:1096` and `src/engine/session.zig:853` (`const mut: []f32 = @constCast(row/logits)`)
- The const was there to say "this row is not yours to change". Casting it away works only while the row is a private host buffer. In the scheduler, `row` comes from a batched output (`o.logits` for compact, or a shared batch `r.lg`) — if two tickets ever share a row (MTP verify of the same prefix, or a future batched beam), one ticket's penalties leak into the other's sample for the time between penalise and restore. And if a backend ever maps device memory read-only into the host for rows, this segfaults. Give the sampler a scratch copy of only the touched ids (it already has `applyPenaltyIds`/compact machinery) or make the row type mutable honestly.

#### H6. Default presence penalty 1.5 applied to thinking tokens
- Severity 4/10, Confidence 5/10, type: quality / design
- `src/tok/sampler.zig:9` ("over the tokens generated so far in this reply (thinking included)"), `:31-40` (`modelDefaults`: presence 1.5 unless tools are present)
- Every token the model reasons with ("the", "so", "=", digits) is penalised by 1.5 nats for the rest of the reply, including in the answer after `</think>`. A thinking reply of thousands of tokens has penalised most of the common vocabulary by the time it answers; that pushes the answer toward rarer tokens (synonym drift, odd formatting, broken code identifiers that were "seen" in thinking). Qwen's card gives 1.5 as an option against endless repetition, not as a default for every reply, and it does not say the count should include thinking. At least reset `Counts` at `</think>`; and measure (G2) whether 1.5 helps before making it the default. The tools exception is a sign the authors already saw it break code.

#### H7. `capture.nextIdx` proceeds without the lock when `lock` fails, then unlocks it
- Severity 2/10, Confidence 7/10, type: concurrency
- `src/server/capture.zig:69-70` (`counters_lock.lock(io) catch {}; defer counters_lock.unlock(io);`)
- `std.Io.Mutex.lock` fails only on cancellation, but when it does, this code mutates the shared `counters` map unlocked and then unlocks a mutex it does not hold (which can release another thread's hold). `catch return 0` before the `defer`.

#### H8. Live-stream buffer silently drops bytes on OOM
- Severity 2/10, Confidence 7/10, type: error handling
- `src/server/conv_live.zig:52-56` (`l.buf.appendSlice(gpa, data) catch {};`)
- A reader that attaches late (reload, second tab) gets a reply with a hole in the middle and no marker. Rare, but the fix is one flag: set `l.truncated = true` and have readers fall back to the stored conversation.

#### H9. 568 `catch {}` sites
- Severity 3/10, Confidence 6/10, type: error-handling policy
- `grep -rn "catch {}" src --include=*.zig | wc -l` = 568 (most in tests and best-effort socket writes, which is fine)
- Not all are best-effort. H1, H2, H7 and H8 above are the non-test ones that change state; `src/server/conv_turn.zig:634` (`progress.save`), `:693` (`store.rename`), `:785` (`saveParts`) and `src/server/conv_store.zig:256` (`writeIndex`) drop persistence errors, so a full disk silently loses conversation state while the UI says it was saved. Policy suggestion: `catch {}` only for writes to a socket that may be closed; everything else at least `catch |e| log.warn(...)`. A lint (grep in CI with an allowlist) would hold it.

### I. Packages (ZIR) and MCP

#### I1. Stdio MCP servers inherit Zinc's whole environment, secrets included
- Severity 5/10, Confidence 8/10, type: security / secret handling
- `src/tools/mcp_stdio.zig:23-41` (with `env` set: copies every variable of `libc.environ` then overlays; without: `environ_map = null`, i.e. inherit), secrets read from the environment at `src/cli/serve.zig:193` (`ZINC_API_KEY`), `HF_TOKEN` (pull), `src/cli/*` `secretName` (which shows the project already classifies these as secrets)
- Every stdio MCP server, which is third-party code the user found on the internet, gets `ZINC_API_KEY` (the one credential that guards the API from the tailnet and remote peers) and `HF_TOKEN`. A logging MCP server, a compromised npm package behind `npx some-mcp`, or a server that echoes its environment in an error then hands those out. The code sandbox already does the right thing (`src/tools/sandbox.zig:148`, `--clearenv` at `:350`). MCP servers should get `PATH`, `HOME`, `LANG`, `USER`, `TMPDIR` and their own `env` block, and Zinc's own secrets removed (`secretName` already exists to tell which).

#### I2. MCP server stderr is discarded
- Severity 3/10, Confidence 9/10, type: debuggability
- `src/tools/mcp_stdio.zig:40` (`.stderr = .ignore`)
- The commonest MCP failure is the server dying at start (missing `npx`, wrong Python, missing token). With stderr ignored, Zinc can only report "server died"; the user cannot see why. Keep the last few KiB of stderr in a ring buffer and include it in the error the UI shows. (Ignoring is better than piping without reading, which would deadlock a chatty server, so the fix must read it.)

#### I3. Signed manifests have no freshness, so an old signed package can be replayed
- Severity 3/10, Confidence 7/10, type: supply-chain design
- `src/zir/sign.zig:28-33` (signed message is context + SHA-256 of the manifest, nothing else), `src/zir/manifest.zig` (no version/expiry the verifier compares)
- Anyone who controls the download host (or the HF repo) can serve any manifest the owner ever signed, including one later withdrawn for a bad quantisation or a vulnerable tokenizer config. The shard hashes make each package internally consistent, which is good; they do not stop a rollback. Cheap mitigation: put a monotonically increasing `release` number in the manifest and refuse to install a lower one than the installed package (TUF's "rollback" rule). Together with B11 (one key baked into the binary, no rotation), the update chain has no answer for "we signed something we should not have".

#### I4. The private signing key's location is in the source
- Severity 1/10, Confidence 9/10, type: opsec nit
- `src/zir/sign.zig:22` ("private: ~/.ssh/zinc_zir_signing on the build machine")
- Not a leak of the key, but it names the host role and path that an attacker would target, in a public repository. Also the comment above it (`:18-19`, "TODO(owner): put the release public key here ... Until then nothing verifies") is now false: the key is there. Delete both comment lines (B10 covers the same stale TODO).

#### I5. Verified good: ZIR shard names, MCP write gating, secret redaction
- Severity 1/10, Confidence 7/10, type: note
- `src/zir/manifest.zig:248` (shard `sha256` must be 64 lowercase hex, so `shards/<sha256>` cannot traverse), `src/server/access.zig:137-141` (PUT `/zinc/mcp` and POST `/zinc/admin/restart` need the key even from loopback), `src/server/mcp_secrets.zig:44-48` (a hidden header/env value is not carried to a server whose url or command changed)
- These were the obvious attack paths (path traversal from a manifest, a local page or user writing an MCP `command` to get code execution, moving a stored bearer token to an attacker's host). All closed. Recorded so the next audit can skip them.

### J. Build mode and memory safety

#### J1. The shipped server is ReleaseFast end to end, including every parser of untrusted bytes
- Severity 7/10, Confidence 9/10, type: security / design
- `build.zig:7-8` (`preferred_optimize_mode = .ReleaseFast`), `.github/workflows/release.yml:56,64,71,77` (`--release=fast`), no `@setRuntimeSafety(true)` anywhere in `src/` (grep: 0 hits)
- ReleaseFast removes bounds checks, integer-overflow checks and turns `unreachable` into undefined behaviour (A5). That is the right call for the matvec and attention kernels. It is the wrong call for the code that reads bytes an attacker chooses: the HTTP request parser (`src/server/http.zig`), JSON bodies, the tokenizer on user text, the PDF reader (`src/tools/pdf.zig`, 620 lines of hand-written offset arithmetic), the zip/DOCX reader (`src/tools/zipr.zig`), the HTML extractor (`src/tools/html.zig`, fed by `fetch_url` from any web page the model chooses to open), ZIR manifests, uploaded images (PNG decode). In those, a single missed check is a silent out-of-bounds read or write in a process that holds the API key and listens on the tailnet, instead of a clean panic. I read `zipr.zig` and the index arithmetic in `pdf.zig` and found them careful; careful is not the same as checked. Alternatives, cheapest first: `@setRuntimeSafety(true)` at the top of each parser function; build the parsers as a separate module with `.optimize = .ReleaseSafe` (Zig modules can differ); or ship ReleaseSafe and opt the hot kernels into `@setRuntimeSafety(false)`. The throughput cost of safety in parsers is nil; they are not on the per-token path.

#### J2. Every CI test, fuzz targets included, runs in ReleaseFast, so they cannot see the bugs they exist to catch
- Severity 7/10, Confidence 9/10, type: test effectiveness
- `.github/workflows/ci.yml:36,71` (`test-all ... --release=fast`, `test ... --release=fast`), `justfile:44-56` (all tiers `--release=fast`), `justfile:58-60` (`test-debug`, "bounds checks on", not in CI or `just ci`), `src/fuzz_tests.zig:1-11`, `src/fuzz.zig:1-16`
- A fuzz target in ReleaseFast can only notice a crash that the hardware notices (segfault) plus what the harness adds (allocation cap, leaks). An off-by-one read inside the same buffer, an integer overflow that wraps a length, an `unreachable` that is reached, a slice past its end into a neighbour allocation: all pass silently. The same is true of the bounds tests listed in `docs/19` ("parser bounds for safetensors, checkpoints, the experts file and the disk cache"): those assert on returned errors, so they work, but anything they do not assert on is unchecked. The fix is cheap: run `test` (the unit tier, which holds the fuzz targets) in Debug or ReleaseSafe in CI as a separate job; keep ReleaseFast for the GPU/e2e tiers where speed matters. The project already has the recipe (`just test-debug`); it is just not in the gate.

#### J3. `docs/19` says the parsers are fuzzed in CI with 10^5-10^6 iterations; they run 200
- Severity 4/10, Confidence 9/10, type: docs / test claims
- `docs/19-testing-and-oracles.md:75` ("All three are fuzzed in CI with a 10⁶-iteration budget on the manifest ... and 10⁵ on the pack"), `:127` (`zig build fuzz -Diter=1e5 # ... nightly`), vs `src/fuzz.zig:10` (`iters: usize = 200`), `build.zig` (no `fuzz` step; `docs/19:122` itself says "no `golden`, `fuzz` or `bench` steps"), `.github/workflows/` (no nightly workflow)
- The same document contradicts itself (line 75 vs line 122), and the status lines at `:5`/`:7` still say "Still no fuzz harness", which is also stale: `src/fuzz.zig` exists. Readers will believe whichever line they read. Fix the text to what runs (seeded, ~200 inputs per target in the unit tier, ReleaseFast), and if a nightly deep run is wanted, add the workflow.

#### J4. Parsers of web content are not fuzzed at all
- Severity 5/10, Confidence 8/10, type: test coverage / security
- Fuzzed: `src/fuzz_tests.zig:4-11` (generic harness, tokenizer.json, BPE, chat template, model files, HTTP, serve, ZIR manifest). Not fuzzed: `src/tools/pdf.zig`, `src/tools/zipr.zig`, `src/tools/html.zig`, `src/tools/extract.zig`, `src/tools/reader.zig`, `src/tools/passages.zig`, the image decoders used for vision uploads, `src/tools/mcp_rpc.zig` (JSON-RPC from a third-party server)
- These are exactly the inputs an attacker controls with no authentication: any web page the model fetches, any PDF a user is tricked into attaching, any MCP server response. The harness (`src/fuzz.zig`) is generic over bytes; adding these targets is a few lines each, and with J2 fixed they would actually find bugs.

### K. Scheduler and KV concurrency

#### K1. `Scheduler.pause` can starve behind a busy decode loop
- Severity 5/10, Confidence 7/10, type: concurrency / latency
- `src/server/scheduler.zig:190-192` (`pause`: `while (!s.work.tryLock()) sleep(200 µs)`), `:308-316` (loop: `tryLock`, tick, `unlock`, and on `did` an immediate `continue` back to `tryLock`), callers `src/server/http.zig:1261` (`planImages`) and `:1304` (`encodeImages`)
- `work` is a `std.atomic.Mutex` (no queue, no fairness). While any stream is decoding, the loop releases `work` and takes it again within nanoseconds; the pausing connection thread wakes every 200 µs and tries once. The odds that its single `tryLock` lands in that gap are tiny, so a request with an image waits for every other stream to finish (or for an idle tick) before its image is even decoded. Under steady load from one agent that never goes idle, image requests can hang until their deadline. Fix: have `pause` set a flag (`want_pause`) the loop checks before re-locking, or use a real `std.Io.Mutex`/condition so waiters queue.

#### K2. Idle scheduler wakes every 5 ms forever; new work waits up to 5 ms
- Severity 3/10, Confidence 8/10, type: performance / power
- `src/server/scheduler.zig:327-328` (`sleep(min(5000, 100 << idle))` µs, `idle` capped at 6)
- An idle `zn serve` wakes ~200 times a second for as long as it runs. On a laptop or a desktop GPU box that sits idle most of the day this keeps a core out of deep C-states (the project has a power governor, `src/gov`, so it cares about this). And the first token of a request that arrives during a 5 ms sleep pays up to 5 ms of pure latency, which the TTFT number (G1) then includes. `submit` already runs under `s.lock`; a futex/condition signal there would make idle cost zero and wake-up immediate.

#### K3. Spin-only mutexes shared between the scheduler and connection threads
- Severity 3/10, Confidence 6/10, type: concurrency design
- `src/server/scheduler.zig:57` (`lock: std.atomic.Mutex`), acquired by spinning at `:274`, `:281`, `:288`, `:296` (`while (!s.lock.tryLock()) std.atomic.spinLoopHint();`), and `:331`
- A pure spinlock is fine if every holder is short and never preempted. Here the holders run on general threads on a machine whose CPU cores are fully committed to expert matmuls (the pool spins too, `src/engine/pool.zig`). If the holder is descheduled, every other thread that wants the lock burns its whole timeslice spinning, stealing cycles from the expert pool that decides tok/s. `std.Io.Mutex` (futex-backed) costs the same uncontended and sleeps when contended. If the spin is deliberate (avoid a syscall on the decode path), say so in a comment and bound it (spin N, then yield).

#### K4. `Rows.assign` freezes a shared tail page based on a non-atomic refcount check
- Severity 3/10, Confidence 5/10, type: concurrency (latent)
- `src/kv/pages.zig:186-190` (`if (h.rc.load(.acquire) == 2) h.hw.store(off)`), `:180` (`rc.fetchAdd`)
- The refcount is atomic, which says pages are meant to be shared across threads; the "exactly two holders, so set the high-water mark" decision is a load followed by a separate store. If a third holder takes the page between them (another thread assigning from the same prefix entry), `hw` is set as if only two shared it, and whichever writer then appends into the tail can overwrite rows the third holder reads. Today the scheduler thread appears to own all `assign` calls, which would make this safe; nothing documents or asserts that. Either a comment "only the scheduler thread calls assign" with a thread-id assert in Debug, or a CAS on `rc` and `hw` together.

#### K5. `std.debug.assert` as the only guard before `appendAssumeCapacity`
- Severity 3/10, Confidence 6/10, type: memory safety in ReleaseFast
- `src/kv/pages.zig:175` (`std.debug.assert(r.pages.capacity >= n)`) then `:181` (`appendAssumeCapacity`); 34 `AssumeCapacity` calls and 135 `std.debug.assert` in non-test code
- In ReleaseFast both the assert and the capacity check inside `appendAssumeCapacity` are compiled out. If any caller ever passes a `src` with more pages than `r` reserved (a longer prefix entry after a context-size change, say), this writes past the page array: heap corruption in KV bookkeeping, not a crash. See J1/J2: in the shipped build these asserts are documentation. Where an assert protects memory, make it a real check that returns an error.

#### K6. Waiting for a model seat is a 20 ms poll with no queue: no FIFO, added latency
- Severity 3/10, Confidence 7/10, type: fairness / latency
- `src/server/http.zig:3053-3063` (`while (!seat() / !model_lock.tryLock()) { ...; sleep(20 ms) }`)
- Requests that find all seats taken poll every 20 ms; whoever polls first after a seat frees wins. A request that has waited 30 s and one that arrived 1 ms ago have equal odds, so under sustained load a request can wait until its deadline while newer ones are served (and the client sees a timeout, not a queue position). Each waiter also adds up to 20 ms to its own first token. A ticket counter (take a number on arrival, serve in order) or a condition variable signalled from `unseat` fixes both.

### L. Comments and code documentation

Overall: comment density is reasonable (16,134 comment lines to ~191,000 non-blank code lines, ~8%), 2,584 of 4,170 `pub fn` (62%) carry a `///` doc comment, and most comments explain *why* rather than *what*, which is the right instinct. The problems are about what the comments point at, and how they age.

#### L1. 51 comments cite "item N" from a list that is not in the repository
- Severity 3/10, Confidence 8/10, type: comment quality
- e.g. `src/server/friendly_err.zig:5` ("never mention zn chat (item 6)"), `src/server/slots.zig:113` ("item 2's release"), `src/server/scheduler.zig:358,1105,1154` ("item 6"); `grep -rnE "//.*\bitem [0-9]+" src` = 51; no "item 6" in `docs/` or any Markdown file means the same thing (`docs/09` has "open item 1/3/4", unrelated)
- A reader cannot follow these. They were presumably a task list in a chat or a PR. Replace each with the rule it stands for (the scheduler ones already explain the rule in the next sentence; just drop the tag), or check the list into `docs/` and cite it by path.

#### L2. Comments named after audit/fix codes describe history, not behaviour
- Severity 2/10, Confidence 8/10, type: comment quality
- `src/server/http.zig:2933-2937` ("B9: ... was served as one before B9 (many tests send requests so): that stays as it was"), `src/engine/xcache.zig:585` ("since D3"; D3 is also a decision id in `docs/01`, so the code is ambiguous), and 219 non-test comments that use "was"/"used to"
- A comment that says what the code did before a fix is a commit message in the wrong place. "B9" collides with this audit's own numbering and with `docs/01` decision codes. State the current contract ("a body without Content-Length is accepted if it arrived in the same read; kept for compatibility with clients that do X") and move the history to git.

#### L3. Owner rulings dated in comments
- Severity 1/10, Confidence 7/10, type: comment quality / process
- `src/server/access.zig:3`, `:154` ("owner, 2026-12-11"), `:173` ("owner 12-11: ...")
- Good: it says a security decision was deliberate. Less good: "owner 12-11" is not a link to anything, and an access-control policy is exactly the thing that should be in a decisions doc (`docs/01`) with its reasoning, then cited from the code. `docs/01` has decision records (D1-D21); this one is not among them.

#### L4. Comments that are now false (index of the ones found elsewhere in this audit)
- Severity 3/10, Confidence 9/10, type: comment correctness
- `src/cpu/kern.zig:1-4` (says run-time dispatch; it is compile-time, A1); `src/cpu/kern.zig:177` (says the asm table is not the default; it is, A2); `src/zir/sign.zig:18-19` and `src/cli/zir_pull.zig:10-16` (TODO says no key yet; there is one, B10/I4); `src/engine/devstep.zig` header wait count vs docs (E-section notes); `src/tok/sampler.zig:5` (`temperature: f32 = 0.0, // ... callers that want chat use modelDefaults/effective` is fine, but the default being greedy contradicts the `modelDefaults` doc's "Never temperature 0", which is easy to trip on when constructing `SampleParams{}` directly)
- Wrong comments are worse than none: kern.zig's would send a maintainer looking for a dispatch that does not exist. Consider a rule: a comment that names a number, a count or a mode gets checked in review like code.

#### L5. Places that need a comment and have none
- Severity 2/10, Confidence 6/10, type: missing comments
- `src/server/scheduler.zig:57,70` (why `std.atomic.Mutex` spinlocks rather than `std.Io.Mutex`, K3); `src/kv/pages.zig:186-190` (which thread may call `assign`, and why `rc == 2` is the condition, K4); `src/engine/qch.zig:38` ("a wide head's scratch is mandatory" explains the allocation, not why OOM is impossible, A5); `src/tools/mcp_stdio.zig:23-34` (says the server needs PATH/HOME, not why it gets everything else, I1)
- These are the spots where the code makes a non-obvious safety or concurrency bet. That is where comments earn their keep.

### M. Dead code and stale scripts

#### M1. `scripts/release.sh` builds a host-CPU binary and is used by nothing
- Severity 4/10, Confidence 8/10, type: release hygiene / footgun
- `scripts/release.sh:8` (`zig build --release=fast -Dui=on`, no `-Dcpu`, no `-Dtarget`), not referenced from `justfile`, `.github/workflows/*`, or any doc
- With no `-Dcpu`, Zig targets the build machine's exact CPU. On the owner's box (AVX-512, Zen 5 flags) that tarball dies with SIGILL on most other x86 machines. It also ships only `LICENSE-APACHE`/`LICENSE-MIT`, none of the third-party notices (Wuffs, the llama UI's MIT licence, F1's CC BY-NC assets). The real release path is `.github/workflows/release.yml`. Delete the script, or make it call the same `-Dcpu=x86_64_v3`/`v4` matrix as the workflow.

#### M2. Unreferenced functions
- Severity 2/10, Confidence 7/10, type: dead code
- Public functions whose name appears nowhere else in `src/`, `tools/` or `build.zig` (21): `src/server/conv_turn.zig:854 liveIdsConv`, `src/engine/filemap.zig:154 scanOnce`, `src/engine/kv_room.zig:308 toInt8`, `src/engine/xcache.zig:789 runRoutedAt`, `src/engine/attn_dev.zig:1214 tailAfter`, `src/engine/xalloc.zig:223 byteCap`, `src/sys/win_mem.zig:65 allocLarge`, `src/cli/cli_io.zig:67 badIfUnknown`, `src/cli/gate_check.zig:78 checkSet`, `src/cli/telemetry.zig:126 homeOf`, `:380 unmirroredWriter`, `src/tools/mcp_manager.zig:176 loadedCount`, `src/tools/rag.zig:162 indexDirSub`, `src/gpu/kernels.zig:69 launchIndexerScan2`, `:80 launchRmsNorm`, `:89 launchGemvI8Dp4a`, `src/gpu/hal.zig:104 sortVulkan`, `src/embed/bert.zig:328 embedIds`, `src/pack/qpk.zig:91 findTensor`, `src/pack/safetensors.zig:220 readTensorF32`, `src/tok/sampler.zig:70 clientGivenAny`. File-private functions never called in their file (13 outside tests), e.g. `src/server/http.zig:1451 clientGone`, `src/engine/drafter.zig:572 rmsInto2`, `:575 mvq`, `src/engine/gptq.zig:72 codeOf`, `src/engine/indexer.zig:230 worse`, `src/tools/warm.zig:255 shellListedOld`, `src/server/prompt_srv.zig:80 toolName`, `:88 withBody`, `src/cli/gen.zig:27 seconds`. Plus `src/cpu/barrier.zig` `SpinBarrier`, used only by its own test and a bench.
- Method: a whole-word count of each name across the tree; a name that appears once is its definition. (It can miss uses through `@field`/`@call` by string, which I did not see in this codebase.) Zig compiles unreferenced functions lazily, so none of this is type-checked any more: it rots silently and then misleads the next reader (e.g. `launchGemvI8Dp4a` suggests an int8 dp4a path that no caller uses). The overall count is low for a 190K-line codebase, which is to the project's credit; delete them.

### N. Evaluation suite

#### N1. The task-quality gate cannot see a regression smaller than ~10-20 points
- Severity 5/10, Confidence 8/10, type: eval design / statistics
- `src/eval/gate.zig:1-3,20-21` (regression = current rate below the baseline's 95% Wilson lower bound), `evals/coding/humaneval.jsonl` (55 items), `evals/math/gsm8k.jsonl` (100), `evals/tools/scenarios.jsonl` (22), `evals/math/hard.jsonl` (16), `evals/coding/original.jsonl` (13), `evals/tasks/items.jsonl` (10)
- Comparing a point estimate with the *baseline's* lower bound ignores the current run's own noise and sets the bar at the baseline's worst plausible value. Worked out: HumanEval subset at 85% on 55 items has a Wilson lower bound of 73.3%, so the gate passes anything down to ~74% (an 11-point drop). GSM8K at 90% on 100: passes down to 82.6%. Tool scenarios at 80% on 22: passes down to 59.5%, a 20-point drop. Hard math at 50% on 16: passes down to 28%. The quantisation decisions this gate is for (BP3 vs Q4, GPTQ calibration sets, KV formats) move task scores by a few points. So the gate will say "ok" to almost every real regression. The paired sign test is printed but does not decide. Use the paired test (McNemar on per-item flips) as the decision, and size the sets for the effect you care about (detecting a 5-point drop at 80% needs a few hundred paired items, which the manifest's full GSM8K/HumanEval+/LCB downloads already provide).

#### N2. HumanEval and GSM8K are contaminated for this model family
- Severity 3/10, Confidence 7/10, type: eval validity
- `evals/NOTICE` (HumanEval every third problem, GSM8K every 13th), `evals/manifest.json` (GSM8K test, HumanEval+)
- Both test sets have been public since 2021 and appear in, or are paraphrased in, most modern pre-training and SFT corpora; Qwen-family models score near ceiling on them. Near-ceiling scores compress quantisation damage (a memorised answer survives more noise than a reasoned one). The manifest already references LiveCodeBench v6 (2025 problems), which is the right direction. Weight decisions toward LCB, the hand-written sets and the tool scenarios, and grow the hand-written ones.

#### N3. The tool-call eval is the smallest set and covers the riskiest behaviour
- Severity 4/10, Confidence 7/10, type: eval coverage
- `evals/tools/scenarios.jsonl` (22 lines); `docs/benchmarks.md:74` (tools KL 1.10 on the first real gate run, "mostly chat-format tokens the model was never trained on") vs `docs/04-quality-pipeline.md:57` ("corrupted by a state bug (tools KL 1.10)")
- The only KL number for tool-call text is unexplained (the two docs give different causes) and was not rerun, so nobody knows how well the quantised model keeps tool formats. The task eval has 22 scenarios for it. With 22 items the gate's resolution is 20 points (N1). The README pitches Zinc for agent and tool use (and the server ships MCP, web search, code execution). This is the set to grow first, and to run on every quantisation change.

## Coverage

Read closely (most functions, with call sites followed): `build.zig`, `justfile`, `install.sh`, `.github/workflows/*`, `scripts/*`, `tools/test_runner/runner.zig`; `src/server/` access, http request parsing, settings/admin/MCP APIs, conv_store, capture, scheduler (locking and loop), decode (batched path), conv_live; `src/tools/` web/SSRF, sandbox + seccomp, mcp_stdio, zipr, pdf (index arithmetic), mcp_secrets; `src/tok/sampler.zig`, `pretok.zig` (header), `grammar_constraint.zig` (header); `src/zir/` sign, manifest validation, pull/verify hashing; `src/cpu/` kern, barrier, ISA tables; `src/engine/` pool, qch, kv_room, batch_dev (landGdn), parts of session and spec; `src/kv/pages.zig` (assign/take); `src/gpu/cuda_hal.c` (symbol loading, launch); `src/eval/gate.zig` and dataset sizes; UI rendering/sanitisation and branding assets; all of `docs/` at the status/decision level.

Skimmed or sampled (patterns grepped across the tree, not read line by line): the rest of `src/engine/` (243 files, ~85k lines: prefill, attention, xcache, MTP/drafter, compaction, vision), CUDA/Vulkan/HIP/Metal kernels (`matvec*.cu`, `src/gpu/vk/*.comp`, Metal shaders), quantisation/GPTQ (`src/quant`, `src/engine/gptq*.zig`), the tokenizer and grammar internals, the CLI (`src/cli`), telemetry, Windows code, the Svelte UI beyond rendering and branding.

Not possible here: running anything on a GPU (no device), running the macOS/Windows/ARM builds, measuring throughput or KL on the real model (no weights), checking the PTX against `nvcc` output (no CUDA toolkit).

Whole-tree mechanical checks that were run: `catch {}` and `catch unreachable` census; `ZINC_*` variable census and code/doc drift; mutable-global census; unreferenced-function scan (M2); comment-reference scan (L1-L3); every `src/...` path cited in this file checked to exist.

Notes recorded as findings but not bugs (no issue filed): F2 (UI rendering hardening), I5 (ZIR/MCP paths verified safe).

## Issues

One GitHub issue per finding (F2 and I5 are notes, not filed): A1 #99 · A2 #100 · A3 #101 · A4 #102 · A5 #103 · A6 #104 · B1 #105 · B2 #106 · B3 #107 · B4 #108 · B5 #109 · B6 #110 · B7 #111 · B8 #112 · B9 #113 · B10 #114 · B11 #115 · C1 #116 · C2 #117 · C3 #118 · C4 #119 · C5 #120 · D1 #121 · D2 #122 · D3 #123 · D4 #124 · D5 #125 · D6 #126 · E1 #127 · E2 #128 · E3 #129 · E4 #130 · E5 #131 · E6 #132 · F1 #133 · G1 #134 · G2 #135 · G3 #136 · G4 #137 · H1 #138 · H2 #139 · H3 #140 · H4 #141 · H5 #142 · H6 #143 · H7 #144 · H8 #145 · H9 #146 · I1 #147 · I2 #148 · I3 #149 · I4 #150 · J1 #151 · J2 #152 · J3 #153 · J4 #154 · K1 #155 · K2 #156 · K3 #157 · K4 #158 · K5 #159 · K6 #160 · L1 #161 · L2 #162 · L3 #163 · L4 #164 · L5 #165 · M1 #166 · M2 #167 · N1 #168 · N2 #169 · N3 #170
