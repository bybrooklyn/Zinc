# Quantization goal: decisions log (2026-12-18)

Goal: smallest weights read per token (excluding PLE), mean KL ≤ 0.03 overall and per text, p99 KL ≤ 0.50,
routers/norms/hyper-connections BF16, vision BF16 on CPU, MTP acceptance drop < 5%, serve decode ≥ ~160 tok/s.

## Facts the decisions rest on (measured today unless marked)

- Weights per part (base Qwen, counted from shard headers): routed experts 32.21 B, PLE 20.50 B, GDN attention 1.01 B,
  MTP head 0.86 B, lm_head 0.51 B, embedding 0.51 B, vision 0.45 B, norms + hyper-connections 0.34 B, QSA attention 0.29 B,
  shared experts 0.13 B, routers 0.02 B.
- **Read per token** (computed): active routed experts = 8/256 of 32.21 B = 1.01 B. Trunk read in full every token:
  GDN 1.01 + QSA 0.29 + lm_head 0.51 + shared 0.13 = 1.94 B, plus fixed BF16 parts (norms/HC 0.34 + routers 0.02).
  Embedding: 1 row a token (negligible). **So the trunk is about 2× the active experts in weights read per token.**
  The trunk's bits matter as much as, or more than, the experts' bits for the size goal.
- Weight error, round-to-nearest, Hadamard (reports/nvfp4/result.txt): int4 g128 0.117, int4 g128+zero 0.100,
  NVFP4 0.095 (4.5 bpw), int4 g32 0.097. NVFP4 ≈ int4 at equal bits.
- GPTQ held-out error, base Qwen (errors.log, layers 0-29 so far): tcq3 ≈ 0.78× bp3 on gate_up and down.

## D1. How to find the smallest expert bit mix that keeps KL ≤ 0.03

| Option | Pros | Cons |
|---|---|---|
| A. Uniform sweeps (bp3/q4, q4/q4, tcq3/q4, q4/q8), pick the smallest that passes | simple; every number is a real KL | coarse: one format for all 40 layers wastes bits on robust layers; 15 min per point |
| B. `zn kld --xsens` (real KL per layer, one format lower) + error table → `zn alloc` predicts any per-layer mix; build and verify the 1-2 best | per-layer, measured sensitivity; xsens runs on the quantized GPU path (fast); tools already built | xsens only measures "one format lower" from bp3/q4, so predictions for higher bits are extrapolated; needs a 1 MB/token full-logit BF16 reference |
| C. Quantize every layer once per format, splice layers, greedy search with real KL | exact KL for every mix; no GPTQ reruns | needs a new splice tool (hours); greedy over 80 groups is still many runs |

**Decision: B, with 2 points from A (bp3/q4 is needed anyway as the xsens base; q4/q4 as a calibration point above it).**
Re-check: A alone wastes bits; C costs hours of new code before any number. B uses built tools and real per-layer KL.
Fall back to C only if B's predictions miss the verified KL by more than about 30%.

## D2. How to measure the trunk's share of KL

| Option | Pros | Cons |
|---|---|---|
| A. Measure experts with a BF16 trunk, then trunk tiers (q4 / q6 / q8 / tiered) with the chosen experts | separates the two; additive approximation is fair at small KL | additivity is approximate |
| B. Only measure full recipes (trunk + experts together) | the true end number | cannot tell which part to change when it fails |
| C. Trunk with BF16 experts (CPU BF16, 0.2 s a token) | cleanest isolation | ~9 min a run on the CPU, and it is slow to iterate |

**Decision: A**, then confirm the final full recipe as in B. C only if A's sums disagree with B by more than about 30%.

## D3. Reference for KL

- Screening: 512 tokens a text, top-64 (`/mnt/AI_Drive/Models/ZInC/kl-ref-base-512`), 475 s to make.
- xsens needs a full-logit reference on one text: `sens_text.txt` (the last 1,800 chars of each of the 5 texts, so it
  does not overlap the screening reference), 1,024 tokens, ~1 GB.
- Final confirmation: 4,096 tokens a text (goal rule).

## D4. When to add Ada-specific kernels (dp4a / int8 & FP8 mma / cp.async)

Verified on sm_89 by compiling: cp.async yes; cp.async.bulk (TMA) no (sm_90); mma s4, s8, e4m3 yes; dp4a yes.
ZInC uses dp4a in 71 places, mma.sync once, cp.async never. tcq3 has no resident-expert GPU kernel (only k_xc_mv in
the VRAM cache; prefill runs tcq3 on the CPU, docs/30).

| Option | Pros | Cons |
|---|---|---|
| A. Kernel agent now | parallel | CPU builds slow the GPTQ runs; formats not chosen yet; multi-row gains blocked by the 3-row cap |
| B. After the formats are chosen, kernels for exactly those formats | no wasted work; targets the speed floor | 1-2 h later |
| C. Only what the speed floor needs | least work | may miss easy wins |

**Decision: B (includes C).** First likely kernel: resident tcq3 matvec. Tensor-core verify kernels after the 3-row cap fix.
