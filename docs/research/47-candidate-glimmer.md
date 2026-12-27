# Candidate: Muse Glimmer 1.5 30B

A candidate for the second model Zinc runs, written down on 27 December 2026. Nothing is built and nothing is decided.
Every speed for Zinc below is an estimate; we have not run this model ourselves.

## What it is

[Muse Glimmer 1.5 30B](https://huggingface.co/meta-models/Muse-Glimmer-1.5-30B), Apache 2.0. It is dense: no experts, so
all 26.5 billion text weights are read for every token (Qwen4 reads about 1 billion expert weights a token).

- 52 layers, hidden size 6656, 32 query heads, 2 key/value heads.
- Three layers with a sliding window of 2,048 tokens, then one global layer, and so on.
- Its own tokenizer, chat format and tool format; vision; a DFlash-2 drafter.

## Why it is interesting

It keeps its quality at few bits. Ora's [GGUF files](https://huggingface.co/oracomputing/Muse-Glimmer-1.5-30B-Ora-GGUF)
give each layer its own format by how sensitive it is, within a size budget. Their numbers:

| File | Size | Score against the original, eight benchmarks | KL |
|---|---:|---:|---:|
| 3.1 bit | 10.7 GB | 100.1 % | 0.050 |
| 2.5 bit | 8.9 GB | 98.9 %, with losses on GPQA and MBPP+ | not given |

How they measure sensitivity is not published. Their KL comes from other texts than ours, so it does not compare
directly with our goal of 0.040. On an RTX 5060 Ti 16 GB they report 33 and 37 tok/s, and about 50 with the drafter.

For a smaller model, [their blog](https://www.oracomputing.com/blog/where-the-bits-go) shows a trellis code far ahead of
the GGUF formats at the same 2.8 bits (71.3 against 59.0 points). Zinc has a trellis code and a mixed-precision
compiler, both only for Qwen4's experts so far.

## What it could do in Zinc (estimates)

| Machine | 2.5 bit | 3 to 3.1 bit |
|---|---|---|
| 8 GB card, rest in RAM, taking turns | 15 tok/s | 10 |
| the same, every layer split so card and processor work at once | 25 to 30 | 15 |
| the same, with faster RAM and no monitor on the card | 40 | 20 |
| 16 GB card, before drafting | 46 | 39 |
| Mac M4, 16 GB | 10, perhaps 15 to 20 with drafting | 8, tight in memory |

- On 8 GB, drafting may gain nothing: the drafter takes room on the card, and the processor must compute every drafted token.
- Reading prompts is the weak side. A base M4 may read about 80 tok/s, so a 5K prompt takes about a minute.

## What Zinc lacks

1. Support for more than one model: about 57 files refer to Qwen4's shapes. `src/engine/descr.zig` only fixes kernel widths.
2. A key/value cache with a sliding window.
3. A dense path on the card and on the processor, with kernels 6,656 wide at 2.5 to 3 bits, and layers split between both.
4. The tokenizer, chat format and tool parsing.
5. The compiler for dense layers, the drafter, vision.

By feel, 8 out of 10 in difficulty. Gemma 4 26B-A4B is a 6, since its experts fit what Zinc already does, but it is
older. Points 1 and 2 are the same work for both.

## Before any code

Run both Ora files in llama.cpp on our own coding tasks, beside Qwen4. If Glimmer is not clearly better at something, it
does not earn the work: on 8 GB it will be several times slower than Qwen4.
