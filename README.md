# Zinc (Zig INference Core)

[![CI](https://github.com/bybrooklyn/Zinc/actions/workflows/ci.yml/badge.svg)](https://github.com/bybrooklyn/Zinc/actions/workflows/ci.yml)
[![License: MIT or Apache-2.0](https://img.shields.io/badge/license-MIT%20%7C%20Apache--2.0-blue)](LICENSE-APACHE)
[![Zig](https://img.shields.io/badge/Zig-F7A41D?logo=zig&logoColor=white)](https://ziglang.org)
[![CUDA](https://img.shields.io/badge/CUDA-76B900?logo=nvidia&logoColor=white)](docs/)
[![Contributions welcome, AI too, DCO](https://img.shields.io/badge/contributions-welcome%2C%20AI%20too%2C%20DCO-brightgreen)](CONTRIBUTING.md)
![Made by queer people](assets/badges/made-by-queer-people.svg)

Qwen4-35B-A3B, a 35-billion-parameter model, running on a gaming PC with an 8 GB graphics card. One binary, `zn`, written in Zig and C, with CUDA, Vulkan, HIP and Metal GPU backends.

## This should not work

The original model is about 114 GB. Zinc's version of it is a 42 GB download. The graphics card holds 8 GB. The machine Zinc is built on is a desktop with 30 GB of RAM, a Ryzen 9700X and an RTX 3070 Ti from 2021.

It writes about 84 tokens a second there. With Discord and a browser holding 3 GB of the card's memory, it was 55 to 66 ([docs/benchmarks](docs/benchmarks.md)).

Only about 3B of the 35B parameters work on any one token. The model has 256 experts per layer and each token asks a few of them, so Zinc keeps what every token needs on the GPU and runs the experts on the CPU with AVX-512. That is about 14 GB of experts, squeezed to roughly 3.5 bits a weight. Another table of about 22 GB never leaves the SSD. Every token reads 16 small rows of it from disk while the rest of the model works.

The context window goes up to 1M tokens, as far as your RAM allows. The longest prompt run so far is 325K tokens, and Zinc found the fact hidden in the middle of it. A 650K prompt ran out of RAM on this machine.

**The default model has its refusals removed.** It is [OBLITERATUS's version](https://huggingface.co/OBLITERATUS/Qwen4-35B-A3B-OBLITERATED) of Qwen4-35B-A3B, and it refuses far less than Qwen's original.

Zinc was started from an empty folder on 5 December 2026.

## Speed and quality

Today is Zinc 1.1.1 on that machine on 16 December 2026, with Discord closed: the median of 3 runs. Each target gets a measured number when its work lands.

| | today | target |
|---|---|---|
| Decode, short prompt | 84 tok/s | 100-140 tok/s |
| Decode after an 8K prompt | 80 tok/s | |
| Decode, code, with MTP | code not timed; ordinary text 73 tok/s, slower than without it | 160-220 tok/s |
| Prefill, 8K tokens | ~3,500 tok/s | 5,000-8,000 tok/s |
| First token | 1.3 s for a 512-token prompt (older build, 10 December) | 0.1 s, short prompt |
| Quality, KL vs BF16 (lower is better) | code 0.033, math 0.019, prose 0.123 | 0.040 |
| 16 GB RAM PC | runs, `--lite` | faster |

Prose misses the quality target. That comes from squeezing the experts.

<details>
<summary>How, and this hardware's limits</summary>

A token is the GPU reading the trunk, the CPU reading 8 experts a layer from RAM, and the handoffs between them. Every part has someone working on it, and the gains multiply.

- **Decode.** A 4-bit trunk halves the GPU's read and frees VRAM. The freed VRAM holds more experts (replays of real routing hit 69% with a 3.1 GB cache), so most expert reads move from RAM to the GPU. Tighter experts and one GPU graph a token do the rest. The limit is reading even a 4-bit trunk once a token.
- **MTP.** Drafts get 3.33 tokens accepted a round on code at depth 4 and 1.69-2.58 on chat replies, and one trunk read checks all of them. A draft costs 0.65 ms. Checking a round of drafts still costs about twice a plain token, and with 56% of drafts accepted it was slower than plain decoding.
- **Prefill.** 512-token chunks, attention on the GPU, int8 tensor cores. The limit is the tensor cores. Prefill is also the wait for the first token: an 8K prompt at 3,500 tok/s is about 2.3 s.
- **Quality.** GPTQ with rotation at ~3.5 bits a weight; a calibration corpus balanced across prose, code and math is next. Details and history: [docs/22](docs/22-roadmap-status.md).
- **`--lite`** runs in 8 GB of RAM: the busiest experts stay there and the rest are read from the SSD. Zinc turns it on by itself on a PC with under 20 GB.

</details>

## Install

**Linux (x86_64 or ARM64) and macOS (Apple Silicon):**

```sh
curl -fsSL https://raw.githubusercontent.com/bybrooklyn/Zinc/main/install.sh | bash
```

**Windows (x86_64), in PowerShell:**

```powershell
irm https://raw.githubusercontent.com/bybrooklyn/Zinc/main/install.ps1 | iex
```

**CUDA on Windows is not validated yet.** The Windows build is new, so expect to
report GPU issues. The code sandbox is off there ([docs/34](docs/34-windows.md)).

**From source** (any supported platform; there is no binary for Intel Macs):

```sh
git clone https://github.com/bybrooklyn/Zinc.git && cd Zinc
zig build --release=fast        # embeds the chat UI when bun is present
```

The installer puts `zn` in `~/.local/bin` (Linux/macOS; override with
`ZINC_BIN_DIR`) or `%LOCALAPPDATA%\zinc\bin` on Windows, checks its SHA-256
against the release's `SHA256SUMS`, backs up any previous `zn` to `zn.bak`, and
is safe to re-run. No admin/root rights are needed. It then runs `zn doctor`
and `zn setup`. Set `ZINC_SKIP_SETUP=1` to install only the binary
(`zn doctor` still runs).

What gets downloaded, and where:

- the `zn` binary, about 60 MB, from the GitHub release. It is built from source
  when no binary fits the machine.
- on the first `zn setup`, the signed model package (`zn pull`) into `~/.zinc/models`
  (`%LOCALAPPDATA%\zinc\models` on Windows). The default is 42 GB. A smaller one
  is 31 GB (`zn pull --variant lite`). It has no image support, and its quality has not
  been measured.

You can also start from the original checkpoint, which is about 114 GB plus the experts
file built from it on your machine.

## Run it

After the installer is done:

```sh
zn serve      # chat UI + OpenAI/Anthropic/Responses APIs at http://127.0.0.1:8080
zn chat       # chat in the terminal (uses the running server)
zn status     # or zn stop
```

`zn` alone lists the main commands. From a checkout: `just build && just serve`. `just` lists every task.

**Needs:** Linux (kernel 5.6 or newer for the file tools) or Windows (see the note above) with an x86-64 CPU with AVX2
(AVX-512 with VNNI/GFNI, Zen 4+ / Ice Lake+, runs the experts faster), and a GPU: NVIDIA
(CUDA, compute 6.1+, GTX 10-series or newer, 8 GB+), AMD or Intel (Vulkan), or AMD (HIP,
`ZINC_HIP=1`, [docs/37](docs/37-hip.md)); ~30 GB RAM (16 GB with `--lite`); and about 45 GB of disk, or 150 GB for the original checkpoint.
No root needed: `zn doctor` says how the experts are kept in RAM on your machine and lists the optional root-only changes.

**macOS (Apple Silicon) is a preview:** the experts run on the CPU (NEON/i8mm kernels), the Metal
GPU backend is experimental and off by default (`zn metal-check` tests it), and a 16 GB Mac needs
a smaller experts file built on a Linux box ([docs/32](docs/32-apple-silicon.md)).

## What it does

- **Chat UI** (a fork of llama.cpp's, compiled into the binary) and **APIs**: OpenAI `/v1/chat/completions`, Anthropic `/v1/messages`, `/v1/responses`. Works with Claude Code, Codex, pi, Hermes and opencode (`zn claude`, `zn codex`, `zn pi`, `zn hermes`, `zn opencode`).
- **Images** (PNG/JPEG), **tool calls** (web search, page reading, files, a sandbox), **JSON / schema-constrained output**, thinking levels.
- **Long context**: up to 1M tokens. The KV cache is paged and grows as it is used, so nothing is reserved up front. Several conversations at once, each with its own prompt cache.
- **Quantizer** built in: GPTQ + Hadamard rotation, per-layer mixed precision (`zn quant`, `zn alloc`), quality checks (`zn kld`, `zn gate`).
- **Speculative decoding**: indexed prompt lookup by default, the MTP head (`--mtp`), and in `zn gen` also DFlash2 (`--dflash`) and a drafter (`--drafter`); `zn mtp-tune` adapts the head to your model.

## Telemetry

Off by default, and only ever on if you say so (`zn setup` asks once at a terminal, default No; `--yes` and a
setup with no terminal never turn it on).
Turn it on with `zn telemetry on`, off again with `zn telemetry off` (or `ZINC_TELEMETRY=0`, which always wins).
A report holds only: zn version/commit, OS/arch, CPU model, GPU name + driver, total RAM, the command name
(not its arguments; "other" for anything that is not a zn command), the error name and stack trace, the time,
a random install id (made on this machine, from nothing about it, so reports from one install group together),
and the last 200 lines of zn's own log output — scrubbed
(home, user and host names, e-mails, IP addresses, token-looking strings and absolute paths outside zn's data
folder). Never prompts, model output, file contents, tool arguments/results, environment, conversations or
hostnames. Reports are written to `~/.zinc/telemetry/outbox/` on a crash or fatal error and sent from there
on the next start (max 5 per start, 64 KB each, deleted after a 2xx; kept at most 20 and 7 days).
See exactly what would be sent: `zn telemetry preview`. See the state: `zn telemetry status`.

## Support Zinc

Zinc is made by two people on their own gaming PCs. Sponsoring pays for test hardware (an AMD card, a 16 GB Mac, a 50-series card to compare against), power, and GPU time for the tests: [sponsor on GitHub](https://github.com/sponsors/bybrooklyn).

## Benchmarks

- `zn bench model` (`just perf`) measures speed and quality on your machine (history, KL, load/RAM/VRAM validity). It is for comparing builds. The speeds above come from it, and the quality numbers from `zn gate`.
- To share numbers other people can compare, run:

```sh
zn bench --share
```

It runs a short, fixed, deterministic suite on the installed model (built-in frozen prompts, greedy decoding, temperature 0, no thinking): prefill at 512 and 4,096 tokens, 256-token single-stream decode with `--spec 0` and with the default speculation, and first-token latency — median of 3 runs each — and prints ONE Markdown table (GPU/VRAM/driver, CPU/cores/ISA level, RAM, OS, zn version, model and expert format, expert-cache placement) to stdout; progress goes to stderr. It finishes in a few minutes on an 8 GB card (`--model`, `--experts`, `--gpu`, `--threads`, `--spec`, `--mtp` and `--dry` are accepted). Paste the table into an issue or PR.

## More

- [docs/27](docs/27-status.md): status of every part, commands and flags.
- [docs/](docs/): design notes.

Dual-licensed [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE). Contributions are welcome, AI-assisted ones too, under the DCO: see [CONTRIBUTING.md](CONTRIBUTING.md). Bundled: Wuffs (Apache-2.0 OR MIT), the llama.cpp chat UI (MIT). The model weights are Qwen's, modified by OBLITERATUS (Apache-2.0).
