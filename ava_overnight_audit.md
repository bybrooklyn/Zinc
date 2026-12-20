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

## Pass 2: file-by-file reading of the areas the first pass only sampled

### O. CPU kernels, KV, memory (second pass)

#### O1. Activations read through `int64_t *` casts of `int8_t *` buffers (strict aliasing, alignment)
- Severity 2/10, Confidence 7/10, type: C undefined behaviour (latent)
- `src/cpu/gemv_q4_avx512.c:42,68` (`(const int64_t *)(aq + g * 128)`), `src/cpu/gemv_q8_avx512.c:30,73`, `src/cpu/gemv_tcq_avx512.c:41,63`
- Dereferencing an `int8_t` buffer through `int64_t *` breaks C's strict-aliasing rule, and nothing guarantees `aq` is 8-byte aligned. x86 tolerates the misalignment and today's compilers do not exploit the aliasing here, which is why the bit-exact oracle tests pass; an LTO build or a compiler upgrade is free to reorder the stores that fill `aq` past these loads. `_mm512_set1_epi64` of a `memcpy`'d `int64_t` (or `_mm_loadl_epi64` + broadcast) costs nothing and is defined. Alternatively compile the kernels with `-fno-strict-aliasing` and say why in `build.zig`.

#### O2. Calibration spill file: predictable name in shared `/tmp`, opened with truncate, no `O_EXCL`
- Severity 3/10, Confidence 7/10, type: security (local)
- `src/engine/walk.zig:62-64` (`$TMPDIR or /tmp` + `/zn-walk-<pid>`, `createFile(.., .{ .truncate = true })`), same pattern at `:58-60` (`walk-spill-<pid>` in a user-given dir) and `src/kv/spill.zig:25-31` (`zn-kv-spill-<pid>`, `O_CREAT|O_TRUNC` without `O_EXCL`)
- A pid is guessable. Another local user can create `/tmp/zn-walk-<pid>` as a symlink to a file the victim owns; `zn quant` then truncates and overwrites it with activations. Linux's `fs.protected_symlinks=1` (default on most distros) blocks this in sticky directories, macOS does not have it, and `$TMPDIR` may not be sticky. Use `O_EXCL` (Zig: `.exclusive = true`) or `O_TMPFILE`/`mkstemp`, which also removes the need for the unlink.

#### O3. `kv/spill.zig` is not used by the engine
- Severity 2/10, Confidence 9/10, type: dead code / docs
- `src/kv/spill.zig:1-5` ("kv/pages.zig's tables are not wired to it yet"); only users are `src/bench_lowram.zig:28-30` and `src/root.zig:39`
- 150 lines of O_DIRECT, threading and slot management that production never runs, exported from the library root. Either wire it (docs/35 describes it as the long-context answer, which G4 says is not reachable without it) or move it under a bench/experiments directory so readers do not assume it is live.

#### O4. Six library modules are unreachable from the `zn` binary
- Severity 3/10, Confidence 8/10, type: dead code
- Exported from `src/root.zig:30-35,39` but imported by nothing in the binary: `src/gpu/kernels.zig` (147 lines, plus the five PTX files it embeds, `src/gpu/ptx/sm61_pascal.ptx` .. `sm90_hopper.ptx`), `src/sched/router.zig` (86), `src/sched/expert_cache.zig` (217), `src/trace/trace.zig` (172, the `.qtrace` format of `docs/14`), `src/kv/store.zig` (251, the content-addressed `PrefixStore` of `docs/17` §4-5), `src/kv/spill.zig` (151, O3)
- Method: import graph from `src/main.zig` plus every `zinc.<name>` reference, excluding tests and benches. These are early designs that the real code replaced (the live prefix cache is `src/engine/prefix_cache.zig`, the live kernels are `matvec*.ptx`), but `docs/14`, `docs/17` and `docs/19:75` ("the trace header ... fuzzed in CI") still describe them as the system. ~1,000 lines plus 38 KB of PTX that compile only in tests. Delete them, or move them to an `attic/` and fix the docs.

#### O5. The largest, most central files have no module comment
- Severity 2/10, Confidence 9/10, type: missing comments
- No `//!` header: `src/server/http.zig` (5,534 lines), `src/engine/gpu.zig` (3,255), `src/engine/session.zig` (2,848), `src/gpu/hal.zig` (1,289), `src/engine/attn.zig`, `spec.zig`, `moe.zig`, `model.zig`, `state.zig`, `pool.zig`, `ple.zig`, `config.zig`, `src/tok/sampler.zig`, `src/tok/bpe.zig`, `src/cli/serve.zig`; most small files do have one (e.g. `src/engine/xcache.zig:1-10`, `src/engine/devstep.zig:1`)
- The convention exists and is followed for the 200-line helpers; the files a newcomer must read first (the HTTP server, the session, the GPU trunk) are the ones without a map. A 5-10 line header each saying what the file owns, what it does not, and which thread runs it would pay for itself quickly. `src/mem/mem.zig:1` cites "docs: audits 1211-design-memory §2.5", a document that is not in the repository (only `docs/handoff`, `docs/research`, `docs/reviews` exist).

#### O6. Two test conventions at once; ~40,000 lines of tests live inside production files
- Severity 2/10, Confidence 8/10, type: code organisation
- 357 non-`_test.zig` files contain tests; from each file's first `test` block to its end is 40,358 lines in total. Worst: `src/server/http.zig` (61 tests interleaved with 80 functions from line 1069 on, 4,467 of its 5,535 lines after the first test), `src/engine/session.zig` (lines 1520-2848 are tests and test-only helpers such as the `pub` `TinyMtp` and `OracleMtp`), `src/cli/kld.zig` (1,139 of 1,224), `src/engine/attn_dev.zig` (1,115 of 1,220). At the same time there are 180+ separate `*_test.zig` files.
- Zig allows both; mixing them means a reader of `http.zig` scrolls through 4,000 lines of tests to find the server, and test-only `pub` helpers (`TinyMtp`, `OracleMtp`, `std.testing` calls at `session.zig:1970-1971,2775-2776`, A5) are visible to production code. Pick one rule (e.g. "small unit tests inline at the end of the file, anything over ~50 lines in `x_test.zig`") and apply it to the five biggest offenders.

### P. UI and telemetry (second pass)

#### P1. The API key is kept in `localStorage` in plain text, on a page whose CSP allows inline script
- Severity 3/10, Confidence 7/10, type: security (client)
- `ui/apps/chat/src/lib/components/app/servers/ServerErrorSplash.svelte:71` (`settingsStore.updateConfig(SETTINGS_KEYS.API_KEY, ...)`), `ui/apps/chat/src/lib/constants/settings-keys.constants.ts:4`, persisted by `SettingsService.saveConfig` (`ui/apps/chat/src/lib/stores/settings/index.svelte.ts:104-105`) under `LlamaUi.config`; CSP `src/server/static_ui.zig:8` (D5)
- The key that gates the API from the tailnet stays in the browser forever, readable by any script on the origin. With `script-src 'unsafe-inline'`, one HTML-injection bug anywhere in the UI becomes key theft; any browser extension with page access reads it too. I verified the key is *not* pushed to `/zinc/settings` (`index.svelte.ts:79-102` sends only instructions/theme/thinking/tools/prompt), so the server side is fine. Options: `sessionStorage` (gone with the tab), or an HttpOnly cookie set by a `/zinc/login` exchange so script never sees the key.

#### P2. Verified: telemetry path scrubbing keeps only file names outside the data directory
- Severity 1/10, Confidence 7/10, type: note
- `src/cli/telemetry.zig:404-438`
- I suspected that a path under `$HOME` but outside the data directory would leak its folder names (only the home prefix is replaced at `:429-432`). It does not: the remainder starts with `/` and goes through the "other absolute path: keep only the file name" branch (`:434-438`), so `/home/u/Clients/acme/plan.txt` becomes `~plan.txt`. Recorded as checked. (A test for that exact case would pin it; the existing one at `:1560` does not cover it.)

### Q. GPU kernels (second pass)

#### Q1. Verified: element-wise CUDA kernels are bounds-guarded; no per-kernel issue found in the sample
- Severity 1/10, Confidence 6/10, type: note
- `src/gpu/matvec.cu` (129 `extern "C" __global__` entries); read: `k_silu_mul:455-458`, `k_add_scaled_sig:461-464`, `k_add:1394-1397`, `k_l2norm:407-413`, `k_gdn_head`/`k_gdn_head1:416,1401`, `amBetter:470-473` (NaN/-inf ordering matches `sampler.argmax`, which closes the NaN-ordering doubt from pass 1)
- Every sampled element-wise kernel guards `i < n`; the row kernels index by `blockIdx.x` and rely on the launcher's grid size, which `src/engine/gpu.zig` derives from the same `rows` it passes. One latent edge: `k_add_scaled_sig` checks `i < H * n` in 32-bit `unsigned`; it wraps past 4 Gi elements (H = 2048 needs n > 2M tokens in one call, so not reachable with 512-token chunks). Kernel numerics are checked against the CPU path by the GPU tier, which CI does not run (E2).

### R. Vulkan / Metal / HIP host code (second pass)

#### R1. Unchecked `malloc`/`calloc`/`realloc` across the Vulkan and Metal HALs
- Severity 3/10, Confidence 8/10, type: memory safety / error handling
- `src/gpu/vulkan_buf.c:72` (`bufs = realloc(bufs, ...)`: on failure the old table leaks and the next line writes through NULL), `:505` (same for `streams`), `:480-481` (`calloc` then `s->rec = -1` with no NULL check), `:372`, `:547`; `src/gpu/metal_hal.c:54` (same `realloc` pattern), `:145`, `:354-355` (`malloc` then `m->lib = ...`), `:413`; `src/gpu/vulkan_kern.c:21-22`, `:33-36` (five `calloc`s in `reflect`, none checked); contrast `src/gpu/hip_hal.c:148-149` (`if (!b) return false;`), which does it right
- These run when VRAM/host memory is already tight (the planner deliberately fills both), which is exactly when an allocation can fail. A NULL write in the HAL is a crash in the server with no error the user can act on. The HIP file shows the house style can do it; apply it to the other two, and use the `tmp = realloc(); if (!tmp) return error` idiom.

#### R2. Vulkan stream creation leaks driver objects on its failure paths; buffer bind result ignored
- Severity 2/10, Confidence 8/10, type: resource leak
- `src/gpu/vulkan_buf.c:488` (`vkCreateCommandPool(...) != 0 || vkCreateSemaphore(...) != 0) return free(s), NULL;` leaks the pool when the semaphore fails), `:490` (allocation failure leaks pool and semaphore), `:44` (`vkBindBufferMemory` result ignored; a failed bind leaves a buffer whose device address is then handed out)
- Each leak is small, but stream creation is retried by the HAL's fallback logic, and the bind case turns an allocation failure into reads of unbound memory (device lost) instead of a clean "out of VRAM".

#### R3. One `VkDeviceMemory` per buffer
- Severity 3/10, Confidence 6/10, type: performance / portability
- `src/gpu/vulkan_buf.c:27-55` (`make_buf`: every buffer gets its own `vkAllocateMemory`), `:17-24` (`find_by_map`: linear scan of all buffers per host-pointer lookup)
- Vulkan drivers cap live allocations (`maxMemoryAllocationCount`, commonly 4096; some mobile/iGPU drivers far lower) and charge a page-granular overhead per allocation. The CUDA path makes the expert cache from many slabs; on Vulkan each slab and scratch buffer is an allocation. Sub-allocate from large blocks (or use VMA). The linear `find_by_map` scan runs per host-pointer copy, so its cost grows with the buffer count.

### S. Tokenizer (second pass)

#### S1. BPE uses the merged token's id as the merge's rank
- Severity 3/10, Confidence 7/10, type: correctness (assumption)
- `src/tok/bpe.zig:350-351` ("keyed by (merged id = rank, left position)"), `:409,423,427` (`.rank = m, ... .merged = m`), loader `:578-590` (`merges.put(pair, mid)`: the value is the merged token's id; the merge's position in the list is discarded)
- Hugging Face BPE applies the merge with the lowest *index in the merges list* first. This code applies the one whose *result has the lowest token id*. They agree only when the vocabulary's ids were assigned in merge order, which is true of Qwen's byte-level vocabulary and is why the comparison against HF `tokenizers` on 114 files passes. It is not true in general (vocabularies extended or re-indexed after training, added merges, other model families such as the drafter or embedding models if they ever load their own `tokenizer.json`). Nothing checks the assumption at load. Either store the list index as the rank (one more `u32` per entry, `merges: AutoHashMap(u64, struct{rank, id})`), or verify at load that ids increase with list position and refuse otherwise.

#### S2. Only the old string form of `merges` is accepted
- Severity 3/10, Confidence 6/10, type: compatibility
- `src/tok/bpe.zig:578-579` (`if (m != .string) return error.InvalidTokenizerJson`), `:580-581` (split on the first space)
- `tokenizers` 0.20+ writes `merges` as pairs (`[["Ġ", "t"], ...]`), which also allows tokens that contain a space. A checkpoint saved with a current `transformers` fails to load with "invalid tokenizer.json" even though nothing is wrong with it. Merges whose halves are not in the vocabulary are also skipped silently (`:584-588`), where HF would fail loudly. Accept both forms; count and report skipped merges.

