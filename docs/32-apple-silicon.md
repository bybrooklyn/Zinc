# 32 — ARM and Apple Silicon: NEON kernels, the Metal backend, a 16 GB Mac

**To use Zinc on a Mac** take the install line of [the README](../README.md#install): a preview, for Apple
Silicon only. `zinc` runs commands in macOS's own sandbox ([29](29-tools-and-ui.md)). The model runs on the
GPU where that was measured and enough memory is free, else on the CPU (§8); `--gpu off` and `--gpu 0` decide by hand. With 16 GB of RAM `--lite` is on by
itself ([42](42-low-ram-and-idle.md)). Another computer's or a provider's model needs none of that: `/model`.

The target is an M4 MacBook Air (16 GB unified memory, ~120 GB/s, 256 GB SSD), plus
ARM Linux in general. `31` §5 and §7 give the plan; this note covers what was built on
2026-12-07 and how to test it. It was cross-compiled from Linux; the first run on the M4
(2026-12-08) is §7.

Labels as in `26`: **measured** (on this box), **derived** (arithmetic from measured or
published numbers), **guess**.

## 1. State

| Piece | Where | State |
|---|---|---|
| Kernel tables picked at run time (x86, NEON, +SDOT, +SMMLA, scalar) | `src/engine/hardware/cpu/kern.zig` | x86: tested, same kernels as before. aarch64: bit for bit equal to the scalar oracles under `qemu-aarch64` on cortex-a53 (NEON only), cortex-a76 (+dotprod), neoverse-v1 and max (+i8mm) |
| NEON / SDOT / SMMLA expert kernels (BP2, BP3, Q4, Q8; gemv, gemm; activation quantization) | `src/engine/hardware/cpu/kernels/neon_body.h`, `gemv_neon*.c` | bit-exact on the M4 too (all four tables); speed in §7 |
| `zig build` for aarch64-linux and aarch64-macos (CPU path) | `build.zig`, `src/sys/` | native on the M4: every test passes (§7) |
| macOS memory signals (hw.memsize, host_statistics64, vm.swapusage, pressure level) | `src/operating_systems/mac/mac_mem.c`, `os.zig` | run on the M4 (doctor, plan, /zinc/stats) |
| Metal HAL through the Objective-C runtime | `src/engine/hardware/apple/metal_hal.c`, `metal.zig` | runs on the M4 |
| MSL kernels (34) | `src/gpu/metal/*.metal` | compile at run time on the M4 (no Xcode Metal toolchain needed) |
| `zn metal-check` (every MSL kernel against a CPU reference) | `src/engine/hardware/apple/metal_check.zig` | 36 of 36 PASS on the M4; `--bench` times the experts |
| Unified-memory plan, used when a model starts and while it runs (§4) | `src/engine/memory_planner/placement_mac.zig`, `xpaged.zig`, `src/app/setup/mac_start.zig` | tested with made-up memory sizes and, as `ZINC_XTIER=paged`, on Linux; run with the real model on the M4 (§5) |
| `zn doctor` on macOS | `src/app/setup/doctor_mac.zig` | runs on the M4 |

## 2. CPU kernels

`kern.active()` returns a table of function pointers; `xmat.gemv/gemm` and `bpx.quantAct` call
through it. On x86 the table holds the same symbols the build used before, chosen by the same
compile-time feature tests (AVX-512 + GFNI, the Zen 5 asm, else the AVX2/oracle fallbacks).
On aarch64 the choice is made at run time: `getauxval(AT_HWCAP/AT_HWCAP2)` on Linux,
`sysctl hw.optional.arm.FEAT_DotProd / FEAT_I8MM` on macOS. `ZINC_ISA=scalar|neon|dot|i8mm`
forces a table (for A/B runs on the device).

Exactness: every table gives the oracles' `y` bit for bit. The integer dots are exact. The float
epilogue is the oracle's: per 64-value half, `y_h += (as·ws)·(dot − zp·sum)`, done as separate
multiplies and adds, with `-ffp-contract=off`. Then `y = y_0 + y_1`. `kern_test.zig` checks
every table, format, and shape (partial row tiles, 33 groups past the batched limit), and
that gemm equals gemv.

Decoding on NEON. A tile row pair is decoded into 16 int8 codes (row a cols 0-7, row b cols
0-7), which one SDOT against the step's 8 activations duplicated gives four partial sums:
- **BP2/BP3 bitplanes:** a `TBL` broadcasts each plane byte over 8 lanes, and `CMTST` against
  {1,2,4,...,128} turns each bit into 0 or 0xFF. Then `MLA` by 2 folds the planes into minus
  the code (0xFF is −1), so SDOT gives minus the dot and the sign comes back in the epilogue.
  BP3 per 8-column step (8 rows): 12 TBL + 12 CMTST + 8 MLA + 4 SDOT.
- **Q4:** the gemv skips the decode. `AND 0x0F` and `USHR 4` give the even and odd columns of
  4 rows, one row per 32-bit lane, dotted against the even/odd activations (two TBLs a step).
  Per step: 2 loads, 2 AND, 2 SHR, 4 SDOT.
- **Q8:** the codes reach 254, but SDOT is signed × signed. So `EOR 0x80` gives code − 128,
  and `+128·sum` (the per-64 sums are already an input) restores the exact dot.
- **SMMLA** (i8mm) handles two tokens a step in the batched kernel. The decoded row pair is the
  2×8 A matrix and the two tokens' activations are B, giving `[A·t0, A·t1, B·t0, B·t1]`, which
  `UZP1/UZP2` split per token. That is half the instructions of SDOT for the same work. A gemv
  has one token, so SMMLA would waste half its lanes there, and gemv stays on SDOT.
- **Without dotprod** (ARMv8.0, cortex-a53), SDOT is emulated with `SMULL` + `ADDP` + `SADALP`.
  This is exact because every |product| is below 2^14.

Benchmark notes. Speed was not measured: qemu timings mean nothing. Instruction counts per
64 weights are ~36 for BP3, ~24 for BP2, ~10 for Q4 and ~12 for Q8. At 4 NEON pipes and
~4.4 GHz, an M4 P-core would run BP3 at ~30 GMAC/s (guess). That is ~11 GB/s of 3-bit
weights a core, so four P-cores make ~45 GB/s, below the 120 GB/s bus. BP3 is therefore
compute-bound on the CPU and Q4 is not. Next steps if the device numbers say so:
- the 3-SDOT form for BP3 (one SDOT per plane against the CMTST masks, which skips the MLAs);
- repacking BP3 to nibbles at load (+33% bytes);
- or the experts on the GPU (§3).

To measure on the Mac: `ZINC_ISA=dot zn bench experts` against `ZINC_ISA=i8mm zn bench experts`
(the batched/prefill line shows SMMLA), and `zn bench` for the per-format kernels.

## 3. Metal backend

`hal.Backend` is the Metal HAL when building for macOS and CUDA elsewhere. The switch is
comptime, the API is identical, and the rest of the engine does not change. `metal_hal.c`:
- **Objective-C without the SDK.** It `dlopen`s `libobjc` and `Metal.framework` (plus
  Foundation and CoreGraphics; command-line tools need the latter for a device) and calls
  `objc_msgSend` cast to each call's exact prototype. It never calls it variadically, and
  arm64 has no `_stret`. Autoreleased objects are retained and wrapped in pool push/pop.
  Nothing links against a framework, so `zig build -Dtarget=aarch64-macos` works on Linux.
- **Device pointers are host addresses.** `alloc` makes a shared `MTLBuffer` and returns its
  `contents`, so the engine's pointer arithmetic (`dev + off * rb`) still works. A launch finds
  each pointer parameter's buffer and offset in a sorted table and binds them with
  `setBuffer:offset:atIndex:`; scalars go through `setBytes`. Upload and download are
  `memcpy` once the stream's queue has drained. `copy` is a blit.
- **`hostRegister` wraps host memory in place.** It uses `newBufferWithBytesNoCopy` on
  page-rounded ranges (16 KiB pages), at most `maxBufferLength` each, cut every max − 256 MiB
  so any access under 256 MiB from its start falls inside one buffer. That is how the
  mmapped experts file becomes GPU-readable with no copy and no second resident set.
- **A stream is a command queue** with one open command buffer and a serial compute encoder.
  It commits every 128 dispatches (24 when the queue is empty) and waits on sync, which looks at
  the status of every command buffer sent since the last one: one that failed (out of memory, a
  timeout) fails the step. An event is the command buffer open at record, sent then; its end is
  polled in an `MTLSharedEvent` (`ZINC_METAL_WAIT=block` sleeps instead). No graphs:
  `captureBegin` returns false, so the engine launches directly.
- **Kernels** compile at run time from the embedded MSL (`newLibraryWithSource`, fast math
  off). Each keeps its CUDA twin's name and parameter order, and buffer *i* is CUDA parameter
  *i*. The HAL reads each kernel's signature from the source to tell pointers (8 bytes, bound
  as buffers) from scalars (`uint`/`float` 4 bytes, `ulong` 8). gpu.zig takes the same sizes
  for its launch records. A test checks the indices run 0, 1, 2, ... in every kernel. A kernel that
  tests a pointer for null ends in `NULLS` (common.metal), a bit mask the HAL fills.

