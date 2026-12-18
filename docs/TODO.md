# ZInC TODO (updated 2026-12-18)

## Now
- [ ] Quantization goal: smallest weights read per token (excl. PLE), mean KL ≤ 0.03 overall and per text,
      p99 ≤ 0.50, serve ≥ ~160 tok/s. Log: reports/kl-base/DECISIONS.md.

## Speculative decoding (after the quantization goal; order matters)
1. [ ] Fix the 3-row verify cap: PLE conv ring holds 3 frames (verify_dev.zig:135-143). Save/restore the ring
       (~96 KB) so a round can verify 8+ rows. Blocks DFlash2 (5.78 tok/round offline on code) and DFly2.
2. [ ] DFlash2 shortlist vocabulary: reuse the 32K MTP vocab + up to 1,024 context tokens (Basalt), local->global
       ID map, full-head fallback. 248,320 -> 33,792 rows scored (-86%). Draft cost today ~3.7 ms a round.
3. [ ] Keep the 5 DFlash2 hidden-state taps in VRAM: Taps.fetch does 5 blocking reads + CPU transpose
       (taps.zig:139-145); gather on the GPU into the FC projection instead.
4. [ ] CUDA-graph capture of the fixed-shape DFlash2 proposal block (DevSide.begin disables graphs today).
5. [ ] Multi-row GPU routing in verify (extend xroute.zig; hit/miss lists on device; publish only misses to CPU).
- Skip: two-stage INT8 head screen (greedy only; serve samples at T=1.0).
- Source: external review vs Basalt/Basalt-Ada, 2026-12-18 (it read GitHub commit a6ef324, not local 3c8d5dca).

## Kernels (after the quant formats are chosen; DECISIONS.md D4)
- [ ] Resident-expert GPU kernel for tcq3 (only k_xc_mv exists; prefill runs tcq3 on the CPU).
- [ ] int8/FP8 tensor-core multi-row verify kernels (after the 3-row cap fix). cp.async works on sm_89; TMA does not.

## Merge candidates (branches pushed 2026-12-18)
- [ ] wip/1218-review: 5 fixes, +3.6 to 5.4% serve, text identical -> make switches default on, merge.
- [ ] wip/1218-tinyk: ~+1%, recheck on a quiet CPU.
- Dropped: wip/1218-l2pf, wip/1218-graphlaunch (no gain).

## Models
- [ ] Build satellitedown v3 (base + 7 rank-1 out_proj edits; edit sign unknown -> refusal test decides).
- [ ] DFly2: test shisuiki v2 (ships reference code) instead of aktor-lab (no code; our rebuild scored ~1.0).
- [ ] Retest MTP / DFlash2 / lookup on the final base-Qwen recipe.