### T. CLI agent launcher (second pass)

#### T1. `zn opencode` tells the agent the model has a 1M-token context, whatever the server can hold
- Severity 4/10, Confidence 7/10, type: correctness / UX
- `src/cli/launch.zig:473` (`"limit":{"context":1048576,"output":32768}` hard-coded), vs `src/engine/kv_room.zig:75-110` (requests refused once their KV does not fit) and G4
- Agents use the advertised window to decide when to compact or truncate their history. Told 1M, opencode keeps growing the conversation until Zinc refuses it with a memory error, typically far below 1M on the reference box. The running server knows its real limit (`/props`, `kv_room`); the launcher already talks to it (`serverAlive`). Write the server's actual context cap (and the reply cap) into the generated config, and refresh it on each launch.

#### T2. Generated opencode JSON is built with `{s}` from names read out of the user's config
- Severity 2/10, Confidence 8/10, type: correctness (JSON injection)
- `src/cli/launch.zig:476-487` (`out.print(a, "\"{s}\":{{\"enabled\":false}}", .{kv.key_ptr.*})`)
- MCP server names come from the user's own `opencode.json` and are copied unescaped. A name with a `"` or `\` (legal JSON) produces an invalid config, so opencode fails to start with a parse error that points at a file the user did not write. Use `std.json.fmt`/`Stringify` for keys, as `src/server/http.zig:64` already does.

#### T3. The Codex config reader is a line matcher, not a TOML parser
- Severity 2/10, Confidence 7/10, type: correctness
- `src/cli/launch.zig:494-511` (`mcpServers`: `[mcp_servers.` prefix, name ends at the first `.` or `]`)
- Quoted keys (`[mcp_servers."my.server"]`), inline tables (`mcp_servers = { a = {...} }`) and dotted keys (`mcp_servers.a.command = ...`) are all valid TOML and are missed or truncated, so those servers are not switched off as intended (the point of the function), or the wrong name is disabled. Either parse properly or document the supported subset in the launcher's help.

### U. Workspace files (second pass)

#### U1. Workspace file tools need Linux 5.6+ (`openat2`), while releases target glibc 2.28 systems; the failure reads "Unexpected"
- Severity 3/10, Confidence 7/10, type: portability / error reporting
- `src/tools/beneath.zig:31-40` (`openat2` syscall; `ENOSYS` falls to `else => error.Unexpected`), `.github/workflows/release.yml:56,71` (`-Dtarget=x86_64-linux-gnu.2.28`, `aarch64-linux-gnu.2.28`: the RHEL 8 / Debian 10 era, whose stock kernels are 4.18 / 4.19)
- The sandboxing choice is right (RESOLVE_BENEATH closes symlink escapes that path checks cannot), and `cleanName`/`cleanPath` (`src/tools/files.zig:326-347`) are careful. But on exactly the distributions the glibc pin is there to support, every attachment and workspace read/write fails, and the user is told "Unexpected". Map `ENOSYS` to a clear error ("this kernel lacks openat2; workspace files need Linux 5.6+"), have `zn doctor` report it, and say so in the README's requirements. A fallback (`O_NOFOLLOW` per component with `openat`) is possible if older kernels matter.

### V. Web fetch (second pass)

#### V1. Redirects may downgrade https to http, and relative redirects are joined by hand without dot-segment handling
- Severity 2/10, Confidence 7/10, type: security hardening / correctness
- `src/tools/web.zig:164` (any absolute `http://` Location is followed, also from an `https://` page), `:163-177` (`join`: `../x` and `./x` are concatenated, not resolved; a `Location` with only a fragment keeps the fragment in the request URL), `:140-144` (redirect loop)
- The rest of the fetch path is solid (the 4 MiB cap applies after decompression at `:148-158`, the connected peer is re-checked on every hop at `:132`, deadlines cancel the worker at `:63-93`). Two gaps: a page fetched over TLS can bounce the model to plain HTTP, where an on-path attacker can then inject content into the tool result (prompt injection through a network you do not control); and hand-rolled URL joining differs from RFC 3986 (most servers normalise `..`, some answer 400 or a different resource). `std.Uri.resolveInPlace` exists; use it, and refuse https-to-http hops unless the user asked for the http URL.

### W. MCP client (second pass)

#### W1. A stdio send that times out part-way leaves half a message in the pipe and the client is not marked dead
- Severity 4/10, Confidence 8/10, type: correctness / protocol framing
- `src/tools/mcp_stdio.zig:63-73` (partial write loop returns `error.Timeout` without setting `s.dead`), `src/tools/mcp.zig:153-157` (a timeout then sends `notifications/cancelled` down the same pipe)
- `send` writes the message and its newline in pieces. If the child stops reading after part of the message was written, the loop returns `error.Timeout` at the deadline with `s.dead` still false. The next thing written (the `notifications/cancelled` from `Client.rpc`, or the next request) is appended to the half-written line, so the server sees one corrupt JSON line, drops it, and every later request on this client is misframed until something else kills it. `readLine` already treats a lost stream as fatal (`:109-113`); `send` should do the same: set `s.dead = true` whenever `off > 0` at a timeout (or always on a send timeout), so the manager restarts the server.

#### W2. The MCP tool catalog is resolved once per process and never refreshed
- Severity 5/10, Confidence 8/10, type: design / availability
- `src/tools/mcp_manager.zig:117-145` (`catalogAll` caches `m.catalog` forever; nothing assigns it again), `:130` (a server that fails to start during that one scan is skipped), `src/cli/serve.zig:740-745` (one manager per serve process)
- The first scan, at serve boot, decides the tool list for the life of the process. A server that was slow or down at boot contributes no tools even after the manager restarts it successfully on a later call (there is no later call, because its tools were never listed). A server that adds or removes tools (`notifications/tools/list_changed`, ignored by `mcp_rpc.handle`) is never re-listed, and a removed tool stays callable in the prompt until restart. Why not invalidate the catalog when a server (re)starts, or on `list_changed`, and re-scan the failed servers on the retry floor that `client()` already implements?

#### W3. Manager reads shared fields without the locks that guard their writes
- Severity 2/10, Confidence 7/10, type: race condition (benign in practice)
- `src/tools/mcp_manager.zig:209-213` (`find` reads `m.catalog` without `catalog_lock`, written at `:143`), `:176-178` (`loadedCount` reads `loaded_seq` without `m.lock`, written at `:155`), `:90-93` (`status` reads `e.err` without `e.lock`, written at `:106`, `:132`, `:237`)
- Each of these is a plain read racing a locked write. On x86-64 the u64 and the error code are single words, but `catalog` is a slice (pointer + length): a concurrent first scan can be observed half-written. Zig gives no guarantee here and the comment at `:4-6` promises serialisation. Use `std.atomic.Value` for the counter and take the locks (they are uncontended) for the other two.

#### W4. Every HTTP MCP request spawns a watchdog thread that polls every 10 ms
- Severity 2/10, Confidence 9/10, type: performance / design
- `src/tools/mcp_http.zig:23-41` (`Dog.run` sleeps 10 ms in a loop), `:115-120` (one `std.Thread.spawn` + join per POST, including notifications and the nested replies from `answer` at `:194-198`)
- A thread create/join and up to 100 wakeups a second per in-flight call, to emulate a socket read timeout. `SO_RCVTIMEO`/`SO_SNDTIMEO` on the fd (already extracted at `:115`) gives the same bound without a thread, or the `std.Io.Select` race already used for `open` (`:55-80`) could cover the whole exchange. The same pattern is copied in `src/zir/fetch.zig:51`.

#### W5. stdio MCP servers have stderr discarded and inherit the full server environment
- Severity 2/10, Confidence 8/10, type: debuggability / least privilege
- `src/tools/mcp_stdio.zig:40` (`.stderr = .ignore`), `:23-37` (with no configured `env`, the child gets the whole environment of `zinc serve`, including any API keys set for it)
- A server that fails at start shows up only as `ServerDied`/`Timeout`; its own error text is thrown away, so `lastError` has nothing to show. Logging the last few KiB of stderr (or writing it to the data dir) costs little. Passing the full environment is the common convention, but it means every third-party MCP command sees every secret in the serve process; an allow-list (PATH, HOME, LANG, plus configured `env`) would be the safer default.

### X. Tool loop, approvals, injection gate (second pass)

