# Zinc (Zig INference Core)

[![CI](https://github.com/bybrooklyn/Zinc/actions/workflows/ci.yml/badge.svg)](https://github.com/bybrooklyn/Zinc/actions/workflows/ci.yml)
[![License: MIT or Apache-2.0](https://img.shields.io/badge/license-MIT%20%7C%20Apache--2.0-blue)](LICENSE-APACHE)
[![Zig](https://img.shields.io/badge/Zig-F7A41D?logo=zig&logoColor=white)](https://ziglang.org)
[![CUDA](https://img.shields.io/badge/CUDA-76B900?logo=nvidia&logoColor=white)](docs/)
[![Contributions welcome, AI too, DCO](https://img.shields.io/badge/contributions-welcome%2C%20AI%20too%2C%20DCO-brightgreen)](CONTRIBUTING.md)
![Made by queer people](assets/badges/made-by-queer-people.svg)

Qwen4-35B-A3B on a gaming PC with an 8 GB graphics card. One program, written in Zig and C, for CUDA, Vulkan, HIP and Metal.

The original model is 112 GB. Zinc's version is a 42 GB download. What every token needs stays on the GPU, the experts run on the CPU, and a 22 GB table is read from the SSD as it goes.

**The default model has its refusals removed.** It is [OBLITERATUS's version](https://huggingface.co/OBLITERATUS/Qwen4-35B-A3B-OBLITERATED) of Qwen's.

## Install

Linux and macOS (Apple Silicon):

```sh
curl -fsSL https://raw.githubusercontent.com/bybrooklyn/Zinc/main/install.sh | bash
```

Windows, in PowerShell:

```powershell
irm https://raw.githubusercontent.com/bybrooklyn/Zinc/main/install.ps1 | iex
```

Then:

```sh
zinc          # the coding agent, in the folder you are in
zn serve      # chat UI and APIs at http://127.0.0.1:8080
zn claude     # or codex, pi, hermes, opencode
```

From source: [quickstart](docs/quickstart.md). More in [docs/27](docs/27-status.md).

**Needs:** Linux or Windows, a CPU with AVX2 (AVX-512 is faster), an NVIDIA (GTX 10-series or newer), AMD or Intel GPU with 8 GB, 30 GB of RAM (16 GB with `--lite`), and 45 GB of disk. Workspace file tools need Linux 5.6 or newer. CUDA on Windows is not validated yet. [macOS](docs/32-apple-silicon.md) is a preview.

## Speed

Zinc 1.1.1 on an RTX 3070 Ti 8 GB and a Ryzen 9700X, 16 December 2026, Discord closed.

| | today | target |
|---|---|---|
| Decode | 84 tok/s | 100-140 tok/s |
| Prefill, a new 8K prompt | ~2,800 tok/s | 5,000-8,000 tok/s |
| Quality, KL vs BF16 (lower is better) | code 0.033, math 0.019, prose 0.123 | 0.040 |

Prefill was measured on 22 December on 1.1.2, as the time to the first word from `zn serve`. With Discord and a browser open, decode was 55 to 66. The rest is in [docs/benchmarks](docs/benchmarks.md).

## What it does

- A coding agent for the terminal, made for this one model: it reads and edits your files and runs commands in a sandbox (Linux), asks before what cannot be undone, and `/undo` takes a step back.
- Chat UI (a fork of llama.cpp's) and OpenAI, Anthropic and Responses APIs.
- Images, tool calls, web search, files, a code sandbox (not on Windows), JSON output.
- Up to 1M tokens of context, as far as your RAM allows. The longest prompt run so far is 325K.
- Several conversations at once, each with its own prompt cache.
- Speculative decoding and a built-in quantizer.

Telemetry is off unless you turn it on. [What a report holds](docs/telemetry.md).

## More

[Quickstart](docs/quickstart.md) · [Docs](docs/README.md) · [Contributing](CONTRIBUTING.md) (AI-assisted work is welcome, under the DCO) · [Sponsor](https://github.com/sponsors/bybrooklyn)

[MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE). Bundled: Wuffs (Apache-2.0 OR MIT), the llama.cpp chat UI (MIT). The DSpine2 drafter follows Tencent's sglang_dspine (Apache-2.0). The model weights are Qwen's, modified by OBLITERATUS (Apache-2.0).
