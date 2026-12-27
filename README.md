# Zinc (Zig INference Core)

[![CI](https://github.com/bybrooklyn/Zinc/actions/workflows/ci.yml/badge.svg)](https://github.com/bybrooklyn/Zinc/actions/workflows/ci.yml)
[![License: MIT or Apache-2.0](https://img.shields.io/badge/license-MIT%20%7C%20Apache--2.0-blue)](LICENSE-APACHE)
[![Zig](https://img.shields.io/badge/Zig-F7A41D?logo=zig&logoColor=white)](https://ziglang.org)
[![CUDA](https://img.shields.io/badge/CUDA-76B900?logo=nvidia&logoColor=white)](docs/)
[![Contributions welcome, AI too, DCO](https://img.shields.io/badge/contributions-welcome%2C%20AI%20too%2C%20DCO-brightgreen)](CONTRIBUTING.md)
![Made by queer people](assets/badges/made-by-queer-people.svg)

Qwen4-35B-A3B on a gaming PC with an 8 GB graphics card. One program, written in Zig and C, for CUDA, Vulkan, HIP and Metal. So far the model has run on three NVIDIA cards and one AMD chip, and not yet with HIP or on a Mac ([what ran where](docs/27-status.md#what-ran-where)).

The original model is 112 GB. Zinc's version is a 42 GB download. What every token needs stays on the GPU, the experts run on the CPU, and a 22 GB table is read from the SSD as it goes.

**The default model has its refusals removed.** It is [OBLITERATUS's version](https://huggingface.co/OBLITERATUS/Qwen4-35B-A3B-OBLITERATED) of Qwen's.

## Install

Linux and macOS (Apple Silicon):

```sh
curl -fsSL https://raw.githubusercontent.com/bybrooklyn/Zinc/main/install.sh | bash
```

On a Mac this line is the way to install it. The program is not notarized by Apple, and macOS rejects a copy that a browser downloaded.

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

From source: [quickstart](docs/quickstart.md). Commands, flags and settings: [docs/16](docs/16-cli-and-config.md). What works on which system: [docs/27](docs/27-status.md).

**Needs:** Linux or Windows, a CPU with AVX2 (AVX-512 is faster), an NVIDIA (GTX 10-series or newer), AMD ([what to expect](docs/45-amd.md)) or Intel GPU with 8 GB, 30 GB of RAM, and 45 GB of disk. With 16 GB of RAM it reads part of the model from the SSD and is slower. Workspace file tools need Linux 5.6 or newer. CUDA on Windows is not validated yet. [macOS](docs/32-apple-silicon.md) is a preview.

## The coding agent

```sh
cd your-project
zinc                         # or: zinc "fix the failing test"
```

`zinc` is a coding agent in the terminal, made for this one model. It reads, searches and edits the project's files, looks at pictures and runs commands. It uses the running server and starts one when there is none. The agent itself takes 9 MB of RAM when it opens. The server and the model need the rest.

- On Linux and macOS, commands run in a sandbox. They can change the project and use the web. They cannot reach your logins. It asks before it publishes or deletes for good. It asks before it pushes, too, unless you told it to. On Windows it runs no commands yet.
- `/undo` takes back a message and what it did to your files, including what its commands did.
- Shift+Tab switches to plan mode, where nothing can be changed.
- Subagents take a piece of the work and bring back the answer.
- Skills, MCP servers and Claude Code's command hooks work as they are.
- Ctrl+B sends a long command to the background. Zinc is told when it ends.
- A project can bring its own tools and rules in `.zinc/plugins`.
- `/model` connects other models, too: OpenRouter, your ChatGPT plan, Ollama, any compatible server. One can answer in place of Qwen4, or help it when it is stuck. With one of them `zinc` works without the 42 GB download. Logins that Zinc recognizes are taken out of what they get.
- `zinc -c` goes on with the last chat in the folder. `zinc -p "fix the failing test"` does one task and prints the answer.
- Claude Code and Codex can give Zinc work. `zinc mcp-server --help` says how.

A real session on 24 December ran 192 replies at 77 tok/s on average, on the RTX 3070 Ti below with Tencent's [DSpine2 drafter](docs/16-cli-and-config.md#zn-serve): 92 in short chats, 65 at 85,000 tokens.

[How it works](docs/29-tools-and-ui.md), [commands and keys](docs/29-tools-and-ui.md#commands-and-keys)

## Speed

Zinc 1.1.3 on an RTX 3070 Ti 8 GB and a Ryzen 9700X, 22 December 2026. The middle of three runs with `zn serve`.

| | |
|---|---|
| A chat with short turns | 87 tok/s |
| A reply to 5,000 tokens of code | 88 tok/s |
| A reply to 14,500 tokens of code | 103 tok/s |
| First word after a new 5,000-token prompt | 2.2 s |
| First word after a new 14,500-token prompt | 4.5 s |

Quality is the distance to the uncompressed model (KL, lower is better), measured with `zn gate` on 1.1.1: code 0.033, math 0.019, prose 0.123.

The goal is 100 to 140 tok/s, prompts read at 5,000 to 8,000 tok/s and a KL of 0.040. With Discord and a browser open, a build from 13 December made 55 to 66 tok/s. The rest is in [docs/benchmarks](docs/benchmarks.md).

## What it does

- [The coding agent](#the-coding-agent), `zinc`.
- Chat UI (a fork of llama.cpp's) and OpenAI, Anthropic and Responses APIs.
- Images, tool calls, web search, files, a code sandbox (Linux), JSON output.
- Up to 1M tokens of context, as far as your RAM allows. The longest prompt run so far is 325K.
- Several conversations at once, each with its own prompt cache.
- Speculative decoding and a built-in quantizer.

Telemetry is off unless you turn it on. [What a report holds](docs/telemetry.md).

## Star history

<a href="https://www.star-history.com/#bybrooklyn/Zinc&type=date&legend=top-left">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=bybrooklyn/Zinc&type=date&theme=dark&legend=top-left">
    <img alt="Star history of bybrooklyn/Zinc" src="https://api.star-history.com/chart?repos=bybrooklyn/Zinc&type=date&legend=top-left" width="600">
  </picture>
</a>

## More

[Quickstart](docs/quickstart.md) · [Docs](docs/README.md) · [Contributing](CONTRIBUTING.md) (AI-assisted work is welcome, under the DCO) · [Sponsor](https://github.com/sponsors/bybrooklyn)

[MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE). Bundled: Wuffs (Apache-2.0 OR MIT), the llama.cpp chat UI (MIT). The DSpine2 drafter follows Tencent's sglang_dspine (Apache-2.0). The model weights are Qwen's, modified by OBLITERATUS (Apache-2.0).
