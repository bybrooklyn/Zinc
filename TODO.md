# TODO

What to work on next. An item leaves this list when it is in `dev`, or when its result is in `docs/reports/` or `docs/research/`.

## Speed
- [ ] **Depth sweep.** Rounds of 3, 8 and 9 words first: time, bytes read and jobs started for each part. Wider rounds need two changes: the n-gram history has room for 9 words a round (`Verify.maxTokens`, keep that guard), and from 14 words on a round runs without CUDA graphs and without GPU routing (`graph_len`), so its time would not compare. The sweep decides whether long copies of code are worth guessing.
- [ ] **Drafter confidence on the GPU** (branch `tmp/drafter`): 0.2 ms less a guess, but the full benchmark could not tell the difference. Measure again.
- [ ] **GDN kernel over four blocks** (branch `tmp/gdn`): 14.4 to 12.2 us alone. Measure again in full rounds.
- [ ] **Which experts come next:** try a predictor that only counts past uses.

## Smaller or better experts
- [ ] **4-bit trellis experts:** the format and its kernels are in `dev`, no file is published. Decide whether smaller files make up for slower kernels.
- [ ] **Faster `zn quant --gptq`** (branch `tmp/gptq-fast`): decide on `--walk-cache`, then merge.

## Tests of the whole thing
After the speed work.
- [ ] **Does it still know when it doesn't know?** The same questions to the original model and to ours: things nobody can know, a wrong claim in the question, things to look up with a tool. KL does not show this.
- [ ] **A small website change, visible within 5 seconds:** from the request in the coding agent to the change in the browser, split into reading, thinking, tool calls and writing.

## More models
In this order, one at a time. Nothing here starts before Qwen4-35B-A3B is finished.
1. [ ] **Qwen4-35B-A3B, fully:** the speed and expert work above.
2. [ ] **[Agent-Venus 35B-A3B](https://huggingface.co/inclusionAI/Agent-Venus-35BA3B)** (Apache 2.0): Qwen4-35B-A3B trained further for tools, files, browser and desktop. The same structure, so little new code, but it needs its own experts files.
3. [ ] **[Muse Glimmer 1.5 30B](https://huggingface.co/meta-models/Muse-Glimmer-1.5-30B)** (Apache 2.0): for coding and agents. Dense, without experts, so every token reads all of its weights: about 14 GB at 4 bits. DFlash2 drafters are public. The first model beside Qwen4, so this is where the engine learns to run more than one.
4. [ ] **[Nemotron 3.5 Bolt E4B](https://huggingface.co/nvidia/NVIDIA-Nemotron-3.5-Bolt-E4B-4GB):** small enough to sit on the GPU whole, with a public DFlash drafter.
5. [ ] **[Nemotron Cascade 3 30B-A3B](https://huggingface.co/nvidia/Nemotron-Labs-Cascade-3-30B-A3B):** a coding model with experts, which the expert cache suits. Needs Mamba-2 layers. No drafter found yet. Check its licence before shipping files.
6. [ ] **[NemoChonk Nano 95B-A7B](https://huggingface.co/mistralai/NemoChonk-Nano-95B-A7B-Preview)** (Mistral 5 Nano): 512 experts a layer, about 45 GiB of them at 4 bits, and its own kind of linear attention. Has an MTP drafter. Check its licence before shipping files.

## Code
- [ ] **First thing after the next big release:** split `src/engine/` into smaller folders, and put the CPU and GPU kernels under `src/kernels/`. Merge the open engine branches before it. Only move files and fix paths (#110).
- [ ] Go through the settings that are still experiments: keep, make an option, or remove.
- [ ] One test fails on some PCs: `k_inject_rms_q4 equals k_inject_rms_q` (GPU).
- [ ] On ARM Linux (in an emulator) an experts file made in memory and one made with streaming differ by a step in some weights: `end-to-end: fill vs fillStreamed with --rotate`.
- [ ] One Windows test depends on timing: `Stop while a tool runs keeps its step`.
- [ ] **One wait instead of two for a cached layer** (branch `archive/2026-12-oneget`, the part of the 18 December bundle that `dev` lacks): the router's numbers and the layer's input come from the card together. On 22 December 53 waits a round became 28, and a round 12.3 to 11.9 ms, which may be chance. Bring it to today's `dev` and measure.