#### X1. The injection gate leaves web_search open after untrusted content, and search queries go to public SearXNG instances by default
- Severity 4/10, Confidence 7/10, type: security / privacy (prompt-injection exfiltration channel)
- `src/tools/loop.zig:1237-1250` (`gateReason` gates only `fetch_url` to a non-allowed URL and `mcp__*`), `src/tools/builtins.zig:18` (`web_search` is `.free = true`: never asks, even in manual mode), `src/tools/engines.zig:15-16` (`public: bool = true`), `src/tools/searx_public.zig:1-4` (instances from searx.space, run by anyone), `src/tools/loop.zig:398-413` + `src/tools/prefetch.zig:156-179` (the speculative search fires from the thinking stream with no taint check)
- Once a turn is tainted, the gate stops the two obvious exfiltration paths, but a web page can still tell the model to "search for" a string that contains whatever the conversation holds (a file read earlier, the user's message). That query leaves the machine to the configured engine and, when the primary engines fail, to an anonymous public SearXNG operator. The default `public: true` also means ordinary private queries reach those operators without the user opting in. Either gate `web_search` on a tainted turn when the query is not a substring of the user's own message, or at least default `public` to false and say in the settings UI where queries go. Why is `web_search` exempt when `fetch_url` with a search-engine URL would be gated?

#### X2. Approval bookkeeping: a global "always" set wiped wholesale, a spin lock, and a timeout that counts sleeps, not time
- Severity 2/10, Confidence 8/10, type: design / correctness (minor)
- `src/tools/approvals.zig:55-59` (at 4096 entries every conversation's "always" choices are dropped at once), `:16-18` (`take` busy-spins on an atomic mutex with no back-off or yield), `:96-106` (`waited += 50` per loop, so a slow `tick` callback or scheduler delay stretches the 10-minute timeout without bound), `:75-83` (`register` stores the caller's `id`, `conversation` and `name` slices without copying them; correct only because every caller frees them after `drop`, which nothing documents)
- None of these is dangerous today (losing an "always" only causes an extra prompt), but the comment at `:13` admits a /v1 turn adds one key per id, so a busy server will keep wiping real users' choices. An LRU, or keying /v1 turns separately, fixes that; measuring the deadline against a clock fixes the timeout; a `std.Thread.Mutex` (or the Io mutex the rest of the server uses) replaces the spin.

#### X3. `runInto` is a 400-line state machine with five hand-copied "close the turn" tails
- Severity 3/10, Confidence 8/10, type: maintainability / latent correctness
- `src/tools/loop.zig:383-790` (one function: `cut`, `finishing`, `streamable`, `doomed`, `dropped`, `dropped_text`, `real_client`, `any_repeat`, `pending` interact), the tails at `:551-572`, `:585-605`, `:704-716`, `:740-790` (each rebuilds segs, picks `beforeOpenCall`/`beforeCalls`, sets `kv_ahead`/`ids_steps`/`truncated`, then `closeThink`)
- Every exit must leave `o.ids` as a prefix the session can reuse, answer every call the reply holds, and set `kv_ahead` correctly; each tail does that slightly differently (`kv_ahead = true` unconditionally at `:566`, `keep < r.ids.len` at `:601` and `:710`). The tests (`loop_test.zig`, `loop_limit_test.zig`) cover many paths, but a new flag has to be threaded through all five by hand, and that is how the `ContextTooLong`, dropped-call and doom-loop special cases accumulated. One `closeTurn(segs, keep, why)` helper and an explicit enum for the end reason would make the invariants checkable in one place. The doom-loop event at `:681` also formats `p.name` into JSON with `{s}` (safe only because built-in names are plain ASCII).

### Y. run_code workspace quota and warm shells (second pass)

#### Y1. The workspace quota is enforced by re-walking the whole workspace on the host every 50 ms, and 100k entries mark it full forever
- Severity 4/10, Confidence 7/10, type: performance / design (host-side work the sandbox can trigger)
- `src/tools/warm.zig:1276-1290` and `src/tools/sandbox.zig:356-392` (every 50 ms: `ws.snapshotCut` of the workspace), `src/tools/sandbox_files.zig:71-106` (one `openat` + `fstat` + path dup per file, up to `max_walk` = 100,000 entries at `:19`), `:109-115` (`usage` returns `maxInt` when the walk was cut)
- Each check opens and stats every file under the workspace, in an arena, on the server's thread, so the cost is not charged to the sandbox's cgroup CPU budget. A guest that creates tens of thousands of small files (any `npm install`, a Python venv) turns each 50 ms tick into a full tree walk that runs back to back (`next_check` is set before the walk, so a 300 ms walk is followed immediately by the next). Past 100,000 entries the walk is cut and `usage` reports the workspace as full: from then on every run starts with `RLIMIT_FSIZE` 0 and cannot write a byte, with no message that says why. Sizes are apparent sizes (`st.size`), so one sparse file has the same effect. Why not a size-limited filesystem for the workspace (`bwrap --size` on a tmpfs, a loop-mounted image, or XFS/ext4 project quotas), which the kernel enforces with no polling?

#### Y2. The warm spare shell is bound to the conversation that already has a shell, and the pool's hit counter always equals runs
- Severity 2/10, Confidence 6/10, type: design / metrics
- `src/tools/warm.zig:271-276` (`refillSpareLocked(key, work, …)` binds the spare to the caller's workspace), `:336-367` (`prepare` refills it for a conversation that just got, or already had, its own live shell), `:416-427` (a spare is promoted only when `sameWork(work, sp.work)`), `:438-440` (`p.runs += 1; p.hits += 1;` unconditionally, also after a synchronous spawn at `:428-433`), `:36` (the field's comment says hits excludes spawns)
- The module comment (`:3-5`) says the spare hides the spawn of a new shell, but a spare launched with conversation A's workspace can only be promoted for A, which already has a live shell; it serves only when A's shell has died, which the died path at `:451-463` already handles with an async respawn. Meanwhile it holds a scope, a bwrap and a bash, and counts toward `max_live + 1`. Either spawn the spare unbound and bind the workspace at promotion (a bind mount cannot be added later, so this needs a mount namespace trick or a per-conversation spare), or drop it. The `hits` counter that `/zinc/status` (`src/server/http.zig:1592`) reports is always equal to `runs`, so the warm hit rate it implies is always 100%.

### Z. Engine MoE path and disk state cache (second pass)

#### Z1. Environment variables read with getenv on every decode step in hot paths
- Severity 2/10, Confidence 8/10, type: performance
- `src/engine/moe.zig:587` (`ZINC_EXPERT_PARTS` read in `bpStep`, i.e. once per MoE layer per decoded token on the bitplane path), `src/engine/attn.zig:234` (`ZINC_IDX_SEQ` read on every `batched` call)
- B3/B4 already cover the env surface and the racy lazy caches; these two are the uncached kind. `getenv` is a linear scan of `environ` with a string compare per entry, so each call costs on the order of a microsecond in a 200-variable environment, times 40 layers per token, on the latency-critical decode path, for a value that cannot change. The neighbouring knobs (`bf16_down`, `route_bias_env`) are at least cached. Read them once at startup like the rest should be.

#### Z2. The on-disk state cache is renamed into place without fsync and has no content checksum
- Severity 3/10, Confidence 6/10, type: robustness / silent corruption
- `src/engine/disk_cache.zig:69-112` (write to `.new`, close, `rename`; no `f.sync`), `:184-195` (load checks magic, version, variant, layer count, token count and the token prefix, but not the KV/GDN payload)
- After a crash or power loss shortly after a save, a journaling filesystem can persist the rename and the header while the data blocks are still unwritten (zeros) or stale: the header and token list still match, so `fill` loads a zeroed or partial KV/recurrent state and the model generates from it without any error, until the file is pruned. `conv_store.zig:90`/`:203` does fsync its files, so the project already accepts the cost for conversations. Either `sync` before the rename (one call per save, and saves are already off the hot path via `disk_saver`), or store a 64-bit hash of the payload in the header and verify it on load, which also catches bit rot.

### AA. UI diagram and attachment rendering (second pass)

#### AA1. Rendered Mermaid SVG goes into the DOM with innerHTML and no sanitiser, unlike every other SVG path
- Severity 2/10, Confidence 7/10, type: security hardening (defence in depth against XSS)
- `ui/apps/chat/src/lib/components/app/content/MarkdownContent/markdown-diagrams.ts:73` (`node.innerHTML = svg` with pele's output), compare `:108` and `MarkdownContent.svelte:88`, `:376` (raw SVG and the Mermaid preview both pass `sanitizeSvg`, DOMPurify)
- The Mermaid source is model output, and model output can be steered by a web page the model read. Whether this is exploitable depends entirely on the pinned renderer `pele@1.13.0` escaping every label, title and link in every diagram type. I checked: hostile `<img onerror>`, `<script>`, attribute-breaking quotes and `click ... "javascript:"` are all escaped in flowchart and sequence diagrams (rendered with the published package in Node), so I found no live XSS. But the app's CSP allows inline script (P1), so a single escaping bug in a less-used diagram type, or in a pele upgrade, becomes script execution in the page that holds the API key. One `sanitizeSvg(svg)` call here (as the preview path at `:376` already does for the same SVG) closes that for the cost of one DOMPurify pass per diagram.

#### AA2. Clicking an attached image opens it in a new tab, which fails for fresh (data: URL) attachments, and the comment says it opens a slideshow
- Severity 1/10, Confidence 5/10, type: UI bug / misleading comment
- `ui/apps/chat/src/lib/components/app/content/MarkdownContent/MarkdownContent.svelte:334-345` (comment: "opens the conversation's slideshow at it"; code: `window.open(attachment.base64Url, '_blank', 'noopener')`), `ui/apps/chat/src/lib/stores/chat/index.svelte.ts:280` (a just-attached image's `base64Url` is `f.preview`), `ui/apps/chat/src/lib/stores/conversations/index.svelte.ts:44` (stored ones are `./zinc/files/<id>`)
- Chromium and Firefox refuse page-initiated top-level navigation to `data:` URLs, so if `f.preview` is a data URL (assumed from the field name `base64Url`; not verified in a browser) the click does nothing until the conversation is reloaded from the store. Either open a blob URL, or implement the slideshow the comment describes; at minimum make the comment match the code.

### AB. CLI chat client and project instructions (second pass)

#### AB1. `zn chat` remote client: tool fallback keyed on an error-message substring, hand-built JSON, a one-read status check
- Severity 2/10, Confidence 7/10, type: fragility / correctness (minor)
- `src/cli/chat/remote.zig:136-146` (`reply` retries without tools only if the server's error text contains "context limit"), `:170-175` (`approve` formats `conversation`, `id` and `decision` into JSON with `{s}`, unescaped; `conversation` can be a resumed stored id), `:176-179` (one `read` into 512 bytes, then `n < 12` is a failure: a short first segment reports "the server refused the tool decision" for a decision the server accepted), `:217-221` (`replaceRangeAssumeCapacity(0, …)` per SSE event: a memmove of the whole buffer for every event), `src/cli/chat/instructions.zig:57-60` (`exists` then `openFile`: the FIFO guard is check-then-open, so a FIFO swapped in between blocks `zn chat` at start; `O_NONBLOCK` on the open avoids it)
- Each is small. The substring coupling is the one most likely to break: reword the server's context-limit message (`src/engine/kv_room.zig` refusal text) and `zn chat` against a small-context server fails every turn instead of falling back. A machine-readable error code in the error object would decouple them. Everything else in this client (stream parsing, tool events, the stable conversation id, the instruction files' containment by real path) reads correctly.

Also read in this pass with no finding: `src/cli/telemetry.zig` command allow-list (matches `main.zig`'s dispatch exactly, checked by script), `src/engine/checkpoint.zig` safetensors header handling (overflow and empty-shape tests at `:265-310`), `src/gpu/vision.cu` (`vg_pos`, `vg_rope`, `vg_attn_ref`: bounds and online-softmax correction are right).

## Coverage

Read closely (most functions, with call sites followed): `build.zig`, `justfile`, `install.sh`, `.github/workflows/*`, `scripts/*`, `tools/test_runner/runner.zig`; `src/server/` access, http request parsing, settings/admin/MCP APIs, conv_store, capture, scheduler (locking and loop), decode (batched path), conv_live; `src/tools/` web/SSRF, sandbox + seccomp, the whole MCP client (mcp, mcp_http, mcp_stdio, mcp_rpc, mcp_manager), approvals, guard, loop.zig (runInto, gate, callOne), warm.zig (pool, execShell), sandbox_files; `src/engine/` moe.zig, bpx.zig (check/attach/quant), session.zig reuse, disk_cache save/load; `src/cli/chat/remote.zig`, `src/cli/chat/instructions.zig`, telemetry command list, `src/engine/checkpoint.zig`, `src/gpu/vision.cu`, zipr, pdf (index arithmetic), mcp_secrets; `src/tok/sampler.zig`, `pretok.zig` (header), `grammar_constraint.zig` (header); `src/zir/` sign, manifest validation, pull/verify hashing; `src/cpu/` kern, barrier, ISA tables; `src/engine/` pool, qch, kv_room, batch_dev (landGdn), parts of session and spec; `src/kv/pages.zig` (assign/take); `src/gpu/cuda_hal.c` (symbol loading, launch); `src/eval/gate.zig` and dataset sizes; UI rendering/sanitisation and branding assets; all of `docs/` at the status/decision level.

Skimmed or sampled (patterns grepped across the tree, not read line by line): the rest of `src/engine/` (243 files, ~85k lines: prefill, attention, xcache, MTP/drafter, compaction, vision), CUDA/Vulkan/HIP/Metal kernels (`matvec*.cu`, `src/gpu/vk/*.comp`, Metal shaders), quantisation/GPTQ (`src/quant`, `src/engine/gptq*.zig`), the tokenizer and grammar internals, the CLI (`src/cli`), telemetry, Windows code, the Svelte UI beyond rendering and branding.

Not possible here: running anything on a GPU (no device), running the macOS/Windows/ARM builds, measuring throughput or KL on the real model (no weights), checking the PTX against `nvcc` output (no CUDA toolkit).

Whole-tree mechanical checks that were run: `catch {}` and `catch unreachable` census; `ZINC_*` variable census and code/doc drift; mutable-global census; unreferenced-function scan (M2); comment-reference scan (L1-L3); every `src/...` path cited in this file checked to exist.

Second pass (after the first set of issues): `src/cpu/gemv_q4_avx512.c`, `gemv_q8_avx512.c`, `gemv_tcq_avx512.c`, `act64.h` read in full (lane mapping and overflow bounds of the `dpbusd` sums checked by hand); `src/kv/spill.zig`, `src/kv/store.zig`, `src/mem/mem.zig` in full; `src/sys/shutdown.zig` signal path (self-pipes are non-blocking on Linux/macOS); `src/engine/session.zig` prompt-reuse logic (`convRestore`, `imagesMatch`, `reuse`, lines 224-355); `src/engine/disk_cache.zig` load path (every length checked before use); `src/engine/walk.zig` spill; `src/engine/gpu.zig` globals and PTX parameter parser; a sample of `src/gpu/matvec.cu` kernels; `src/quant/quant_bp3.c` f16 conversion; `src/cli/telemetry.zig` scrubbing; the UI's API-key storage and settings sync. Whole-tree: an import-graph reachability scan from `src/main.zig` (O4), a module-header census (O5), a test-placement census (O6), and the per-file inventory in the appendix.

Also read in the second pass: allocation and failure paths of `src/gpu/vulkan_buf.c`, `vulkan_kern.c`, `metal_hal.c`, `hip_hal.c` (R1-R3); `src/engine/defer_run.zig` worker shutdown (correct: the stop flag is published by the release on `epoch`); `src/cli/service.zig` unit-file quoting (correct); `src/tok/bpe.zig` decode, heap merge loop and `tokenizer.json` loader (S1-S2); `src/cli/launch.zig` config generation (T1-T3); `src/tools/files.zig` name/path cleaning and `src/tools/beneath.zig` (U1); `src/engine/config.zig` validation, `src/server/conv_api.zig` query decoding, `src/server/conv_store.zig:381` id validation (all correct); `src/engine/prefix_cache.zig` match, `src/engine/disk_saver.zig` hand-off (correct); `src/tools/web.zig` fetch loop (V1).

Still not read line by line: most of `src/engine/` beyond the files named above, the Vulkan/HIP/Metal shaders, most of `src/cli/`, and most Svelte components. The appendix lists every source file with its size and mechanical flags so the remaining reading can be split up.

Notes recorded as findings but not bugs (no issue filed): F2, I5, P2, Q1.

## Issues

One GitHub issue per finding (F2, I5, P2 and Q1 are notes, not filed): A1 #99 · A2 #100 · A3 #101 · A4 #102 · A5 #103 · A6 #104 · B1 #105 · B2 #106 · B3 #107 · B4 #108 · B5 #109 · B6 #110 · B7 #111 · B8 #112 · B9 #113 · B10 #114 · B11 #115 · C1 #116 · C2 #117 · C3 #118 · C4 #119 · C5 #120 · D1 #121 · D2 #122 · D3 #123 · D4 #124 · D5 #125 · D6 #126 · E1 #127 · E2 #128 · E3 #129 · E4 #130 · E5 #131 · E6 #132 · F1 #133 · G1 #134 · G2 #135 · G3 #136 · G4 #137 · H1 #138 · H2 #139 · H3 #140 · H4 #141 · H5 #142 · H6 #143 · H7 #144 · H8 #145 · H9 #146 · I1 #147 · I2 #148 · I3 #149 · I4 #150 · J1 #151 · J2 #152 · J3 #153 · J4 #154 · K1 #155 · K2 #156 · K3 #157 · K4 #158 · K5 #159 · K6 #160 · L1 #161 · L2 #162 · L3 #163 · L4 #164 · L5 #165 · M1 #166 · M2 #167 · N1 #168 · N2 #169 · N3 #170 · O1 #171 · O2 #172 · O3 #173 · O4 #174 · O5 #175 · O6 #176 · P1 #177 · R1 #178 · R2 #179 · R3 #180 · S1 #181 · S2 #182 · T1 #183 · T2 #184 · T3 #185 · U1 #186 · V1 #187 · W1 #188 · W2 #189 · W3 #190 · W4 #191 · W5 #192 · X1 #193 · X2 #194 · X3 #195 · Y1 #196 · Y2 #197 · Z1 #198 · Z2 #199 · AA1 #200 · AA2 #201 · AB1 #202

## Appendix: every source file

Mechanical per-file census (`src/`, excluding `testdata`). header: the file starts with a comment. Flags count `catch unreachable`/`orelse unreachable`, `catch {}`, top-level `var`, `threadlocal`, and environment reads.

| file | lines | header | tests | mechanical flags |
|---|---|---|---|---|
| `src/bench_conv.zig` | 96 | y | 0 | catch{}×2 |
| `src/bench_gptq.zig` | 67 | y | 0 | env×2 |
| `src/bench_grammar.zig` | 177 | y | 0 |  |
| `src/bench_indexer.zig` | 96 | y | 0 |  |
| `src/bench_kv_pages.zig` | 108 | y | 0 | env×1 |
| `src/bench_lm_head.zig` | 74 | n | 0 |  |
| `src/bench_lowram.zig` | 283 | y | 0 | catch{}×4 globals×1 env×2 |
| `src/bench_ple.zig` | 94 | y | 0 |  |
| `src/bench_ple_stream.zig` | 295 | y | 0 | globals×3 |
| `src/bench_sampler.zig` | 33 | y | 0 |  |
| `src/bench_vision.zig` | 113 | y | 0 |  |
| `src/bench_weight_error.zig` | 115 | y | 0 |  |
| `src/bench_xq.zig` | 363 | y | 0 | globals×4 env×4 |
| `src/cli/alloc.zig` | 221 | y | 2 |  |
| `src/cli/alloc_test.zig` | 99 | y | 2 | unreachable×1 |
| `src/cli/autostart.zig` | 174 | y | 4 |  |
| `src/cli/calib.zig` | 98 | n | 0 |  |
| `src/cli/calib_conv.zig` | 161 | y | 1 |  |
| `src/cli/calib_gen.zig` | 229 | y | 2 |  |
| `src/cli/chat.zig` | 960 | y | 6 | catch{}×6 env×1 |
| `src/cli/chat/agent_turn.zig` | 621 | y | 7 | catch{}×1 |
| `src/cli/chat/chat_test.zig` | 766 | y | 13 |  |
| `src/cli/chat/commands.zig` | 242 | y | 4 |  |
| `src/cli/chat/convo.zig` | 274 | y | 2 |  |
| `src/cli/chat/ctl_chat_test.zig` | 125 | y | 2 | globals×1 |
| `src/cli/chat/diag.zig` | 112 | y | 1 | catch{}×2 |
| `src/cli/chat/display.zig` | 572 | y | 9 | catch{}×8 |
| `src/cli/chat/editor.zig` | 404 | y | 6 |  |
| `src/cli/chat/files.zig` | 108 | y | 3 |  |
| `src/cli/chat/headless.zig` | 583 | y | 7 | catch{}×7 |
| `src/cli/chat/history.zig` | 88 | y | 1 | catch{}×2 |
| `src/cli/chat/instructions.zig` | 530 | y | 8 |  |
| `src/cli/chat/keys.zig` | 234 | y | 2 |  |
| `src/cli/chat/live.zig` | 257 | y | 7 |  |
| `src/cli/chat/loop.zig` | 311 | y | 3 | catch{}×2 |
| `src/cli/chat/notify.zig` | 114 | y | 1 | catch{}×2 env×7 |
| `src/cli/chat/pty.zig` | 77 | y | 1 |  |
| `src/cli/chat/remote.zig` | 535 | y | 6 | unreachable×1 |
| `src/cli/chat/remote_info.zig` | 51 | y | 0 |  |
| `src/cli/chat/render.zig` | 657 | y | 10 |  |
| `src/cli/chat/repl.zig` | 460 | y | 0 | catch{}×1 |
| `src/cli/chat/saved.zig` | 197 | y | 0 |  |
| `src/cli/chat/stats.zig` | 82 | y | 3 | catch{}×2 env×1 |
| `src/cli/chat/term.zig` | 395 | y | 6 | catch{}×13 globals×1 env×2 |
| `src/cli/chat/text.zig` | 248 | y | 4 |  |
| `src/cli/chat/tools.zig` | 197 | y | 4 |  |
| `src/cli/chat/turn.zig` | 461 | y | 2 | catch{}×1 |
| `src/cli/chat/view.zig` | 108 | y | 1 |  |
| `src/cli/chat/wrap.zig` | 91 | y | 2 |  |
| `src/cli/cli_io.zig` | 203 | y | 3 |  |
| `src/cli/coldread_bench.zig` | 367 | y | 0 | catch{}×1 env×1 |
| `src/cli/compile.zig` | 324 | y | 0 |  |
| `src/cli/compile_report.zig` | 134 | y | 0 | catch{}×1 |
| `src/cli/compile_steps.zig` | 137 | y | 0 | catch{}×4 |
| `src/cli/compile_test.zig` | 326 | n | 8 |  |
| `src/cli/conv_setup.zig` | 90 | y | 1 |  |
| `src/cli/ctl.zig` | 248 | y | 2 | catch{}×1 |
| `src/cli/defer_bench.zig` | 97 | y | 0 |  |
| `src/cli/dma_bench.zig` | 128 | y | 0 | catch{}×1 |
| `src/cli/doctor.zig` | 546 | y | 5 | env×5 |
| `src/cli/doctor_check.zig` | 282 | y | 4 |  |
| `src/cli/doctor_gpu.zig` | 156 | y | 0 |  |
| `src/cli/doctor_mac.zig` | 53 | y | 0 |  |
| `src/cli/doctor_resid.zig` | 100 | y | 2 | env×1 |
| `src/cli/draft_dump.zig` | 234 | y | 1 |  |
| `src/cli/eval.zig` | 338 | y | 3 | catch{}×2 |
| `src/cli/eval_bench.zig` | 201 | y | 2 |  |
| `src/cli/eval_check.zig` | 188 | y | 1 |  |
| `src/cli/expert_bench.zig` | 201 | y | 0 |  |
| `src/cli/expert_decode.zig` | 227 | y | 3 | env×1 |
| `src/cli/friendly.zig` | 211 | y | 5 |  |
| `src/cli/fsinfo.zig` | 104 | y | 2 |  |
| `src/cli/gate.zig` | 323 | y | 0 | catch{}×1 globals×1 env×1 |
| `src/cli/gate_check.zig` | 142 | y | 1 |  |
| `src/cli/gate_report.zig` | 172 | y | 0 |  |
| `src/cli/gate_test.zig` | 433 | y | 7 | unreachable×2 |
| `src/cli/gen.zig` | 829 | n | 7 | catch{}×2 env×7 |
| `src/cli/gpu_bench.zig` | 83 | y | 0 | env×2 |
| `src/cli/gpu_opt.zig` | 448 | n | 6 | catch{}×7 globals×7 env×3 |
| `src/cli/hclient.zig` | 73 | y | 1 |  |
| `src/cli/kld.zig` | 1224 | n | 10 | unreachable×1 catch{}×1 globals×2 env×6 |
| `src/cli/kld_domains.zig` | 259 | y | 1 | catch{}×1 |
| `src/cli/kld_paired.zig` | 327 | y | 0 |  |
| `src/cli/kld_paired_test.zig` | 580 | y | 9 | unreachable×6 |
| `src/cli/kld_topk.zig` | 317 | y | 0 | env×1 |
| `src/cli/kld_topk_test.zig` | 143 | y | 4 | unreachable×1 |
| `src/cli/kld_xsens.zig` | 165 | y | 1 |  |
| `src/cli/ktune_run.zig` | 45 | y | 1 | env×1 |
| `src/cli/launch.zig` | 793 | n | 7 | catch{}×4 env×5 |
| `src/cli/load.zig` | 801 | n | 10 | catch{}×3 globals×7 env×8 |
| `src/cli/load_tier.zig` | 51 | y | 0 | env×3 |
| `src/cli/long_bench.zig` | 289 | y | 0 | env×2 |
| `src/cli/long_bench_disk.zig` | 71 | y | 0 | globals×1 |
| `src/cli/long_bench_gpu.zig` | 234 | y | 0 |  |
| `src/cli/metal_bench.zig` | 137 | y | 0 |  |
| `src/cli/metal_check.zig` | 326 | y | 1 |  |
| `src/cli/metal_check_trunk.zig` | 104 | y | 0 |  |
| `src/cli/mix_bench.zig` | 117 | y | 1 | catch{}×1 |
| `src/cli/mtp_accept.zig` | 184 | y | 1 |  |
| `src/cli/mtp_bench.zig` | 185 | y | 0 | env×1 |
| `src/cli/mtp_tune.zig` | 394 | y | 4 |  |
| `src/cli/perf.zig` | 281 | y | 2 |  |
| `src/cli/perf_env.zig` | 225 | y | 2 |  |
| `src/cli/perf_hist.zig` | 384 | y | 5 | catch{}×1 |
| `src/cli/perf_suite.zig` | 215 | y | 0 |  |
| `src/cli/perf_test.zig` | 44 | y | 1 |  |
| `src/cli/pf_bench.zig` | 463 | y | 0 | catch{}×1 env×7 |
| `src/cli/pick_bench.zig` | 196 | y | 1 | catch{}×1 |
| `src/cli/plan.zig` | 308 | y | 7 | env×2 |
| `src/cli/ple_extract.zig` | 201 | y | 0 | catch{}×2 globals×1 |
| `src/cli/ple_extract_test.zig` | 46 | y | 1 | unreachable×1 |
| `src/cli/prefetch_bench.zig` | 196 | y | 1 |  |
| `src/cli/pull.zig` | 209 | n | 5 | catch{}×1 |
| `src/cli/pull_mtp.zig` | 236 | y | 5 | catch{}×2 |
| `src/cli/qch_train.zig` | 677 | y | 3 |  |
| `src/cli/quant.zig` | 228 | n | 1 | catch{}×2 |
| `src/cli/quant_gptq.zig` | 627 | n | 4 | catch{}×1 env×1 |
| `src/cli/recycle_bench.zig` | 63 | y | 1 | catch{}×1 |
| `src/cli/round_bench.zig` | 307 | y | 0 | catch{}×1 env×9 |
| `src/cli/rows_bench.zig` | 213 | y | 0 | catch{}×1 globals×1 env×3 |
| `src/cli/rss_check.zig` | 202 | y | 3 |  |
| `src/cli/running.zig` | 278 | y | 4 | catch{}×2 env×4 |
| `src/cli/serve.zig` | 907 | n | 8 | catch{}×11 globals×3 env×11 |
| `src/cli/serve_cancel_test.zig` | 180 | y | 1 | catch{}×1 |
| `src/cli/serve_conv_test.zig` | 161 | y | 1 |  |
| `src/cli/serve_prefix_test.zig` | 105 | y | 1 |  |
| `src/cli/serve_stop_test.zig` | 187 | y | 1 | catch{}×1 |
| `src/cli/service.zig` | 252 | y | 6 | catch{}×1 env×2 |
| `src/cli/setup.zig` | 490 | y | 8 | catch{}×4 env×2 |
| `src/cli/setup_steps.zig` | 100 | y | 1 |  |
| `src/cli/setup_web.zig` | 36 | y | 0 |  |
| `src/cli/share_bench.zig` | 654 | y | 7 | catch{}×2 |
| `src/cli/startup_ui.zig` | 431 | y | 5 | catch{}×52 env×1 |
| `src/cli/step_bench.zig` | 454 | y | 1 | catch{}×1 globals×1 env×11 |
| `src/cli/step_hits.zig` | 216 | y | 0 | env×2 |
| `src/cli/step_modes.zig` | 107 | y | 0 | catch{}×1 env×1 |
| `src/cli/step_rounds.zig` | 65 | y | 0 |  |
| `src/cli/telemetry.zig` | 2062 | y | 21 | catch{}×11 globals×14 env×4 |
| `src/cli/texts.zig` | 88 | y | 2 |  |
| `src/cli/tokenize.zig` | 77 | n | 2 |  |
| `src/cli/vision_check.zig` | 95 | y | 0 |  |
| `src/cli/vram_bench.zig` | 89 | y | 0 | catch{}×1 |
| `src/cli/vram_knobs.zig` | 115 | y | 1 | globals×1 env×2 |
| `src/cli/vram_users.zig` | 212 | y | 4 |  |
| `src/cli/wizard.zig` | 605 | n | 7 | catch{}×1 |
| `src/cli/xcache_bench.zig` | 252 | y | 0 | catch{}×1 globals×4 |
| `src/cli/xhot_bench.zig` | 281 | y | 0 | catch{}×1 |
| `src/cli/xladder.zig` | 766 | y | 1 |  |
| `src/cli/xpf_bench.zig` | 338 | y | 0 | globals×3 env×6 |
| `src/cli/xtier_bench.zig` | 87 | y | 0 | catch{}×1 |
| `src/cli/xtier_bench_test.zig` | 10 | n | 1 |  |
| `src/cli/xtier_kl.zig` | 75 | y | 0 | catch{}×1 |
| `src/cli/xtier_kl_test.zig` | 11 | n | 1 |  |
| `src/cli/zir.zig` | 204 | y | 1 | unreachable×1 |
| `src/cli/zir_publish.zig` | 131 | y | 0 |  |
| `src/cli/zir_pull.zig` | 150 | y | 4 | env×1 |
| `src/config.zig` | 105 | n | 1 | catch{}×3 env×3 |
| `src/cpu/act64.h` | 29 | y | 0 |  |
| `src/cpu/barrier.zig` | 122 | n | 1 |  |
| `src/cpu/gemm_bpx_avx512.c` | 183 | y | 0 |  |
| `src/cpu/gemm_zen5.S` | 474 | y | 0 |  |
| `src/cpu/gemv_avx2.c` | 412 | y | 0 |  |
| `src/cpu/gemv_bp2_avx512.c` | 133 | n | 0 |  |
| `src/cpu/gemv_bp2_zen5.S` | 330 | y | 0 |  |
| `src/cpu/gemv_bp3_avx512.c` | 132 | n | 0 |  |
| `src/cpu/gemv_bp3_zen5.S` | 369 | y | 0 |  |
| `src/cpu/gemv_neon.c` | 36 | y | 0 |  |
| `src/cpu/gemv_neon_dot.c` | 10 | y | 0 |  |
| `src/cpu/gemv_neon_i8mm.c` | 10 | y | 0 |  |
| `src/cpu/gemv_q4_avx512.c` | 130 | n | 0 |  |
| `src/cpu/gemv_q4_zen5.S` | 267 | y | 0 |  |
| `src/cpu/gemv_q8_avx512.c` | 101 | y | 0 |  |
| `src/cpu/gemv_split_avx512.c` | 98 | y | 0 |  |
| `src/cpu/gemv_tcq_avx512.c` | 79 | n | 0 |  |
| `src/cpu/kern.zig` | 271 | y | 2 | globals×1 env×1 |
| `src/cpu/kern_bench.zig` | 81 | y | 0 |  |
| `src/cpu/kern_test.zig` | 335 | y | 9 | env×1 |
| `src/cpu/neon_body.h` | 255 | y | 0 |  |
| `src/cpu/zen5_test.zig` | 108 | y | 1 |  |
| `src/e2e_gpu_test.zig` | 104 | y | 3 |  |
| `src/e2e_test.zig` | 607 | y | 9 | catch{}×2 |
| `src/embed/bert.zig` | 724 | y | 3 |  |
| `src/embed/embed.zig` | 25 | y | 0 | globals×1 |
| `src/embed/lazy.zig` | 115 | y | 2 |  |
| `src/embed/wordpiece.zig` | 402 | y | 4 |  |
| `src/engine/attn.zig` | 1082 | n | 3 | globals×3 env×2 |
| `src/engine/attn_dev.zig` | 1220 | y | 2 | catch{}×1 globals×17 env×4 |
| `src/engine/attn_dev_test.zig` | 1293 | y | 18 | globals×1 env×1 |
| `src/engine/attn_fit.zig` | 210 | y | 5 | globals×2 |
| `src/engine/autoround.zig` | 336 | y | 0 |  |
| `src/engine/awq.zig` | 127 | y | 0 |  |
| `src/engine/batch.zig` | 179 | y | 1 |  |
| `src/engine/batch_dev.zig` | 675 | y | 1 | globals×1 env×1 |
| `src/engine/batch_dev_test.zig` | 628 | y | 8 | catch{}×2 |
| `src/engine/batch_pp.zig` | 119 | y | 0 |  |
| `src/engine/batch_pp_test.zig` | 87 | y | 1 |  |
| `src/engine/batch_round.zig` | 540 | y | 0 | catch{}×2 |
| `src/engine/bounds_test.zig` | 79 | y | 4 |  |
| `src/engine/bpx.zig` | 874 | y | 6 | catch{}×1 globals×1 |
| `src/engine/calib.zig` | 171 | y | 1 |  |
| `src/engine/chain_test.zig` | 116 | y | 1 |  |
| `src/engine/checkpoint.zig` | 347 | n | 4 | threadlocal×1 |
| `src/engine/ckpt_test.zig` | 360 | y | 9 | catch{}×1 globals×1 |
| `src/engine/config.zig` | 454 | n | 8 |  |
| `src/engine/constrained.zig` | 146 | y | 0 |  |
| `src/engine/constrained_test.zig` | 88 | n | 1 |  |
| `src/engine/conv_file.zig` | 235 | y | 0 |  |
| `src/engine/conv_store.zig` | 246 | y | 0 | unreachable×1 catch{}×9 globals×1 |
| `src/engine/conv_test.zig` | 343 | y | 10 |  |
| `src/engine/defer.zig` | 246 | y | 1 | env×2 |
| `src/engine/defer_round_test.zig` | 217 | y | 4 |  |
| `src/engine/defer_rows.zig` | 120 | y | 0 |  |
| `src/engine/defer_run.zig` | 430 | y | 4 |  |
| `src/engine/defer_test.zig` | 132 | y | 4 |  |
| `src/engine/descr.zig` | 92 | y | 1 |  |
| `src/engine/determinism_test.zig` | 469 | y | 11 | globals×11 |
| `src/engine/devstep.zig` | 1796 | y | 2 | globals×10 env×18 |
| `src/engine/dflash.zig` | 1180 | y | 4 | unreachable×1 catch{}×4 env×1 |
| `src/engine/dflash_test.zig` | 454 | y | 6 | env×1 |
| `src/engine/diag.zig` | 28 | n | 1 | threadlocal×2 |
| `src/engine/disk_cache.zig` | 464 | y | 3 | catch{}×5 globals×1 |
| `src/engine/disk_saver.zig` | 434 | y | 3 | catch{}×3 globals×1 |
| `src/engine/draft_vocab.zig` | 138 | y | 1 | env×1 |
| `src/engine/drafter.zig` | 733 | y | 4 |  |
| `src/engine/filemap.zig` | 378 | y | 5 | catch{}×4 globals×6 env×1 |
| `src/engine/fused_q_test.zig` | 968 | y | 12 |  |
| `src/engine/gdn.zig` | 147 | n | 0 |  |
| `src/engine/gdn_round.zig` | 198 | y | 0 | globals×1 env×1 |
| `src/engine/gdn_round_bench.zig` | 95 | y | 1 | env×1 |
| `src/engine/gdn_round_test.zig` | 86 | y | 2 |  |
| `src/engine/gdn_tree.zig` | 137 | y | 1 |  |
| `src/engine/gdn_tree_bench.zig` | 95 | y | 1 | env×1 |
| `src/engine/gdn_tree_test.zig` | 173 | y | 1 |  |
| `src/engine/gen_limit.zig` | 149 | y | 3 | globals×2 |
| `src/engine/golden_test.zig` | 210 | n | 3 |  |
| `src/engine/gptaq.zig` | 136 | y | 0 |  |
| `src/engine/gptaq_test.zig` | 88 | n | 1 |  |
| `src/engine/gptq.zig` | 193 | y | 0 |  |
| `src/engine/gptq_grid.zig` | 306 | y | 0 | globals×1 |
| `src/engine/gptq_grid_test.zig` | 124 | n | 3 |  |
| `src/engine/gptq_layer.zig` | 1174 | y | 0 |  |
| `src/engine/gptq_layer_test.zig` | 929 | n | 17 |  |
| `src/engine/gptq_probe.zig` | 235 | y | 0 | env×1 |
| `src/engine/gptq_test.zig` | 245 | n | 3 |  |
| `src/engine/gpu.zig` | 3256 | n | 13 | unreachable×4 catch{}×5 globals×18 env×22 |
| `src/engine/gpu_prec.zig` | 253 | y | 1 | globals×5 env×10 |
| `src/engine/gpu_prof.zig` | 131 | y | 0 | catch{}×3 globals×8 env×1 |
| `src/engine/gpu_test.zig` | 3595 | n | 59 | catch{}×1 env×7 |
| `src/engine/handoff.zig` | 132 | y | 0 | globals×1 env×1 |
| `src/engine/handoff_test.zig` | 65 | y | 2 |  |
| `src/engine/hyper.zig` | 65 | n | 0 |  |
| `src/engine/image.zig` | 374 | y | 9 |  |
| `src/engine/indexer.zig` | 440 | y | 4 |  |
| `src/engine/kld.zig` | 91 | y | 1 |  |
| `src/engine/ktune.zig` | 225 | y | 4 |  |
| `src/engine/kv_fit_test.zig` | 136 | y | 5 | globals×1 |
| `src/engine/kv_room.zig` | 361 | y | 0 | globals×6 threadlocal×1 |
| `src/engine/kv_room_test.zig` | 516 | y | 17 | globals×1 |
| `src/engine/kv_test.zig` | 369 | y | 6 |  |
| `src/engine/linalg.zig` | 205 | y | 2 | threadlocal×1 |
| `src/engine/long_cost.zig` | 122 | y | 2 |  |
| `src/engine/lowrank_head.zig` | 398 | y | 2 |  |
| `src/engine/mat.zig` | 283 | n | 2 | catch{}×3 |
| `src/engine/math.zig` | 144 | n | 2 |  |
| `src/engine/matmat.zig` | 160 | y | 1 |  |
| `src/engine/mlp_fork_test.zig` | 118 | y | 2 |  |
| `src/engine/model.zig` | 749 | n | 3 | unreachable×1 |
| `src/engine/model_fuzz.zig` | 200 | y | 9 | catch{}×2 |
| `src/engine/moe.zig` | 836 | n | 3 | globals×4 env×3 |
| `src/engine/mtp.zig` | 1113 | y | 7 | env×2 |
| `src/engine/mtp_x.zig` | 383 | y | 4 | env×1 |
| `src/engine/mv_gen.zig` | 92 | y | 0 |  |
| `src/engine/mv_spec.zig` | 240 | y | 3 | globals×1 |
| `src/engine/mv_spec_test.zig` | 273 | n | 9 |  |
| `src/engine/needle_test.zig` | 163 | y | 1 |  |
| `src/engine/offload.zig` | 277 | n | 2 |  |
| `src/engine/parity_gpu_test.zig` | 1287 | y | 10 |  |
| `src/engine/pf_attn.zig` | 834 | y | 0 | catch{}×1 env×5 |
| `src/engine/pf_attn_test.zig` | 588 | y | 11 | catch{}×1 env×1 |
| `src/engine/pf_prof.zig` | 84 | y | 0 | catch{}×2 globals×10 env×1 |
| `src/engine/pf_sel.zig` | 364 | y | 0 | catch{}×1 globals×1 env×1 |
| `src/engine/pf_sel_test.zig` | 76 | y | 1 |  |
| `src/engine/pf_warm.zig` | 191 | y | 0 | globals×2 env×1 |
| `src/engine/pf_warm_test.zig` | 347 | y | 7 | env×1 |
| `src/engine/pf_xcache.zig` | 183 | y | 1 | globals×2 env×1 |
| `src/engine/pf_xcache_test.zig` | 196 | y | 2 |  |
| `src/engine/placement.zig` | 740 | y | 15 | globals×7 env×10 |
| `src/engine/placement_keep_test.zig` | 70 | y | 2 | env×4 |
| `src/engine/placement_mac.zig` | 94 | y | 1 |  |
| `src/engine/ple.zig` | 464 | n | 0 | catch{}×1 globals×2 env×2 |
| `src/engine/ple_ahead.zig` | 94 | y | 0 |  |
| `src/engine/ple_cache.zig` | 271 | y | 2 | catch{}×2 |
| `src/engine/ple_cache_test.zig` | 190 | y | 4 | catch{}×2 |
| `src/engine/ple_direct.zig` | 56 | y | 0 | threadlocal×1 env×1 |
| `src/engine/ple_direct_test.zig` | 53 | y | 1 |  |
| `src/engine/ple_drop_test.zig` | 81 | y | 1 |  |
| `src/engine/ple_extract.zig` | 249 | y | 0 |  |
| `src/engine/ple_extract_test.zig` | 123 | y | 2 |  |
| `src/engine/ple_file.zig` | 156 | y | 1 |  |
| `src/engine/ple_gpu_test.zig` | 507 | y | 6 | env×2 |
| `src/engine/ple_hot.zig` | 55 | y | 0 |  |
| `src/engine/ple_out.zig` | 39 | y | 0 |  |
| `src/engine/ple_test.zig` | 279 | y | 5 |  |
| `src/engine/ple_warm.zig` | 125 | y | 0 |  |
| `src/engine/pool.zig` | 496 | n | 7 | catch{}×3 env×1 |
| `src/engine/predict_trace.zig` | 390 | y | 2 | catch{}×2 globals×5 env×3 |
| `src/engine/prefetch.zig` | 572 | y | 1 | globals×4 env×4 |
| `src/engine/prefetch_test.zig` | 363 | n | 9 | env×3 |
| `src/engine/prefill.zig` | 330 | y | 0 | catch{}×1 env×1 |
| `src/engine/prefill_dev.zig` | 1386 | y | 3 | catch{}×6 globals×9 env×9 |
| `src/engine/prefill_test.zig` | 142 | y | 4 |  |
| `src/engine/prefill_vram_test.zig` | 407 | y | 7 |  |
| `src/engine/prefix_cache.zig` | 649 | y | 6 |  |
| `src/engine/q4_quant.zig` | 158 | y | 0 |  |
| `src/engine/q4_quant_test.zig` | 234 | y | 5 |  |
| `src/engine/q6_dispatch_test.zig` | 550 | y | 10 |  |
| `src/engine/q6_kernel_test.zig` | 104 | y | 1 |  |
| `src/engine/q6_mix_test.zig` | 248 | y | 6 | env×1 |
| `src/engine/q6_quant_test.zig` | 219 | y | 4 |  |
| `src/engine/q8g_test.zig` | 235 | n | 5 |  |
| `src/engine/qch.zig` | 120 | y | 1 | unreachable×1 env×1 |
| `src/engine/qch_dev.zig` | 113 | y | 1 | env×1 |
| `src/engine/qch_dev_test.zig` | 187 | y | 4 |  |
| `src/engine/qmat.zig` | 231 | y | 0 |  |
| `src/engine/qmat_test.zig` | 132 | n | 5 |  |
| `src/engine/quantize.zig` | 192 | y | 0 |  |
| `src/engine/ram_budget.zig` | 301 | y | 7 | globals×4 env×1 |
| `src/engine/refine.zig` | 115 | y | 0 |  |
| `src/engine/refine_test.zig` | 136 | n | 2 |  |
| `src/engine/resize.zig` | 161 | y | 0 |  |
| `src/engine/rot.zig` | 178 | y | 2 |  |
| `src/engine/rot_test.zig` | 299 | y | 3 |  |
| `src/engine/round_dev.zig` | 290 | y | 1 |  |
| `src/engine/round_x.zig` | 328 | y | 0 | globals×1 env×1 |
| `src/engine/round_x_test.zig` | 277 | y | 4 |  |
| `src/engine/route_stats.zig` | 43 | y | 0 |  |
| `src/engine/route_test.zig` | 148 | y | 2 |  |
| `src/engine/route_trace.zig` | 126 | y | 1 | globals×4 env×2 |
| `src/engine/sensitivity.zig` | 358 | y | 1 | unreachable×2 |
| `src/engine/sensitivity_cmd.zig` | 677 | n | 3 | catch{}×1 |
| `src/engine/session.zig` | 2849 | n | 27 | unreachable×4 catch{}×3 env×5 |
| `src/engine/skinny_test.zig` | 242 | y | 2 |  |
| `src/engine/snapshot.zig` | 224 | y | 0 |  |
| `src/engine/spec.zig` | 838 | n | 8 | unreachable×5 env×5 |
| `src/engine/spec_cost.zig` | 114 | y | 3 |  |
| `src/engine/spec_mix.zig` | 356 | y | 3 |  |
| `src/engine/spec_ngram.zig` | 433 | n | 7 | env×1 |
| `src/engine/spec_pick.zig` | 135 | y | 1 |  |
| `src/engine/spec_route.zig` | 216 | y | 2 |  |
| `src/engine/spec_sel.zig` | 191 | y | 0 | globals×1 env×4 |
| `src/engine/spec_sel_test.zig` | 287 | y | 6 | env×3 |
| `src/engine/split_test.zig` | 106 | y | 1 |  |
| `src/engine/startup.zig` | 98 | y | 1 | catch{}×2 globals×5 env×1 |
| `src/engine/state.zig` | 562 | n | 3 | env×1 |
| `src/engine/stune.zig` | 128 | y | 0 |  |
| `src/engine/stune_test.zig` | 75 | n | 2 |  |
| `src/engine/taps.zig` | 162 | y | 1 | env×1 |
| `src/engine/testdata.zig` | 8 | y | 0 |  |
| `src/engine/think_budget.zig` | 194 | y | 2 |  |
| `src/engine/think_budget_test.zig` | 164 | y | 3 |  |
| `src/engine/tlsplit.zig` | 371 | y | 0 | catch{}×1 globals×5 env×3 |
| `src/engine/tlsplit_test.zig` | 276 | y | 5 |  |
| `src/engine/trunk_cache.zig` | 440 | y | 0 | catch{}×7 globals×2 env×2 |
| `src/engine/trunk_cache_test.zig` | 298 | n | 6 | env×1 |
| `src/engine/ttft.zig` | 102 | y | 0 | globals×6 env×1 |
| `src/engine/ttft_test.zig` | 49 | y | 2 |  |
| `src/engine/verify_dev.zig` | 390 | y | 0 |  |
| `src/engine/verify_test.zig` | 892 | y | 16 | env×1 |
| `src/engine/vision.zig` | 479 | y | 9 | unreachable×1 |
| `src/engine/vision_attn.zig` | 168 | y | 2 |  |
| `src/engine/vision_gpu.zig` | 386 | y | 0 | catch{}×2 globals×1 env×1 |
| `src/engine/vision_gpu_test.zig` | 114 | y | 3 |  |
| `src/engine/vision_input.zig` | 234 | y | 1 |  |
| `src/engine/vision_lazy.zig` | 47 | y | 1 | env×1 |
| `src/engine/vision_rand.zig` | 88 | y | 0 |  |
| `src/engine/vram_share_test.zig` | 394 | y | 7 | unreachable×1 env×1 |
| `src/engine/walk.zig` | 280 | y | 3 | catch{}×2 env×1 |
| `src/engine/walk_dev.zig` | 85 | y | 0 |  |
| `src/engine/warm.zig` | 263 | y | 0 | catch{}×2 globals×17 |
| `src/engine/warm_test.zig` | 207 | n | 4 | catch{}×2 globals×7 |
| `src/engine/willneed.zig` | 118 | y | 2 |  |
| `src/engine/xadapt.zig` | 502 | y | 2 | unreachable×1 catch{}×7 globals×6 |
| `src/engine/xadapt_test.zig` | 389 | y | 5 |  |
| `src/engine/xalloc.zig` | 485 | y | 0 |  |
| `src/engine/xalloc_test.zig` | 365 | n | 9 |  |
| `src/engine/xcache.zig` | 1242 | y | 2 | unreachable×1 catch{}×6 globals×7 env×13 |
| `src/engine/xcache_test.zig` | 893 | y | 12 | catch{}×1 |
| `src/engine/xerr.zig` | 396 | y | 2 | env×1 |
| `src/engine/xfile.zig` | 123 | y | 0 |  |
| `src/engine/xfile_test.zig` | 126 | y | 3 |  |
| `src/engine/xfreq.zig` | 200 | y | 4 | catch{}×2 globals×2 env×2 |
| `src/engine/xhost.zig` | 58 | y | 0 | globals×2 |
| `src/engine/xhot.zig` | 134 | y | 2 |  |
| `src/engine/xlayout.zig` | 306 | y | 3 |  |
| `src/engine/xmat.zig` | 299 | y | 0 |  |
| `src/engine/xmat_test.zig` | 313 | n | 8 |  |
| `src/engine/xmixed_test.zig` | 334 | y | 5 |  |
| `src/engine/xpf.zig` | 1400 | y | 0 | catch{}×4 globals×5 env×13 |
| `src/engine/xpf_cost.zig` | 391 | y | 3 | env×1 |
| `src/engine/xpf_stage.zig` | 293 | y | 0 | catch{}×1 env×1 |
| `src/engine/xpf_stage_test.zig` | 173 | y | 5 | catch{}×2 |
| `src/engine/xpf_test.zig` | 932 | y | 18 |  |
| `src/engine/xrot.zig` | 61 | y | 0 |  |
| `src/engine/xrot_test.zig` | 113 | y | 1 |  |
| `src/engine/xroute.zig` | 417 | y | 0 | catch{}×1 globals×3 |
| `src/engine/xroute_test.zig` | 378 | y | 9 |  |
| `src/engine/xshares.zig` | 181 | y | 2 | globals×2 |
| `src/engine/xsim.zig` | 282 | y | 0 |  |
| `src/engine/xsim_gen.zig` | 164 | y | 0 |  |
| `src/engine/xsim_pol.zig` | 107 | y | 0 |  |
| `src/engine/xsim_pool.zig` | 142 | y | 0 |  |
| `src/engine/xsim_test.zig` | 149 | y | 5 |  |
| `src/engine/xslab.zig` | 90 | y | 0 | unreachable×4 env×1 |
| `src/engine/xslab_test.zig` | 39 | n | 1 |  |
| `src/engine/xslots.zig` | 405 | y | 3 |  |
| `src/engine/xsplit.zig` | 142 | y | 3 |  |
| `src/engine/xtier.zig` | 550 | y | 1 | catch{}×3 globals×6 |
| `src/engine/xtier3.zig` | 266 | y | 3 |  |
| `src/engine/xtier_kl_tiny.zig` | 67 | y | 0 |  |
| `src/engine/xtier_model.zig` | 51 | y | 1 |  |
| `src/engine/xtier_plan.zig` | 82 | y | 2 |  |
| `src/engine/xtier_round_test.zig` | 261 | y | 9 |  |
| `src/engine/xtier_test.zig` | 586 | y | 10 | catch{}×1 |
| `src/engine/xtune.zig` | 131 | y | 0 |  |
| `src/engine/xtune_probe.zig` | 243 | y | 0 |  |
| `src/engine/xtune_test.zig` | 202 | n | 4 |  |
| `src/engine/xwrite.zig` | 122 | n | 0 |  |
| `src/eval/bench.zig` | 247 | y | 0 |  |
| `src/eval/bench_test.zig` | 102 | y | 1 |  |
| `src/eval/bfcl.zig` | 384 | y | 3 |  |
| `src/eval/client.zig` | 129 | y | 1 |  |
| `src/eval/coding.zig` | 95 | y | 3 |  |
| `src/eval/compaction.zig` | 338 | y | 2 |  |
| `src/eval/data.zig` | 44 | y | 1 | globals×1 |
| `src/eval/fetch.zig` | 99 | y | 1 | catch{}×1 |
| `src/eval/gate.zig` | 62 | y | 1 |  |
| `src/eval/gsm8k.zig` | 41 | y | 2 |  |
| `src/eval/heplus.zig` | 143 | y | 2 |  |
| `src/eval/judge.zig` | 86 | y | 2 | catch{}×1 |
| `src/eval/kltext.zig` | 174 | y | 1 | env×1 |
| `src/eval/lcb.zig` | 212 | y | 2 |  |
| `src/eval/manifest.zig` | 169 | y | 4 |  |
| `src/eval/math.zig` | 102 | y | 1 |  |
| `src/eval/ngram.zig` | 128 | y | 4 |  |
| `src/eval/recall.zig` | 147 | y | 3 |  |
| `src/eval/record.zig` | 280 | y | 5 |  |
| `src/eval/ruler.zig` | 111 | y | 1 |  |
| `src/eval/run.zig` | 281 | y | 1 |  |
| `src/eval/sandbox.zig` | 69 | y | 1 |  |
| `src/eval/stats.zig` | 52 | y | 2 |  |
| `src/eval/tasks.zig` | 144 | y | 3 | unreachable×1 |
| `src/eval/tests.zig` | 29 | y | 0 |  |
| `src/eval/tools.zig` | 271 | y | 5 |  |
| `src/fuzz.zig` | 317 | y | 1 | catch{}×1 env×2 |
| `src/fuzz_tests.zig` | 14 | y | 0 |  |
| `src/gen_mv_spec.zig` | 4 | y | 0 |  |
| `src/gov/governor.zig` | 397 | y | 1 | catch{}×4 env×1 |
| `src/gov/governor_test.zig` | 317 | n | 11 |  |
| `src/gov/idle.zig` | 224 | y | 1 | env×1 |
| `src/gov/ladder.zig` | 158 | y | 3 |  |
| `src/gov/prio.zig` | 67 | y | 1 |  |
| `src/gov/psi.zig` | 105 | y | 1 |  |
| `src/gov/sample.zig` | 109 | y | 1 |  |
| `src/gov/topo.zig` | 150 | y | 2 |  |
| `src/gov/vram.zig` | 296 | y | 12 |  |
| `src/gov/xlock.zig` | 100 | y | 1 | catch{}×1 |
| `src/gpu/cuda_hal.c` | 710 | n | 0 | env×1 |
| `src/gpu/cuda_hal.h` | 86 | n | 0 |  |
| `src/gpu/gdn_tree.cuh` | 130 | y | 0 |  |
| `src/gpu/hal.zig` | 1290 | n | 12 | catch{}×1 globals×15 env×6 |
| `src/gpu/hip/compat.h` | 78 | y | 0 |  |
| `src/gpu/hip/nv_shim.c` | 134 | y | 0 | env×1 |
| `src/gpu/hip_hal.c` | 525 | n | 0 | env×5 |
| `src/gpu/hip_test.zig` | 198 | y | 3 | env×1 |
| `src/gpu/init_watch.zig` | 216 | y | 5 | catch{}×4 globals×11 env×2 |
| `src/gpu/intel_hal.c` | 108 | n | 0 |  |
| `src/gpu/kernels.zig` | 148 | n | 1 |  |
| `src/gpu/matvec.cu` | 5058 | y | 0 |  |
| `src/gpu/matvec_sm120.cu` | 1099 | y | 0 |  |
| `src/gpu/matvec_sm80.cu` | 2163 | y | 0 |  |
| `src/gpu/metal.zig` | 245 | y | 1 |  |
| `src/gpu/metal/common.metal` | 31 | y | 0 |  |
| `src/gpu/metal/experts.metal` | 72 | y | 0 |  |
| `src/gpu/metal/matvec.metal` | 208 | y | 0 |  |
| `src/gpu/metal/trunk.metal` | 164 | y | 0 |  |
| `src/gpu/metal_hal.c` | 457 | y | 0 |  |
| `src/gpu/mm_skinny.cuh` | 130 | y | 0 |  |
| `src/gpu/mv_spec.cuh` | 662 | y | 0 |  |
| `src/gpu/pool.zig` | 219 | n | 2 |  |
| `src/gpu/ptx_pin.zig` | 21 | y | 0 |  |
| `src/gpu/ptx_pin_test.zig` | 37 | n | 2 |  |
| `src/gpu/vision.cu` | 489 | y | 0 |  |
| `src/gpu/vk/attn.comp` | 1002 | n | 0 |  |
| `src/gpu/vk/coop.comp` | 1205 | n | 0 |  |
| `src/gpu/vk/dflash.comp` | 167 | n | 0 |  |
| `src/gpu/vk/gdn.comp` | 372 | n | 0 |  |
| `src/gpu/vk/gdn_tree.comp` | 130 | n | 0 |  |
| `src/gpu/vk/gdnc.comp` | 263 | n | 0 |  |
| `src/gpu/vk/kernels.zig` | 109 | y | 0 |  |
| `src/gpu/vk/matvec.comp` | 322 | n | 0 |  |
| `src/gpu/vk/moe.comp` | 859 | n | 0 |  |
| `src/gpu/vk/prefill.comp` | 470 | n | 0 |  |
| `src/gpu/vk/q4.comp` | 274 | n | 0 |  |
| `src/gpu/vk/smem_test.zig` | 283 | y | 4 | unreachable×21 |
| `src/gpu/vk/trunk.comp` | 822 | n | 0 |  |
| `src/gpu/vk_defs.h` | 130 | y | 0 |  |
| `src/gpu/vulkan.zig` | 451 | y | 6 | env×8 |
| `src/gpu/vulkan_buf.c` | 616 | y | 0 | env×2 |
| `src/gpu/vulkan_hal.c` | 448 | y | 0 | env×12 |
| `src/gpu/vulkan_kern.c` | 370 | y | 0 | env×6 |
| `src/gpu/vulkan_os.h` | 63 | y | 0 |  |
| `src/gpu/vulkan_xfer.c` | 223 | y | 0 |  |
| `src/gpu/xexact.cuh` | 974 | y | 0 |  |
| `src/kv/fp8.zig` | 204 | y | 5 |  |
| `src/kv/int8kv.zig` | 142 | y | 2 |  |
| `src/kv/nvfp4.zig` | 351 | y | 10 |  |
| `src/kv/pages.zig` | 394 | y | 4 | globals×2 |
| `src/kv/spill.zig` | 152 | y | 1 | catch{}×1 |
| `src/kv/store.zig` | 252 | n | 4 | catch{}×1 |
| `src/main.zig` | 360 | n | 0 | catch{}×1 env×1 |
| `src/mem/mem.zig` | 433 | y | 6 | catch{}×7 globals×6 |
| `src/mem/mem_gpu_test.zig` | 189 | y | 3 | catch{}×1 |
| `src/mem/mem_ram_test.zig` | 60 | y | 1 |  |
| `src/oracle/gemv_bp2_oracle.c` | 34 | n | 0 |  |
| `src/oracle/gemv_bp3_oracle.c` | 38 | n | 0 |  |
| `src/oracle/gemv_oracle_avx2_fallback.h` | 21 | y | 0 |  |
| `src/oracle/gemv_q4_oracle.c` | 36 | n | 0 |  |
| `src/oracle/gemv_q8_oracle.c` | 41 | y | 0 |  |
| `src/oracle/gemv_tcq_oracle.c` | 35 | n | 0 |  |
| `src/pack/packer.zig` | 544 | n | 7 | catch{}×1 |
| `src/pack/qpk.zig` | 607 | n | 3 | catch{}×1 |
| `src/pack/safetensors.zig` | 310 | n | 3 |  |
| `src/preflight.zig` | 476 | n | 2 |  |
| `src/quant/bp2.zig` | 204 | n | 2 |  |
| `src/quant/bp3.zig` | 343 | n | 3 |  |
| `src/quant/q4.zig` | 202 | n | 2 |  |
| `src/quant/quant_bp2.c` | 66 | n | 0 |  |
| `src/quant/quant_bp2.h` | 31 | n | 0 |  |
| `src/quant/quant_bp3.c` | 346 | n | 0 |  |
| `src/quant/quant_bp3.h` | 50 | n | 0 |  |
| `src/quant/quant_q4.c` | 74 | n | 0 |  |
| `src/quant/quant_q4.h` | 41 | n | 0 |  |
| `src/quant/quant_q8.h` | 32 | n | 0 |  |
| `src/quant/quant_tcq.h` | 21 | n | 0 |  |
| `src/quant/rowq.zig` | 343 | y | 0 | catch{}×1 |
| `src/quant/rowq_test.zig` | 195 | n | 7 |  |
| `src/quant/shifter.zig` | 462 | y | 10 |  |
| `src/quant/tcq.zig` | 410 | y | 0 |  |
| `src/quant/tcq_test.zig` | 122 | n | 6 |  |
| `src/quant/weight_error.zig` | 170 | y | 4 |  |
| `src/root.zig` | 168 | n | 0 |  |
| `src/sched/expert_cache.zig` | 218 | n | 3 |  |
| `src/sched/router.zig` | 87 | n | 1 |  |
| `src/server/access.zig` | 563 | y | 9 | globals×3 |
| `src/server/agent.zig` | 961 | y | 3 | catch{}×5 |
| `src/server/agent_api.zig` | 116 | y | 0 | catch{}×2 |
| `src/server/agent_api_test.zig` | 131 | y | 1 |  |
| `src/server/agent_http_test.zig` | 242 | y | 3 |  |
| `src/server/agent_input.zig` | 97 | y | 1 |  |
| `src/server/agent_test.zig` | 443 | y | 7 | catch{}×10 globals×7 |
| `src/server/api_guard_test.zig` | 177 | y | 3 |  |
| `src/server/capture.zig` | 206 | y | 3 | catch{}×3 globals×2 env×1 |
| `src/server/compact.zig` | 649 | y | 9 | globals×1 |
| `src/server/compact_eval_test.zig` | 56 | y | 1 |  |
| `src/server/compact_ledger.zig` | 424 | y | 3 |  |
| `src/server/compact_run.zig` | 735 | y | 0 | unreachable×1 catch{}×2 globals×7 threadlocal×1 |
| `src/server/compact_sched_test.zig` | 331 | y | 5 | catch{}×4 |
| `src/server/compact_test.zig` | 718 | y | 20 | catch{}×2 |
| `src/server/conv_api.zig` | 164 | y | 2 | unreachable×1 |
| `src/server/conv_http_test.zig` | 411 | y | 6 | catch{}×3 |
| `src/server/conv_ids.zig` | 132 | y | 2 |  |
| `src/server/conv_io.zig` | 255 | y | 2 | catch{}×1 |
| `src/server/conv_live.zig` | 176 | y | 1 | catch{}×1 globals×2 |
| `src/server/conv_slots_test.zig` | 144 | y | 3 |  |
| `src/server/conv_store.zig` | 466 | y | 1 | catch{}×4 |
| `src/server/conv_tools.zig` | 418 | y | 3 |  |
| `src/server/conv_tools_test.zig` | 513 | y | 8 | catch{}×1 |
| `src/server/conv_turn.zig` | 1082 | y | 6 | catch{}×9 |
| `src/server/ctl_http_test.zig` | 237 | y | 3 |  |
| `src/server/ctl_test.zig` | 74 | y | 1 |  |
| `src/server/ctx_limit.zig` | 44 | y | 1 |  |
| `src/server/decode.zig` | 768 | y | 0 | catch{}×1 globals×1 env×1 |
| `src/server/defer_sched_test.zig` | 53 | y | 1 |  |
| `src/server/disk_sched_test.zig` | 74 | y | 1 | catch{}×1 |
| `src/server/draft.zig` | 242 | y | 1 | catch{}×2 globals×2 |
| `src/server/draft_test.zig` | 485 | y | 9 |  |
| `src/server/drafts.zig` | 123 | y | 1 |  |
| `src/server/embed_http.zig` | 329 | y | 3 |  |
| `src/server/friendly_err.zig` | 104 | y | 1 | globals×1 threadlocal×1 |
| `src/server/gen_limit_test.zig` | 519 | y | 11 | catch{}×2 globals×3 |
| `src/server/grammar_http_test.zig` | 180 | y | 3 | catch{}×1 |
| `src/server/guard_sched_test.zig` | 49 | y | 1 |  |
| `src/server/guard_skip_test.zig` | 136 | y | 2 |  |
| `src/server/harness_test.zig` | 200 | y | 1 |  |
| `src/server/http.zig` | 5535 | n | 61 | unreachable×7 catch{}×13 globals×11 threadlocal×19 env×1 |
| `src/server/http_fuzz.zig` | 241 | y | 6 | catch{}×1 |
| `src/server/http_limits_test.zig` | 346 | y | 13 |  |
| `src/server/http_proxy_test.zig` | 301 | y | 5 | catch{}×2 |
| `src/server/http_sched_test.zig` | 217 | y | 2 | catch{}×5 |
| `src/server/idle_api.zig` | 31 | y | 0 |  |
| `src/server/idle_api_test.zig` | 76 | y | 2 |  |
| `src/server/kv_budget_sched_test.zig` | 345 | y | 5 | catch{}×3 |
| `src/server/kv_fit_sched_test.zig` | 249 | y | 4 | globals×4 |
| `src/server/kv_share.zig` | 321 | y | 1 |  |
| `src/server/kv_share_test.zig` | 771 | y | 19 | catch{}×15 |
| `src/server/lane.zig` | 225 | y | 0 | catch{}×1 |
| `src/server/mcp_secrets.zig` | 253 | y | 2 |  |
| `src/server/nvml.zig` | 110 | y | 0 | globals×3 |
| `src/server/placement.zig` | 180 | y | 2 |  |
| `src/server/prefix_http_test.zig` | 154 | y | 2 |  |
| `src/server/prompt_srv.zig` | 152 | y | 4 |  |
| `src/server/replay.zig` | 127 | y | 0 |  |
| `src/server/replay_test.zig` | 211 | y | 9 |  |
| `src/server/reqlog.zig` | 196 | y | 4 | catch{}×1 threadlocal×1 env×1 |
| `src/server/request_cancel.zig` | 214 | y | 1 | globals×2 threadlocal×3 |
| `src/server/responses.zig` | 390 | y | 4 | unreachable×1 |
| `src/server/rich.zig` | 17 | y | 0 |  |
| `src/server/runtime_info.zig` | 80 | y | 1 | env×1 |
| `src/server/scheduler.zig` | 1468 | y | 0 | catch{}×5 |
| `src/server/scheduler_test.zig` | 1674 | y | 31 | catch{}×11 globals×4 env×1 |
| `src/server/serve_fuzz_test.zig` | 373 | y | 5 | catch{}×2 |
| `src/server/settings_api.zig` | 623 | y | 7 | catch{}×2 globals×1 |
| `src/server/setup_web.zig` | 558 | y | 10 | globals×11 |
| `src/server/slots.zig` | 566 | y | 0 |  |
| `src/server/slots_test.zig` | 477 | n | 16 | unreachable×1 |
| `src/server/spec_test.zig` | 291 | y | 11 |  |
| `src/server/spill_sched_test.zig` | 88 | y | 1 | catch{}×2 |
| `src/server/srv_anthropic.zig` | 303 | y | 2 |  |
| `src/server/srv_responses.zig` | 114 | y | 0 |  |
| `src/server/srv_tools.zig` | 201 | y | 1 |  |
| `src/server/static_ui.zig` | 159 | n | 0 |  |
| `src/server/stats.zig` | 397 | y | 5 | globals×5 env×2 |
| `src/server/stop_sched_test.zig` | 75 | y | 2 |  |
| `src/server/stops.zig` | 281 | y | 3 |  |
| `src/server/sys_prompt.zig` | 179 | y | 2 |  |
| `src/server/think_req.zig` | 143 | y | 5 | env×1 |
| `src/server/tool_call.zig` | 359 | y | 6 |  |
| `src/server/tool_fail.zig` | 82 | y | 1 | globals×5 |
| `src/server/tools_http.zig` | 511 | y | 5 | catch{}×1 |
| `src/server/turn_mode.zig` | 210 | y | 1 |  |
| `src/server/turn_mode_test.zig` | 134 | y | 3 |  |
| `src/server/ui_embed.zig` | 150 | y | 2 |  |
| `src/server/vision_http_test.zig` | 280 | y | 4 |  |
| `src/server/vram_own_test.zig` | 174 | y | 3 | catch{}×1 globals×1 |
| `src/server/warm_prompt.zig` | 56 | y | 0 | catch{}×1 env×1 |
| `src/server/warm_prompt_test.zig` | 81 | y | 1 | catch{}×1 |
| `src/server/zinc_api_test.zig` | 99 | y | 2 |  |
| `src/sys/beneath_win.zig` | 61 | y | 0 |  |
| `src/sys/cgroup.zig` | 169 | y | 0 | unreachable×1 |
| `src/sys/cgroup_test.zig` | 125 | n | 5 |  |
| `src/sys/child.zig` | 107 | y | 2 |  |
| `src/sys/dio.zig` | 289 | y | 2 | catch{}×1 |
| `src/sys/dl.h` | 35 | y | 0 |  |
| `src/sys/guard.zig` | 434 | y | 4 | globals×5 |
| `src/sys/hw_probe.c` | 468 | n | 0 |  |
| `src/sys/hw_probe.h` | 46 | n | 0 |  |
| `src/sys/hw_probe_win.c` | 82 | y | 0 |  |
| `src/sys/hw_probe_win.h` | 16 | y | 0 |  |
| `src/sys/mac_mem.c` | 146 | y | 0 |  |
| `src/sys/os.zig` | 222 | y | 4 | catch{}×1 |
| `src/sys/pc.zig` | 53 | y | 0 |  |
| `src/sys/resid.zig` | 100 | y | 2 |  |
| `src/sys/resid_test.zig` | 169 | y | 1 | env×2 |
| `src/sys/scope.zig` | 98 | y | 1 | env×4 |
| `src/sys/shutdown.zig` | 438 | y | 7 | catch{}×1 globals×13 |
| `src/sys/shutdown_test.zig` | 148 | y | 4 |  |
| `src/sys/ui.zig` | 136 | y | 2 | globals×3 env×5 |
| `src/sys/vmem.zig` | 51 | y | 0 |  |
| `src/sys/win_c.zig` | 379 | y | 0 | env×4 |
| `src/sys/win_con.zig` | 99 | y | 0 | globals×2 |
| `src/sys/win_mem.zig` | 253 | y | 1 | globals×6 |
| `src/sys/win_proc.zig` | 70 | y | 0 | catch{}×1 |
| `src/sys/win_sock.zig` | 222 | y | 0 | globals×1 |
| `src/sys/win_topo.zig` | 72 | y | 0 |  |
| `src/testkit.zig` | 286 | y | 0 | env×2 |
| `src/third_party/wuffs-v0.4.c` | 98677 | n | 0 |  |
| `src/third_party/wuffs_image.c` | 89 | y | 0 |  |
| `src/tok/ascii.zig` | 252 | y | 4 |  |
| `src/tok/bpe.zig` | 811 | n | 9 |  |
| `src/tok/bpe_fuzz.zig` | 54 | n | 3 |  |
| `src/tok/chat.zig` | 631 | y | 14 |  |
| `src/tok/chat_fuzz.zig` | 111 | n | 4 |  |
| `src/tok/chat_msgs.zig` | 390 | y | 1 |  |
| `src/tok/chat_resp.zig` | 253 | y | 2 |  |
| `src/tok/chat_resume_test.zig` | 39 | y | 1 |  |
| `src/tok/chat_srv.zig` | 83 | y | 1 |  |
| `src/tok/ctl.zig` | 60 | y | 1 |  |
| `src/tok/ctl_cases.zig` | 63 | y | 1 |  |
| `src/tok/grammar.zig` | 611 | y | 0 |  |
| `src/tok/grammar_constraint.zig` | 178 | y | 0 |  |
| `src/tok/grammar_fixture.zig` | 59 | y | 1 |  |
| `src/tok/grammar_real_test.zig` | 247 | y | 3 | env×2 |
| `src/tok/grammar_req.zig` | 217 | y | 1 | globals×1 env×1 |
| `src/tok/grammar_schema.zig` | 391 | y | 0 |  |
| `src/tok/grammar_test.zig` | 299 | n | 8 |  |
| `src/tok/grammar_vocab.zig` | 257 | y | 0 |  |
| `src/tok/headline.zig` | 291 | y | 4 |  |
| `src/tok/pretok.zig` | 152 | y | 2 |  |
| `src/tok/pyjson.zig` | 88 | n | 1 |  |
| `src/tok/repeat_guard.zig` | 309 | y | 8 |  |
| `src/tok/sampler.zig` | 874 | n | 14 |  |
| `src/tok/scan.zig` | 61 | y | 1 |  |
| `src/tok/stream_decoder.zig` | 437 | n | 5 |  |
| `src/tok/think_level.zig` | 356 | y | 4 |  |
| `src/tok/unicode_tables.zig` | 202 | y | 0 |  |
| `src/tools/approvals.zig` | 169 | y | 1 | unreachable×1 globals×3 |
| `src/tools/beneath.zig` | 133 | y | 1 | globals×1 |
| `src/tools/bm25.zig` | 90 | y | 1 |  |
| `src/tools/builtins.zig` | 348 | y | 0 | catch{}×4 env×1 |
| `src/tools/builtins_test.zig` | 375 | y | 11 | env×1 |
| `src/tools/chain.zig` | 446 | y | 1 | catch{}×5 |
| `src/tools/chain_test.zig` | 325 | y | 9 | catch{}×1 |
| `src/tools/cites.zig` | 347 | y | 5 |  |
| `src/tools/dates.zig` | 90 | y | 1 | unreachable×1 |
| `src/tools/ddg.zig` | 179 | y | 2 |  |
| `src/tools/diagnose.zig` | 861 | y | 0 | globals×2 env×1 |
| `src/tools/diagnose_test.zig` | 615 | y | 27 | unreachable×2 catch{}×2 env×1 |
| `src/tools/domains.zig` | 91 | y | 1 |  |
| `src/tools/engines.zig` | 199 | y | 2 |  |
| `src/tools/extract.zig` | 140 | y | 2 |  |
| `src/tools/fake_server.zig` | 100 | y | 0 | unreachable×1 |
| `src/tools/favicons.zig` | 480 | y | 4 | catch{}×5 |
| `src/tools/files.zig` | 366 | y | 1 | catch{}×5 globals×1 |
| `src/tools/files_test.zig` | 176 | y | 7 | unreachable×2 |
| `src/tools/guard.zig` | 23 | y | 0 |  |
| `src/tools/html.zig` | 197 | y | 3 | unreachable×1 |
| `src/tools/loop.zig` | 1630 | y | 0 | catch{}×3 |
| `src/tools/loop_limit_test.zig` | 62 | y | 1 |  |
| `src/tools/loop_test.zig` | 1781 | y | 41 | catch{}×1 |
| `src/tools/mcp.zig` | 284 | y | 0 | unreachable×1 catch{}×1 |
| `src/tools/mcp_config.zig` | 182 | y | 2 |  |
| `src/tools/mcp_fake_http.zig` | 138 | y | 0 | catch{}×1 |
| `src/tools/mcp_http.zig` | 206 | y | 0 | catch{}×1 |
| `src/tools/mcp_lazy_test.zig` | 161 | y | 5 |  |
| `src/tools/mcp_manager.zig` | 250 | y | 0 | catch{}×2 |
| `src/tools/mcp_rpc.zig` | 48 | y | 1 |  |
| `src/tools/mcp_stdio.zig` | 180 | y | 0 | catch{}×4 |
| `src/tools/mcp_test.zig` | 220 | y | 9 |  |
| `src/tools/pacer.zig` | 125 | y | 1 | catch{}×1 globals×1 |
| `src/tools/passages.zig` | 196 | y | 2 |  |
| `src/tools/pdf.zig` | 621 | y | 8 | catch{}×2 |
| `src/tools/prefetch.zig` | 323 | y | 3 | catch{}×1 |
| `src/tools/rag.zig` | 922 | y | 7 | catch{}×1 globals×3 |
| `src/tools/rank.zig` | 170 | y | 2 |  |
| `src/tools/reader.zig` | 541 | y | 6 |  |
| `src/tools/sandbox.zig` | 420 | y | 2 | unreachable×1 catch{}×2 globals×3 env×4 |
| `src/tools/sandbox_files.zig` | 159 | y | 0 | catch{}×2 globals×1 |
| `src/tools/sandbox_test.zig` | 448 | y | 17 | env×2 |
| `src/tools/searx_public.zig` | 125 | y | 1 | catch{}×2 |
| `src/tools/seccomp.zig` | 137 | y | 1 |  |
| `src/tools/settings.zig` | 17 | y | 0 | globals×1 |
| `src/tools/tags.zig` | 295 | y | 2 | unreachable×1 |
| `src/tools/tool.zig` | 295 | y | 2 | catch{}×1 |
| `src/tools/tools.zig` | 45 | y | 0 |  |
| `src/tools/warm.zig` | 1591 | y | 2 | catch{}×9 env×2 |
| `src/tools/warm_test.zig` | 751 | y | 27 | unreachable×3 catch{}×19 |
| `src/tools/web.zig` | 266 | y | 2 | catch{}×4 |
| `src/tools/web_test.zig` | 58 | y | 1 |  |
| `src/tools/webtools.zig` | 269 | y | 2 |  |
| `src/tools/webtools_test.zig` | 203 | y | 5 | catch{}×2 |
| `src/tools/workspace_gc.zig` | 423 | y | 9 | catch{}×3 globals×1 |
| `src/tools/zipr.zig` | 91 | y | 2 |  |
| `src/trace/trace.zig` | 173 | n | 2 |  |
| `src/train/accept.zig` | 57 | y | 0 |  |
| `src/train/attn.zig` | 222 | y | 0 |  |
| `src/train/data.zig` | 226 | y | 1 |  |
| `src/train/eora.zig` | 141 | y | 1 |  |
| `src/train/gemm.zig` | 360 | y | 1 | globals×1 env×1 |
| `src/train/head.zig` | 213 | y | 0 |  |
| `src/train/loss.zig` | 217 | y | 2 |  |
| `src/train/moe.zig` | 226 | y | 0 |  |
| `src/train/nn.zig` | 166 | y | 0 |  |
| `src/train/qch.zig` | 76 | y | 0 |  |
| `src/train/qch_fit.zig` | 241 | y | 0 |  |
| `src/train/qch_sweep.zig` | 209 | y | 1 | env×1 |
| `src/train/qch_sweep_c.zig` | 223 | y | 2 | env×1 |
| `src/train/qch_test.zig` | 270 | y | 3 |  |
| `src/train/rrr.zig` | 191 | y | 1 |  |
| `src/train/test.zig` | 321 | y | 4 |  |
| `src/train/tune.zig` | 168 | y | 0 | catch{}×5 |
| `src/train/write.zig` | 82 | y | 0 | catch{}×1 |
| `src/zir/build.zig` | 625 | y | 0 | catch{}×2 |
| `src/zir/fetch.zig` | 369 | y | 2 | catch{}×1 |
| `src/zir/hot.zig` | 69 | y | 0 |  |
| `src/zir/manifest.zig` | 375 | y | 1 |  |
| `src/zir/manifest_fuzz.zig` | 66 | n | 1 |  |
| `src/zir/mount.zig` | 253 | y | 0 | unreachable×1 |
| `src/zir/mount_test.zig` | 965 | y | 15 | unreachable×1 |
| `src/zir/pull.zig` | 473 | y | 1 | unreachable×1 catch{}×6 |
| `src/zir/pull_test.zig` | 609 | y | 21 | unreachable×1 catch{}×3 globals×1 |
| `src/zir/sign.zig` | 149 | y | 1 | catch{}×1 |
| `src/zir/stamp.zig` | 127 | y | 0 |  |
| `src/zir/test_server.zig` | 193 | y | 0 |  |
| `src/zir/verify.zig` | 190 | y | 0 | unreachable×4 catch{}×3 |
| `src/zir/zir.zig` | 26 | y | 0 |  |
| `src/zir/zir_test.zig` | 505 | y | 10 | unreachable×1 |
