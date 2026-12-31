# Zinc (Zig INference Core)

[![CI](https://github.com/bybrooklyn/Zinc/actions/workflows/ci.yml/badge.svg)](https://github.com/bybrooklyn/Zinc/actions/workflows/ci.yml)
[![License: MIT or Apache-2.0](https://img.shields.io/badge/license-MIT%20%7C%20Apache--2.0-blue)](LICENSE-APACHE)
[![Zig](https://img.shields.io/badge/Zig-F7A41D?logo=zig&logoColor=white)](https://ziglang.org)
[![CUDA](https://img.shields.io/badge/CUDA-76B900?logo=nvidia&logoColor=white)](docs/)
![Made by queer people](assets/badges/made-by-queer-people.svg)

Zinc runs Qwen4-35B-A3B on a gaming PC with an 8 GB graphics card. It comes with a [coding agent](#the-coding-agent), a chat page, a chat in the terminal and APIs for other programs.

| Zinc 1.2 on an RTX 3070 Ti with 8 GB | |
|---|---|
| A chat with short turns | **92 tok/s** |
| A reply to 5,000 tokens of code | **86 tok/s** |
| A reply to 14,500 tokens of code | **109 tok/s** |
| First word after a new 5,000-token prompt | **2.4 s** |
| First word after a new 14,500-token prompt | **5.0 s** |

Measured on 27 December 2026 with a Ryzen 9700X and DDR5-4800, the middle of five runs. Faster RAM makes it faster. With other programs on the graphics card it is slower. [All measurements](docs/benchmarks.md)

<p align="center">
  <img alt="The same code written at 30 and at 120 tokens a second, side by side" src="https://raw.githubusercontent.com/bybrooklyn/Zinc/media/speed-30-120.gif" width="800">
</p>

The same code at 30 and at 120 tok/s, in real time. It is drawn to compare, not recorded. 120 is a good run when it writes code, not the average.

## Install

Linux and macOS (Apple silicon), in a terminal:

```sh
curl -fsSL https://raw.githubusercontent.com/bybrooklyn/Zinc/main/install.sh | bash
```

On a Mac, use this line and not a browser download: macOS blocks that one, because the program is not notarized.

Windows, in PowerShell:

```powershell
irm https://raw.githubusercontent.com/bybrooklyn/Zinc/main/install.ps1 | iex
```

Then start one of these:

```sh
zn serve      # the chat page and the APIs, at http://127.0.0.1:8080
zinc          # the coding agent, in a project's folder
zn chat       # a chat in the terminal
zn claude     # Claude Code on your own model (or codex, pi, hermes, opencode)
```

The model is a 42 GB download, on NVIDIA cards another 1.1 GB for faster writing: [Qwen's Qwen4-35B-A3B](#the-model).

By default Zinc drafts ahead to write faster on NVIDIA and on a Mac. On AMD and Intel cards it does not; [you can turn it on](docs/45-amd.md#drafting-try-it-on-your-card).

[Quickstart](docs/quickstart.md) · [Build from source](docs/quickstart.md#work-on-zinc) · [Commands and settings](docs/16-cli-and-config.md)

## What you need

| Part | Needed |
|---|---|
| Graphics card | 8 GB. NVIDIA from the GTX 10 series on, [AMD](docs/45-amd.md) or Intel |
| RAM | 30 GB. With 16 GB it reads part of the model from the SSD and is slower. A Mac needs 16 GB |
| Processor | AVX2. AVX-512 is faster |
| Disk | 45 GB, on an SSD |
| System | Linux or Windows. [macOS](docs/32-apple-silicon.md) is a preview |

It is tested most on Linux with NVIDIA. CUDA on Windows is not validated yet. [What has run where](docs/27-status.md#what-ran-where)

## The Zinc harness

`zinc` is a coding agent in your terminal. It reads, searches and edits a project, looks at pictures, runs commands and checks its own work. It is made for Qwen4 and takes 9 MB of RAM itself when it opens. Other models work too.

```sh
cd your-project
zinc                         # or: zinc "fix the failing test"
```

<p align="center">
  <img alt="zinc is asked for the Doom fire effect in the terminal, writes it in Python and runs it" src="https://raw.githubusercontent.com/bybrooklyn/Zinc/media/agent.gif" width="684">
</p>

A real session with Qwen4 on the PC above, on 26 December. It runs in real time, with one cut of 73 seconds.

<p align="center">
  <img alt="zinc fixes a bug in a small Python project, runs the tests, then /undo takes the change back" src="https://raw.githubusercontent.com/bybrooklyn/Zinc/media/harness.gif" width="760">
</p>

A real session with Muse Ember 1.1, a cloud model: Zinc finds a bug, fixes it, runs the tests, and `/undo` takes it back. It runs in real time.

### It is light

Memory each program itself takes, 20 seconds after it opens in an empty folder:

| Harness | RAM |
|---|---|
| **Zinc** | **9 MB** |
| Claude Code 2.1.358 | 94 MB |
| Pi 1.8.0 | 116 MB |
| OpenCode 2.6.4 | 355 MB |
| Codex CLI 0.177.3 | 368 MB |

Measured on 31 December 2026 on Linux: PSS of the whole process tree, the middle of three runs, with an empty home folder and no network. The model is not counted, only the harness. It grows during real work.

### Zinc helps build Zinc

We use it on this repository. Subagents started with `zinc -p` write parts of Zinc, and each change is built, tested and read before it goes in.

### It is careful with your machine

- **A sandbox.** On Linux and macOS commands run where they cannot reach your logins. It asks before it publishes or deletes for good, and before it pushes, unless you told it to. On Windows it runs no commands yet.
- **Undo.** `/undo` takes back a message and what it did to your files, `/redo` brings it back.
- **Plan mode.** Shift+Tab, and nothing can be changed. Once more, and each change asks first.

### It does long work

- **Subagents and background commands.** Ctrl+B sends a long command to the background.
- **Chats are kept.** `zinc -c` goes on with the last one, `zinc replay` plays one again.
- **For scripts.** `zinc -p "fix the failing test"` does one task and prints the answer. Claude Code and Codex can give it work through `zinc mcp-server`.

### It fits your setup

- **Your tools.** Skills, MCP servers, Claude Code's command hooks, `CLAUDE.md` and `AGENTS.md`, and a project's own tools in `.zinc/plugins`.
- **Your models.** `/providers` connects OpenRouter, OpenCode Go, your ChatGPT plan, Ollama or any compatible server. `zinc` then works without the 42 GB download. Logins that Zinc recognizes are taken out of what they get.
- **What you have used.** `/usage` shows how much of an OpenCode Go or ChatGPT plan is gone, and when it resets.

[How it works](docs/29-tools-and-ui.md) · [Commands and keys](docs/29-tools-and-ui.md#commands-and-keys)

## What else it does

- A chat page in the browser, a fork of llama.cpp's.
- OpenAI, Anthropic and Responses APIs, with images, tool calls and JSON output.
- Web search, files and a code sandbox (Linux).
- Up to 1M tokens of context, as far as your RAM allows. The longest prompt run so far is 325K.
- Several conversations at once, each with its own prompt cache.
- Speculative decoding and a built-in quantizer.

Telemetry is off unless you turn it on. [What a report holds](docs/telemetry.md)

## The model

**The default model is Qwen's [Qwen4-35B-A3B](https://huggingface.co/Qwen/Qwen4-35B-A3B), as Qwen made it.**

Zinc 1.0 to 1.2 shipped a copy of it with its refusals removed. A computer that has that one keeps it, and Zinc says how to get the new one (42 GB more). To have the former one on a new computer:

```sh
zn pull Zinc-Inference-Runtime/Zinc-Qwen4-35B-A3B
```

The original is 112 GB, Zinc's version 42 GB. What every token needs stays on the graphics card, the experts run on the processor, and a 22 GB table is read from the SSD as it goes.

Quality is the distance to the uncompressed model (KL, lower is better): code 0.033, math 0.019, prose 0.123, measured on 1.1.1 with the former default.

Zinc is written in Zig and C, for CUDA, Vulkan, HIP and Metal. HIP has not run the model yet.

## Star history

<a href="https://github.com/bybrooklyn/Zinc/stargazers">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/bybrooklyn/Zinc/star-chart/dark.svg">
    <img alt="Stars on GitHub over time" src="https://raw.githubusercontent.com/bybrooklyn/Zinc/star-chart/light.svg">
  </picture>
</a>

## More

[Quickstart](docs/quickstart.md) · [Docs](docs/README.md) · [Contributing](CONTRIBUTING.md) (AI-assisted work is welcome, under the DCO) · [Sponsor](https://github.com/sponsors/bybrooklyn)

[MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE). Bundled: Wuffs (Apache-2.0 OR MIT), the llama.cpp chat UI (MIT). The DSpine2 drafter follows Tencent's sglang_dspine (Apache-2.0). The model weights are Qwen's (Apache-2.0). The former default's were modified by OBLITERATUS.