Kernel coverage (names as in `matvec.cu`):

| Group | Ported | Not yet |
|---|---|---|
| Float matvec | `mv_warp/mv_block/mm` × bf16, f16, f32 | |
| int8 trunk | `mv_warp/mv_block/mm_q8`, `_q8g`, `k_quant_x`, `mv_warp/mv_block_q8q8` | `mm_q8q8`, `k_rot_quant_x*` |
| Glue | `k_group_rms(_q)`, `k_add_rms_q`, `k_rank_act(_q)`, `k_mix(_q)`, `k_inject_act`, `k_inject(_raw)`, `k_silu_mul(_q)`, `k_add_scaled_sig`, `k_moe_out`, `k_add`, `k_route`, `k_fetch`, `k_argmax(_fin)`, `k_spin` (no-op) | the fused matvecs (`k_hc_up_mix4`, `k_mv_silu_*`), `k_rms_w`, `k_route_rows` |
| GDN | `k_gdn_conv`, `k_l2norm`, `k_gdn_head`, `k_gdn_head1(n)`, `k_gdn_conv_head1n`; over n tokens `k_gdn_conv_n`, `k_l2norm_n`, `k_gdn_head_n(128)` | the chunkwise form (`k_gdn_prep/state/out`), a round's (`k_gdn_conv_head_rowsn`, `_t`) |
| Attention | decode: `k_attn_prep(q)`, `k_attn_score(8)`, `k_attn_topk`, `k_attn_attend(4/8)`, `_gqa`, `k_attn_combine(_q)`, `k_attn_key8`, and the draft round's `_n` of each; K/V in BF16, int8 and NVFP4, index keys in f32 and FP8. Prompt: `k_pf_qprep`, `k_pf_score`, `k_pf_topk`, `k_pf_attend`, `k_nv4_to_16` | not needed: `k_attn_score2(_8)`, `k_attn_topl/topf` (faster past 32K and 64K tokens, the plain ones do any length), `*_rows` (tests only), `k_pf_attend_tc*` and `k_bf16_f16` (tensor cores), `k_pf_kvprep/idxprep/grp` (save a round trip that shared memory does not have) |
| Experts | `k_mx_sel` (Metal's own: a layer's chosen experts where the file is mapped, BP2/BP3/Q4/Q8), `k_xe_quant`, `k_xe_act(_rot)`, `k_xe_rot_x`, `k_xe_sum` | the trellis formats; `k_xe_mv`, `k_xc_*`, `k_xpf_*` (CUDA's VRAM cache and streamer, not needed with one memory) |

**The device step** (`devstep.zig`) runs on Metal with `ZINC_METAL=1`: hyper-connections, GDN,
the shared expert, the routing and the lm_head on the GPU. If a kernel it needs is missing it is
not made, and decode uses the per-matvec path; a missing attention kernel leaves attention on the
CPU inside the step. A round of drafts for one stream runs on the GPU where the small draft head is loaded (`metal_drafts.zig`, `xgpu.zig`,
up to 4 rows); several streams go one after the other. A prompt's trunk runs on the GPU, its experts on the
CPU. The routed experts have two ways, bit for bit the same (`zn metal-check` compares them):

- **In place on the GPU** (`xwrap.zig`): one Metal buffer a layer over the mapped experts file,
  `k_route`, then `k_mx_sel` for gate_up and down. Nothing comes back to the CPU: a token waits
  twice, for the n-gram layer and for its logits. Metal wires the whole of a buffer that a kernel
  reads from, a layer's cold experts too, so only a Mac whose plan holds every expert gets this
  (`placement_mac.zig`, about 24 GB and up). `ZINC_XRES_LAYERS=N` asks for the first N layers. An
  idle release unwraps them.
- **On the CPU beside it** (`xshared.zig`), for the others: the CPU reads x and the router logits
  where the GPU left them and writes y where the GPU reads it next, so nothing is copied. A layer
  waits once, for its x; the shared expert runs on the GPU meanwhile. A token waits 42 times.

**The kernels avoid what an Apple GPU is slow at** (guess, from published instruction tables: shifts,
integer multiplies and int-to-float conversions at a quarter of the float rate). `k_mx_sel` ORs a
code into the low bits of the half 1024.0, two columns a 32-bit operation, multiplies in float
(exact: a term stays below 2^24) and takes 1024 times the activations' sum off at the end. Bit
planes are gathered into nibbles first, eight weights an operation. A thread takes one 64-column
term of four rows; the terms are folded in group order, as the CPU does. `mv_*_q8q8` read signed
bytes the same way. `k_route` computes its exponentials in two floats, since Metal has no doubles.

Still to do: indirect command buffers instead of graphs, the rounds' kernels, the trellis formats.

## 4. Memory on a Mac (`placement_mac.zig`, `xpaged.zig`)

RAM is shared, and macOS compresses and swaps other programs' memory before it refuses anyone. So the
plan counts two kinds of memory. A **clean page of the model file** is dropped when memory is short and
read again later: it never goes to swap. **Zinc's own memory** (K/V, caches, buffers) can only be
swapped. Everything the file holds stays the first kind, and the whole leaves macOS and the user's
programs 5 GB, whatever `--ram` asks for.

| Mac | Zinc at most | trunk (file) | experts kept (file) | this chat | other chats | n-gram rows | program | own memory in all |
|---|---|---|---|---|---|---|---|---|
| 8 GB | does not start | | | | | | | |
| 16 GB | 11 GB | 2.55 | 6.42 of 12.97 | 0.69 | 0.34 | 0.50 | 0.50 | 2.0 |
| 24 GB | 19 GB | 2.55 | all 12.97 | 0.74 | 1.74 | 0.50 | 0.50 | 3.5 |
| 48 GB | 43 GB | 2.55 | all 12.97 | 0.74 | 26 at most | 0.50 | 0.50 | 27 at most |

(Computed; GiB. Other chats take their share only as they come. Measured on Linux, 25 December, the real model in a
scope of 11 GB without swap, no card, `ZINC_XTIER=paged`: Zinc's own memory 0.45 GB in a short reply and 1.05 GB at
most in serve after a prompt of 2,966 tokens; the program itself 0.25 GB; the same text with 11 and with 6 GB.)

- **Start** (`mac_start.zig`): `serve`, `chat`, `gen`, `perf` and `bench model` start only with 5.4 GB free
  (the smallest shares, 3.9, and 1.5 that stay free), else one sentence says why and names the largest
  programs. Free means what macOS can hand out without swapping: free pages, file pages, purgeable ones.
  Inactive pages do not count, other programs' memory is among them. `ZINC_NO_LITE=1` turns all of this off.
- **While it runs**: the hot experts are not copied, their file pages stay. Every other expert's pages pass
  through a window of 1 GB (2 GB when the GPU computes the experts, §8) and are given back
  (`msync(MS_INVALIDATE)` on a shared mapping). Every 2 s the experts' share follows what is free, less 1.5 GB
  and what the window takes beyond its first half GB; under macOS's memory warning it is halved, at its
  critical level it is zero, and the governor's ladder gives back the caches.
- `ZINC_XTIER=paged` runs the same tier on Linux, for tests.
- **Threads**: the pool (one thread a core, the slow ones too: every part ran faster so, §7) and serve's step thread ask macOS for the class
  `USER_INITIATED` (`engine/hardware/cpu/prio.zig`): the fast cores, one step below what the user touches. Its helpers run
  in the default class, what can wait in `UTILITY`. A thread that sleeps costs nothing in any class.
- **Prompts** go through the model 1,024 tokens at a time where the processor reads (`pf_piece.zig`): every piece uses
  nearly every expert, so those that are not kept are read once a piece. M4 with 16 GB, 27 December, `zn serve`, 4,052
  tokens, by turns: 79.8 and 85.8 tok/s with 512, 104.2 and 103.1 with 1,024, 104.4 and 103.9 with 2,048, 107.2 and 104.4
  with 4,096; no memory pressure, waiting for experts 19 % down to 2.7 % at 1,024, the longest
  piece 7.9 s and 11.4 s. 1,024 has nearly all of the gain. Its scratch is 0.37 GB (0.19 GB with 512) and comes off
  what is free for the experts while the prompt is read; with less than 8 GB to be had, or memory pressure, the piece
  stays 512. The output is the same: `zn kld` on that Mac, 383 positions of 3,072 tokens,
  512-token against 1,024-token pieces on this path, KL 0.00000 mean and largest, the same top token at all. `ZINC_PREFILL_CHUNK` decides by hand; past 1,024 the restart points cut it unless `ZINC_PREFIX_EVERY` is as large. The web page's own
  instructions are not read ahead at the start on the processor (`warm_prompt.zig`): the first message would wait behind them.
- **A short last piece** costs a whole sweep of the experts: 4,050 tokens after 111 cached ones went in 5 pieces, as
  the restart points at 1,024, 2,048, 3,072 and 4,096 cut them, the last of 65 tokens (34.2 s for 30.4 in another run,
  with the Neural Engine). `ZINC_PF_JOIN=1` joins such a tail to the piece before it, at the price of the restart point
  there. Off: not timed, and a piece over 1,024 does not fit a fixed-shape Neural Engine model.
- **Esc** (and a client that left, or shutdown) is looked at between the layers of a piece, not only between pieces
  (`pf_stop.zig`): the recurrent state is copied before a piece and put back, so the chat goes on as if that piece had
  never begun. Not yet timed on a Mac.
- No copy into RAM and no `mlock` on a Mac: both make memory that macOS cannot drop.
- **GPU**: buffers in use are wired. The trunk, the K/V and scratch are 3.5 GB of wired memory at 16 GB,
  well inside Metal's working set (11.8 GiB, §7). The experts stay on the processor there: a buffer
  wrapped around a mapped file is wired whole when a kernel reads any of it (reported for macOS 26: 8 GiB
  mapped, 2 GiB read, 8 to 10 GiB wired, github.com/antirez/ds4/issues/638), so a layer on the GPU keeps
  its rare experts in memory too. From 24 GB on, where all of them stay anyway, `Plan.gpuExperts`
  says how many bytes of them the GPU may read. No cache of experts in Metal buffers on any Mac.

**Why it swapped on 9 December.** Both tries (`--lite`, then `--ram 4`) ran the build of commit
8a728867. Its `mount.experts` read the whole 12.97 GiB experts file into anonymous memory wherever pages
are not 4 KiB, which is always so on Apple silicon, before any budget was looked at: 3.5 GB in the first 2 s,
free memory from 84% to 15% in 6 s, nothing printed yet. 0f3609a1 maps the parts instead, a few hours
later, and was never run on the Mac. Three things were still wrong after it: the pages over the budget
were "given back" with a call macOS refuses for file mappings, nothing limited the experts after the
load (the tier was Linux only), and free memory was counted with other programs' inactive pages.

**Which package.** The default experts (12.97 GiB), also at 16 GB. An all 2-bit or a mixed 2/3-bit file would fit
whole, but measured KL 0.394 and 0.312 where the first 3/4-bit file had 0.108 (`docs/reports/21`; 2 bits
with GPTQ are not measured), and the file in use now is at 0.127 prose, 0.037 code, 0.019 math (`04`). The rest of the
package: int8 trunk, n-gram table in 4 bits (+0.003 prose, +0.002 code, +0.001 math against q8g32,
`docs/reports/22`), no vision, no MTP head. 27.12 GiB, 29.1 GB on the disk. `--variant lite` of `zn pull` is the same with the head.

**The small draft head** (`~/.zinc/models/mtp-small.safetensors`, 0.48 GB) stands in for a package's full head.
`zn pull` on a Mac fetches it and leaves the full one out (1.24 GB less), if Hugging Face has exactly the file whose checksum
is in `small_pull.zig`; else the package comes whole, and `zn setup` offers to make the small head from it. With no head where Zinc looks, `zn doctor` and the start of `zn chat` say so
(`zn mtp-small --model PKG --mtp PKG --out FILE` by hand). gen and serve
find it there. While it is loaded the expert tier is 0.46 GB smaller.

**The trunk on the processor** (`trunk8.zig`, `trunk_neon.c`) multiplies int8 rows with int8 activations, a scale per
64 values on both sides: the arithmetic the GPU uses for it by default, where float activations changed no KL that could be
seen (`docs/reports/22`). SDOT for a token, SMMLA for two rows by two tokens of a prompt; both give the bits of a
plain loop. `ZINC_TRUNK_ACT8=0`: the float path, which is x86's; `=1` there: the plain loop, slow, to measure a KL.

**Apple's matrix unit** (SME2, M4 and later; `trunk_sme.zig`, `cpu/sme_dots.S`, `cpu/trunk_sme.c`) does those products for
a prompt, the same bits. On by default on macOS where `hw.optional.arm.FEAT_SME2` and `SME_I8I32` are 1 and the streaming
vector is 64 bytes; `ZINC_SME=0` off. It takes matrices of 2,048 columns or more from 64 tokens on: two threads drive the
unit (there is one a cluster) for its int32 dots of 64 columns, NEON on the others does the float part, and they take
rows of their own with SMMLA. Replies (1 to 4 rows) never use it. M4, 27 December, `zn bench sme`, 10 threads, packing
included, 64 to 1,024 tokens, against SMMLA alone, two runs:

| rows x columns | times SMMLA alone |
|---|---|
| 8192 x 2048, 4096 x 2048, 2048 x 4096 | 1.39 to 1.78 |
| 256 x 8192 | 1.21 to 1.60 |
| 8192 x 256 (stays with SMMLA) | 0.74 to 0.90 |

The real model, 4,050 tokens read in 1,024-token pieces on the processor, off/on/on/off: 98 and 91 against 105 and 101
tok/s (+9.0 %), the same answer. `zn kld` against itself, 383 positions of a 3,072-token prompt: the logits are the same
byte for byte. Pieces of 65 to 95 tokens are not measured (the unit computes in blocks of 32 tokens). Where the Neural
Engine is on (`ZINC_ANE=1`), it takes its matrices first; the unit gets what the engine leaves to the processor. The
experts' 4-bit product did not gain on the unit (docs/reports/21).

`ZINC_WARM_WRITE=K` (1 on a Mac, 0 elsewhere, where it is not measured): while a long prompt is read, the experts that written tokens used
(the server's history, xtier_keep.zig) get a say of K times the prompt's own, so that the reply after the
read finds them in memory. It changes which experts are kept, not what is computed. M4 with 16 GB, 27 December,
150 tokens written after 5K read, `zn serve`, both orders: 13.1 13.4 13.2 tok/s with 0, 15.1 15.3 15.3 15.5 14.9
with 1; the read 70 to 73 and 73 to 74 tok/s.

`ZINC_PF_NEXT` (on by default on a Mac; `0` off): a prompt is read on the processor in pieces, layer by layer, and each
layer's experts that are not in memory are asked of the drive when the layer starts (xahead.zig, 4 readers). This asks for the
next layer's too while this one's experts are computed, inside the window, so it has a whole layer's time. Only where two
layers fit the window and macOS reports no memory pressure. M4 with 16 GB, 27 December, `zn serve`, 4,080 tokens, off on on
off: 74.2 and 72.2 tok/s without, 78.5 and 77.9 with (+6.8 %); the experts' threads waited 32.6 % of the prompt's time
without, 26.8 % with; the same answer in all four. `ZINC_PF_PROF=1` prints that wait, a line a prompt.

**The Neural Engine** (`ZINC_ANE=1`, off; `engine/ane.zig`, `gpu/ane_hal.c`, public Core ML only). Where the processor
reads a prompt, a piece's trunk matrices (a GDN layer's `qkv` and `z`, attention's `q k v idx`, the PLE's two, the
output matrices) go to the engine: one model a shape, written by `ane_mil.zig`, weights as a second input. Each call
dequantizes its rows from the package into an fp16 surface, so no second copy of the trunk is kept (about 120 MB of
surfaces). Pieces of 128 to 1,024 tokens are padded to 256 or 1,024; a padded call costs a full one. M4, macOS 27, a
probe with random matrices at 1,024 tokens: 3,200 to 3,600 G multiply-adds a second with dequantizing, against 609 G
on the processor; rms error 0.0003 against fp32 with the same int8 weights (int8 activations, as the processor has:
0.007). Baked fp16 weights were faster (4,400 to 5,400 G) but are a second copy twice the trunk's size; baked int8
with a scale per 64 did not reach the engine; our rows as an int8 input, scales applied in the graph, 2,100 to 2,300 G.
The engine's rate holds with processor and GPU busy (6,500 to 6,300 G, baked weights). While the engine runs one call,
the next two weight surfaces are dequantized (the order of a layer's matrices is learned from the first piece).
The real model, M4 16 GB, 4,050 tokens read in 1,024-token pieces, off/on/on/off: 107 and 105 against 133 and 134
tok/s (+26 %), and with the next build 101 and 99 against 119 and 119 (+19 %). The logits are not the processor's:
against it, mean KL 0.019, p99 0.16, the same top token at 93.7 % of 383 positions (two piece sizes on the processor
give the same bits). Which of the two is nearer to the BF16 original is not measured yet (`ZINC_KLD_SELF=ref`), so it
stays off.

## 5. Speed

Bytes a token: the int8 trunk ~2.4 GB (all of it is read each token, lm_head included) plus
the routed experts, 8 × 40 slices of the file: 0.31 GB at 9.22 GiB, 0.44 GB at 12.97.

**Kernels measured on the M4**, 25 December, made-up matrices, no model:

| | 4 threads | 10 threads |
|---|---|---|
| trunk, a prompt: int8 kernels / float path | 392 / 100 GMAC/s (4.6 / 17.9 ms a token) | 619 / 163 (2.9 / 11.0 ms) |
| trunk, writing: int8 kernels / float path | 73 / 47 GMAC/s (31.7 / 48.8 ms a token) | 103 / 64 (22.4 / 35.8 ms) |
| hyper-connections (BF16), writing | 131 us each, 10.6 ms a token | 98 us, 7.9 ms |

**Replies measured** on the M4 Air with 16 GB, the real model, on the processor, two runs each: code at 22.2 tok/s with
the small draft head (§4) and 17.7 without drafts; a 2,000-word text at 16.8 and 16.3. The GPU against the processor
is in §8: there a whole reply ran at 21.2 to 26.7 tok/s on the GPU and 18.6 to 22.5 on the processor, five prompts.

How often the SSD is read: 8 to 15 experts a token by the use counts of real chats on the PC with the best
possible choice, 21 to 46 in a replay of two synthetic traces with this tier's policy (their tail is fatter than the
model's). A long prompt costs more than its arithmetic: each chunk of it uses nearly every expert, so the 6.5 GB that are not kept
are read again for every chunk. For 3,000 new tokens on 16 GB that makes about half a minute (derived: experts 7 s, trunk 9 s, SSD
10 s). It is paid once for an agent's instructions: serve keeps the state after them on the disk (`28`), on a Mac's
processor as soon as they are read. In the run on Linux above, 4 threads and an SSD of 0.75 GB/s, 2,966 tokens took 101 to 140 s.

## 6. Building and testing on the Mac

1. **Install Zig 0.17.1** (the version this repo builds with; `zig version` on the Linux box).
   Download `zig-aarch64-macos-0.17.1.tar.xz` from ziglang.org/download, unpack it, and put
   the directory on `PATH`. `brew install zig` works only if it gives 0.17.1.
2. **Build:**
   ```
   git clone https://github.com/bybrooklyn/Zinc.git && cd Zinc
   zig build -Doptimize=ReleaseFast          # = --release=fast; the binary is zig-out/bin/zn
   ```
   No Xcode or SDK is needed: Metal loads at run time. If macOS refuses to run the binary,
   `codesign -s - zig-out/bin/zn` (Zig signs ad hoc already; this is a fallback).
3. **Get the model:** `zn pull` (42 GB), or `zn pull --variant lite` (31 GB). For a smaller one of your own,
   make the files on a Linux box; the 112 GB checkpoint has no place on a 256 GB disk:
   ```
   zn zir build --model ~/.zinc/models/raw --experts ~/.zinc/models/experts.q4x \
       --out ~/mac/pkg --no-vision --ple-codec q4g32           # trunk int8 + experts + PLE
   zn zir verify --allow-unsigned ~/mac/pkg                    # and once more on the Mac after the copy
   ```
   This gives 27.12 GiB (trunk and embeddings 3.2, experts 12.97, PLE 10.9; measured). Copy it over,
   for example `rsync -a --progress ~/mac/pkg mac.local:zinc/`.
4. **Run:**
   ```
   zn doctor                                  # chip, kernel table, memory, Metal, budget
   zn gen --model ~/zinc/pkg --prompt "Hello" --max-tokens 64
   zn bench model --model ~/zinc/pkg
   ```

### Test checklist (on the device)

- [ ] `zig build test-all --summary all`: includes `kern_test` on the real CPU (expect the
  `i8mm` table on an M4) and the HAL signature test. The Metal tier is
  `ZINC_METAL=1 zig build test-gpu` (a test that needs an unported kernel skips).
- [ ] `ZINC_KERN_LIST=1 zig build test -Dtest-filter="active table"` prints `kern: i8mm`,
  `dot`, `neon`, `scalar`.
- [ ] `zn doctor`: the Machine section shows the M4, `i8mm`, the memory pressure, the Metal
  device with its working set and largest buffer, and the experts budget.
- [ ] `zn metal-check`: PASS on every line. A compile error prints the Metal compiler's
  message: send it back.
- [ ] `zn gen` smoke on the package: coherent text.
- [ ] `zn bench model` (CPU path): tok/s, and RSS against `zn doctor`'s budget. Watch memory
  pressure in Activity Monitor.
- [ ] `ZINC_ISA=dot` and `ZINC_ISA=neon` against the default: `zn bench experts` and
  `zn bench model` numbers.
- [ ] `ZINC_METAL=1 zn bench model`: does the GPU matvec path run, and is it faster?
- [ ] `sysctl iogpu.wired_limit_mb` before and after raising it: does `zn doctor`'s working
  set change?

## 7. First run on the M4 (2026-12-08)

MacBook Air M4 (4 P + 6 E cores, GPU family 9), 16 GB, macOS 27.2, Zig 0.17.1 native; Xcode
is installed but not its Metal toolchain, which nothing needs. All numbers **measured** there.
It is fanless and had 5-13 of background load (mediaanalysisd, suggestd): the same bench run
again, or in another order, moves 20-30%, so the tables give the best of several runs.

- **Tests** (before the test tiers, every test in one run): 711 pass, 143 skip; `ZINC_METAL=1`
  725 pass, 129 skip (a test that needs an unported kernel skips); `ZINC_ISA=neon` and `dot`
  pass too. Tables found: i8mm, dot, neon, scalar.
- **Metal:** working set 11.8 GiB (not 10.7), largest buffer 8.9 GiB. `zn metal-check`: 36 of
  36 PASS, every MSL kernel but the empty `k_spin` (`k_mx` bit-exact in all formats; the
  hyper-connection and GDN kernels against `hyper.zig` and `gdn.core`). With `ZINC_METAL=1` the tiny
  model decodes on per-matvec GPU calls (the device step needs unported kernels): the same 24
  token ids as the CPU, at 119 tok/s against 6500, as each round trip costs ~180 µs.
- **What broke on first run** (fixed, one commit each): `zn serve` could not listen
  (`SOCK.CLOEXEC` is a std.posix shim on Darwin); the file tools' openat2 and stdio MCP's
  pidfd_open ran raw Linux syscalls (now `O_RESOLVE_BENEATH` and kqueue); `zn status`, `zn
  stop` and restart read `/proc`; `/zinc/stats` and `zn bench model` read only `/proc`; `zn
  plan` counted the working set as VRAM; doctor said 0 GiB free and sent you to `zn setup`;
  three test harnesses hung (8 KiB socket pairs, `accept` not woken by `shutdown`, warm's hook).
- **Not yet:** the runtime plan under `ZINC_METAL=1` still counts the working set as VRAM
  beside RAM, and copies the trunk into Metal buffers beside its file pages (§4 has the rule).

| One P-core, 2048x512, GMAC/s (gemv / gemm of 8) | BP2 | BP3 | Q4 | Q8 |
|---|---|---|---|---|
| i8mm | 32.6 / 87.8 | 21.7 / 75.2 | 72.1 / 103.7 | 77.0 / 94.5 |
| dot | 32.6 / 84.1 | 21.7 / 72.3 | 72.1 / 99.4 | 77.0 / 92.8 |
| neon | 23.6 / 40.2 | 17.3 / 37.3 | 42.8 / 43.8 | 43.3 / 42.1 |
| scalar | 1.8 | 2.5 | 6.8 | 2.3 |

| Decode expert phase, 8 of 256 random experts (10.9 MB a layer) | 4 P threads | 10 threads |
|---|---|---|
| memory read alone | 72 GB/s | 100 GB/s |
| i8mm or dot (the same gemv) | 270-345 µs a layer (11-14 ms a token) | 189-218 µs (7.6-8.7 ms) |
| neon | 318-442 µs | 232-271 µs |
| Metal `k_mx_sel`, queued / a sync each layer | 552 / 830 µs | |

- The CPU kernels are compute-bound (about 2x the read time). The GPU's `k_mx` runs at half
  the CPU's speed: a bit at a time, one simdgroup a row tile. It needs the CPU's decode tricks.
- Prefill, batched (SMMLA): 285 GMAC/s on 4 P threads, 436 on 10 (dot 238 / 397, neon 115 / 196).
- Metal int8 matvec (`zn bench gpu`): 23-25 GB/s on 1 MB matrices, 63-72 at 16-32 MB, with a
  ~12 µs floor a call. The 32-token column waits for `mm_q8q8`.
- `zn bench step|rows|round|vram|prefill` stop at the first unported kernel.

## 8. The GPU path's stalls and how much is wired (2026-12-26)

**Measured** on the MacBook Air M4 with 16 GB, macOS 27.2, with `ZINC_XGPU=1` and `ZINC_METAL_DRAFT=1`: replies of 400
tokens, always the likeliest token, with and without a change by turns. The path was off by default when these were measured; how it is chosen now stands at the end of this section.

Some whole replies are about 10% slower than others with the same text. In those, single rounds stall in two ways: the
round's end comes some 50 ms late (an *end wait*, counted over 30 ms), or the choice of a layer's experts comes 6 to 27 ms
late, sometimes more. Fast replies have neither.

| One prompt, about 227 rounds a reply | End waits in each reply |
|---|---|
| 55% of the memory wired | 14 to 30 in 40 slow replies, 0 in 14 fast ones |
| 52% | 7, 0, 10 |
| 50% | 1, 1, 1 |
| 48% | 0, 0, 0 (and 0 in 8 replies to four other prompts) |
| 55%, no filler (`ZINC_METAL_FILL=0`) | 1, 0, 0 |
| 55%, the wired sets on the filler's queue too | 0, 0, 0, 0, 1, 0 (another prompt: 1, 0, 0) |
| 48%, the wired sets on the filler's queue too (the default) | 0 in 14 replies, and in 8 to four other prompts |

- **What follows from it:** the wired sets belong to both queues, and 48% is the default share. Without the change to the
  queues, 48% was about as fast as 55% (2% slower to 5% faster over five prompts, two or three replies each). With it,
  55% is about 4% faster on the one prompt tried (24.3 against 23.4 tok/s, three replies each by turns). The default leaves
  1 GB more to other programs; `ZINC_XGPU_WIRED=55` takes the speed. 48% is the largest share tried that had
  no end wait, on this one Mac. No limit that macOS reports lies near it (it recommends up to 12,124 MiB, the device had 7,000 to 7,700).
- **A reading, not shown:** when the GPU goes from the filler's queue, which had no residency set, to ours, macOS does work
  that grows with what is wired.
- **Did not help:** threads that stay awake or poll, work sent only when its experts are there, asking for residency
  again before each round.
- **Open, and left so:** the late choices of a layer. They get fewer with the sets on both queues but do not go, also with no
  program open that reads the GPU's counters. Over ten replies to the prompt that has the most of them, 0 to 24 a reply, they
  cost 0.35 to 0.7 ms of a round's 74. Why one reply is slower than the next is not known.

**File pages of experts that are not kept** (the window, `xpaged.zig`), 1 against 2 GiB on the GPU path, 48%, same texts,
tok/s of whole replies, by turns: code 22.3 / 23.8 and 1,000 tokens 20.6 / 21.4 (three replies each); 500 tokens 26.4 / 27.4,
question 23.2 / 23.2 and 2,000 tokens 21.8 / 22.0 (two each). So 2 GiB there; the processor's path was not measured and keeps
1 GiB. In these runs the experts' share did not yet make room for the larger window; now it does.
With that (two replies each by turns, 400 written, after a warm-up, same texts, nothing swapped): code 22.9 / 23.9, 500 tokens 26.3 / 26.9,
1,000 tokens 21.1 / 21.9; at most 8.5 GB wired, at least 5.3 free.

**Asking the drive early** for what a draft's words routed to last time, on the GPU path, with / without
it: with a window of 1 GiB code 22.5 / 23.3 (three replies each), with the 2 GiB above code 24.9 / 24.9 and 1,000 tokens
21.9 / 21.8 (two each). A dead end there: no gain from turning it off, so it stays on. The processor's path, with 1 GiB, was not asked.

The processor alone and the GPU path with these defaults and 1 GiB, tok/s, the mean of two replies each by turns, both with the small
draft head and the same rule for how many words it drafts:

| Prompt | Whole reply, processor / GPU | After 150 words |
|---|---|---|
| code | 22.2 / 23.0 (+4%) | 21.6 / 23.6 |
| question | 22.5 / 23.7 (+6%) | 22.9 / 25.0 |
| 500 tokens | 21.3 / 26.7 (+25%) | 23.2 / 28.6 |
| 1,000 tokens | 19.3 / 22.2 (+15%) | 21.2 / 23.7 |
| 2,000 tokens | 18.6 / 21.2 (+14%) | 19.7 / 22.7 |

The whole Mac had at most 8.6 GB wired and at least 4.8 GB free or easily freed; with the processor alone 1.9 GB and 10.9.
Nothing was swapped out. Two replies are few: the processor's two at 1,000 tokens were 18.3 and 20.2.

**Copied text** (`ZINC_COPY_SHORT`, on where the GPU checks drafts; `0`: off): when the reply writes again what the chat already
holds, the round's 3 drafts come from that text, not from the head. M4, 16 GB, a file rewrite with one rename, two turns each by
turns: 25.8 -> 29.0 tok/s; code and prose as before; the same text. Longer rounds for such text were tried and gain nothing
(`docs/reports/21`).

**What a round costs when hardly anything is read** (eight words over and over; the median of 78 one-row rounds with 4 to 15
experts missing, none from the drive): 43 ms, 0.9 of it reads. Each kernel by itself, one row: the trunk's matrices 26.7 ms (565
launches), the experts 6.2 (120), the other 606 small launches 6.2; beside them the n-grams on the processor 1.6 and the gaps
between command buffers 1.0. That is all of it, so nothing overlapped. With four rows the router's product cost 87 us a layer
against 23 for one row (its sums lay in an array that a loop counted through), and the GDN 6.3 ms a round against 1.2: a round
goes over each layer's state twice, once to try the rows and once to keep those that were right.

Launches that need nothing of each other now run side by side (`Gpu.noBarrier`, `ZINC_DEV_APART=0` to compare): a layer's
projections of the same input, the shared expert beside the routed ones. The router has kernels for 2, 3 and 4 rows. Measured with
the words given, by turns (old, new, new, old), the middle round without reads and wiring; every row had the bits of a step:

| Rows a round | one after another | side by side |
|---|---|---|
| 4 | 58.1 ms | 56.3 |
| 3 | 53.0 | 52.2 |
| 1 | 42.3 | 42.5 |

The router's product with four rows went from 87 to 25 us a layer, 2.5 ms a round, each kernel by itself and against an older run.
What the two give in whole answers was not measured by turns. A dead end: int8 products that unpack the activations once for all rows,
in threadgroup memory or as halves or floats: nearly every size and number of rows was slower than the kernels there are (4096 x
2048 with four rows: 54 GB/s of weights at best, against 73).

**Which of the two writes the answers** is decided when a model starts (`mac_pick.zig`), and one line says it. The GPU does
when all of this holds, else the processor:

- The chip is a plain M4 and the Mac has 16 GB, as measured. M4 Pro and Max, M5, older chips and other sizes: by hand.
- 10.5 GB (9.8 GiB, as the line prints it) are free or freed without a loss. In the runs above the free memory went from 12.3 to 4.8 GB,
  so the GPU path takes up to 7.5, and 3 stay for other programs.
- What the whole Mac has wired, and 5 GB more, fits into 48%. So the trunk, a chat and some experts have room, and the whole
  stays below 10 GB.
- macOS does not say that memory is short.

With less than that, another program holding the rest all the time (500 token prompt, 250 written, tok/s by turns; same Mac):

| Free at the start | processor | GPU by hand |
|---|---|---|
| 12.3 GB (the runs above) | 21 | 26 |
| 9 GB | 12.4, 14.6 | 15.3, 14.8 |
| 6.5 GB | 5.8 | 3.7, stopped: macOS began to swap |

At 9 GB the two are level, so the limit stays. With little free, `--gpu 0` makes a Mac swap. Free memory decides more than
anything else here: 9 instead of 12 GB cost each of the two about a third or more of its speed.

By hand: `--gpu off` or `--gpu 0`, else `ZINC_GPU=cpu` or `metal`, else `"mac_gpu"` in `config.json`. `ZINC_METAL=1` picks each
part by its own variable, as the tables above were made. The processor reads the prompts and drafts either way.
The choice stays until the model is loaded again. When memory gets short during an answer, the GPU gives experts back (half at
macOS's warning, all when it is critical) and copies them from the file's pages instead: slower, the same words. The trunk and
the chat are then wired only while the GPU computes a word with them.
