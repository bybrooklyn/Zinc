# 09 — Open questions

What is settled is in `01-decisions.md`, what is measured in `benchmarks.md`, and the state of each audit item in `22`. This page says where a question stands now. How it got there is in git.

## Open

1. **Memlock limit.** Not needed any more, and never measured. The experts are locked in RAM when the memlock limit allows it. When it does not, `serve` and `chat` take a cgroup memory floor where every slice above grants one (`src/operating_systems/resid.zig`), and else copy the experts into anonymous memory, about 6 s at the start. A stock systemd desktop grants no floor, so there it is the copy, which can be swapped out when RAM is very short. Open: speed with the lock held against the copy.

2. **PLE on the GPU.** The kernel exists (`k_ple_core`, `ZINC_PLE_GPU=1`) and is off. Open: whether it saves time in real decode. Attention does run on the GPU, by default.

3. **Is drafting worth it on ordinary text?** The MTP head, the DSpine2 drafter and prompt lookup are built, and `serve` uses what is there. Code gains; prose and a chat after a long prompt gain nothing or lose a little (`benchmarks.md`). Open: when to leave the head off.

4. **1M tokens on the real model.** The longest prompt that ran is 325K, and the fact hidden in it was found. 650K ran out of RAM on 30 GB. Past 1M, selection is tested without the model only (`docs/35`).

5. **The gate on prose.** Code and math pass, prose does not (`benchmarks.md`, `zn gate` on 1.1.1). Open: what lowers it at the same size.

6. **Real tasks as a gate.** `zn eval` has coding, tool calls, recall and math (`docs/40`). No score of the real model is recorded, and nothing refuses a pack because of one.

7. **A second kind of GPU.** Vulkan, HIP and Metal backends are built (`docs/13`, `docs/37`, `docs/32`). Open: tuned kernels and measured speeds on them.

## Closed

- **Which chat template is right?** The base model's (`Qwen/Qwen4-35B-A3B`). `src/engine/tokenizer/chat.zig` follows it and `src/tests/testdata/chat_cases.json` checks it byte for byte. The OBLITERATED edit changes weights only. The `chat_template.jinja` in that folder is a simplified rewrite (no handling of thinking, and `{%-` strips the newlines after `<|im_end|>`) and must not be used.
- **Calibration text.** A balanced mix (`calibration_texts/mix`) and text the model writes itself, never the texts the KL is measured on (`docs/04`).
- **Image input.** Built. The vision tower matches transformers, and `serve` takes pictures in all three APIs (`docs/27`).
- **Free RAM on a normal day.** 30 GB with a busy desktop runs the 3/4-bit experts.
- **VRAM expert cache: do few experts do most of the work?** Yes. Over 511 tokens of `docs/04` the busiest 10% of a layer's experts take 53% of its routing choices, the busiest 25% take 81%, and 72 of 256 go unused. The cache is built (`src/engine/experts/vram_cache/xcache.zig`) and on by default.
- **MTP at 4 or 3 bits.** No. The checkpoint has no MTP weights, and the base model's head is used in BF16 from its own file.
- **Fewer than 3 bits for the experts.** 2-bit (KL 0.394) and 2/3-bit mixed (0.312) lose too much. 3-bit `gate_up` is the floor.
- **PLE table.** Extracted once as int8 with the most read rows in BF16, read from the SSD, with a cache of rows in RAM (`docs/16`, `zn ple-extract`).
- **K/V format.** int8 on CUDA, BF16 elsewhere, NVFP4 when RAM runs short (`docs/35`). No 2-bit.
- **Speculative depth.** It adapts to each conversation. `--spec N` is the most, `--spec 0` turns drafting off.
- **Long context against short turns.** Agents' turns read only what is new: snapshots in memory and on disk (`docs/28`).
- **Determinism.** Speed first. `ZINC_EXACT=1` gives the same text word for word, for tests.
- **Domain LoRA.** Out of scope.
- **Name.** The project is Zinc. `zinc` opens the coding agent, `zn` is every other command.
