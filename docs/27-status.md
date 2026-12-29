# 27. Detailed status

What works, how it was checked, and what was not. Speeds and quality are in [benchmarks](benchmarks.md), commands and settings in [docs/16](16-cli-and-config.md), what is planned in [TODO.md](../TODO.md).

## By system

| | Linux x86_64 | Windows x86_64 | macOS, Apple Silicon |
|---|---|---|---|
| Install | `install.sh` | `install.ps1` | `install.sh`, a preview. Intel Macs are refused |
| NVIDIA | CUDA, GTX 10-series and newer | CUDA, not validated on a real PC yet | |
| AMD, Intel | Vulkan ([AMD](45-amd.md)). HIP for AMD with `ZINC_HIP=1`, not tried on a real card | Vulkan | |
| Apple | | | Metal on an M4 with 16 GB when 9.8 GiB are free, else the CPU; by hand `--gpu 0` or `--gpu off` ([docs/32](32-apple-silicon.md)) |
| `zinc`, files and pictures | yes | yes | yes |
| `zinc`, commands | in a sandbox (bubblewrap) | off, for trial with `ZINC_WIN_COMMANDS=1` | in a sandbox (Seatbelt) |
| `/undo` | files and what commands did | files | files and what commands did |
| `run_code` of the web page | yes | off | off |
| `zn service` | systemd | no | no |
| More | [docs/31](31-portability.md), [docs/37](37-hip.md) | [docs/34](34-windows.md) | [docs/32](32-apple-silicon.md) |

A build for aarch64 Linux is released, too.

## What ran where

From our own records (these pages, the git log, [benchmarks](benchmarks.md)) up to 27 December 2026. "The real model" is Qwen4-35B-A3B. "Tests" are ours, on a tiny model and on single kernels, against the CPU's reference.

| | The real model ran | Tests or parts ran | No record of a run |
|---|---|---|---|
| CUDA | RTX 3070 Ti 8 GB, from 6 December. RTX 4070 Ti Super 16 GB, from 8 December. GTX 1080 8 GB on Linux, 11 December, 15 to 18.5 tok/s | The kernels for the GTX 10-series also run their tests on the 3070 Ti | Any other card. The kernels for the RTX 50 series (14 December) are only compiled |
| Vulkan | Radeon 8060S (Ryzen AI Max+ 395), Windows 11, 12 to 15 December, by a contributor | RTX 3070 Ti: the whole suite on 8 December, and the GPU tests again before a merge. The Radeon in a Ryzen 9700X, Linux, 8 December, and the GPU tests again on 25 December: 310 passed, 84 skipped. Lost and full cards on a made-up driver, 25 December | Intel. An AMD graphics card |
| HIP | | RTX 3070 Ti through a stand-in for AMD's libraries, 8 December: 111 tests passed, 13 skipped. For three kinds of AMD chips the kernels were compiled | Any AMD chip. What was added on 14 December, on anything |
| Metal | M4 MacBook Air 16 GB, on its GPU, 25 and 26 December ([docs/32](32-apple-silicon.md) §8) | The same Mac, 8 December: the first 36 kernels right | M4 Pro and Max, M5, older chips, Macs with other memory sizes |
| AVX-512 | Ryzen 9700X, Ryzen 7800X3D | | Intel |
| AVX2 | The PC with the GTX 1080. The 9700X held to AVX2, 4 cores and 12 GB, 16 December, 66 to 70 tok/s | The faster kernels of 24 December, 27 December: 219 tests of the kernels and formats passed on a Xeon held to AVX2 (that build has no AVX-512 instruction in them), and 218 on a Haswell made by an emulator (QEMU), which cannot run one more | Those kernels, and their speed, on a real CPU without AVX-512 |
| ARM | | M4, 8 December: all kernels right, 711 tests passed. ARM Linux in an emulator (QEMU), 7 December, and on 27 December: the NEON, SDOT and SMMLA kernels right, 3,384 unit tests passed. The file tools could not be tried there, for QEMU has no openat2 | The real model on ARM Linux. ARM Linux on real hardware |
| Windows | Windows 11 with the Radeon 8060S, `zn serve`, 12 to 15 December | The unit tests on the same PC, 15 December: 1,558 passed, two failed, three failed now and then. The installer on GitHub's computers at each release since 10 December. Under Wine since | CUDA. `zinc`, and its commands in their sandbox |
| macOS | M4 MacBook Air 16 GB, on its processor and on its GPU, 25 and 26 December | The installer on an M4, 10 December, and on GitHub's computers at each release. `zinc` with its commands in the sandbox on a real Mac, 24 December | Any other Mac |

## Parts

Checked means that a test or a measurement stands behind it.

| Part | State |
|---|---|
| Forward pass (`src/engine`) | Checked against a NumPy port of the reference `transformers` code on a tiny model, per layer and per token, and that port against real `transformers`: logits within 5e-6, hidden states within 1.2e-5 (`dev_tools/golden/check_against_transformers.py`). |
| Chat format (`src/engine/tokenizer/chat.zig`) | 12 request shapes render byte for byte as the base model's template does. User and tool text cannot become control tokens. |
| Tokenizer | Matches the reference `tokenizers` library token for token on 114 files and a Unicode stress text (`zn tokenize`, `dev_tools/golden/tokcmp.py`). That text is mostly English: many languages are not checked at length. |
| `zn serve` | OpenAI chat, Anthropic Messages (with `count_tokens`) and Responses, streaming or not. Several conversations run at once, each with its state kept, so a next turn reads only what is new. A long prompt sends signs of life, and a client that comes back goes on where it was. |
| The coding agent (`zinc`) | Its parts are tested with a scripted model, and it is used on real work. [docs/29](29-tools-and-ui.md) |
| Decode | The trunk and attention run on the GPU, the experts on the CPU, the most used ones in VRAM. |
| Prompts | Read on the GPU, with the experts streamed to it. Where VRAM is short, the CPU takes them. |
| Long context | The longest prompt that ran on the real model is 325,000 tokens; the fact hidden in it was found. 650,000 did not fit in 30 GB of RAM. Past that only tests without the model. A conversation is kept in int8 on a graphics card (not on a Mac's) and BF16 elsewhere, and goes over to 4 bits past 131,072 tokens when RAM would not hold it. What each costs: [docs/35](35-long-context.md). |
| Drafting | Prompt lookup, the MTP head, or a DSpine2 drafter; `serve` takes what is there. The main model checks every draft. |
| Experts | 3-bit gate and up, 4-bit down, made with GPTQ and a rotation: 13 GB. `zn compile` makes such a file and mixes formats by layer. A 4-bit trellis format can be read; no such file is published. |
| Quality gate (`zn gate`) | KL, top-1 and top-5 against the original weights. On 1.1.1 code and math passed, prose did not. |
| Package (`zn pull`) | 42 GB, signed, resumable, each file checked by its hash. `lite` is 31 GB. |
| Pictures | PNG, JPEG and WebP in all three APIs, in the web page and in `zinc`. The vision tower matches `transformers` (cosine 1.000000) and runs on the GPU when its VRAM allows. No audio, no video. |
| Constrained output ([docs/25](25-constrained-decoding.md)) | `response_format`, tool names, parameters and typed values, `tool_choice`. |
| Launchers | `zn claude`, `codex`, `pi`, `hermes`, `opencode`. They are told the server's context, so they make room in time. |
| Telemetry | Off unless you turn it on ([what a report holds](telemetry.md)). |
| Correction head (`zn qch-train`) | Built, not run on the real model ([docs/43](research/43-qch.md)). |
| `zn pack`, `.qpk` | Left over from the first plan. The engine does not load it. |

## Install

`install.sh` takes the release for the CPU: `zn-x86_64-linux-avx512` for Zen 4 and newer or Ice Lake and newer (AVX-512 with VNNI, GFNI, VBMI and VBMI2), else `zn-x86_64-linux-v3` (AVX2, slower experts). It is checked against `SHA256SUMS`. `ZINC_FROM_SOURCE=1` builds it instead, with the Zig on `PATH` if that is 0.17 or newer, else with one it fetches into `~/.zinc/toolchain`.

Then `zn doctor` looks at the machine, and `zn setup` gets to a working model. It can be stopped and started again. It asks whether to go on in the terminal or in the browser, offers the package (42 GB) first and the checkpoint (112 GB, with an experts file made here) after that, sets devices and context, and tries ten tokens. `zn setup --yes` asks nothing.

`zinc` and `zn` are one program under two names. The installers link the second one (a hard link on Windows).

Releases are built from `v*` tags for Linux (x86_64 and aarch64), macOS and Windows, and each is installed once on clean runners of GitHub, which have no graphics card.

## The web page

`zn` carries it inside and serves it at `/`. It is our fork of llama.cpp's, in `web_ui/` (`web_ui/NOTICE` names the upstream commit, `web_ui/ZINC_CHANGES.md` what we changed). `just ui` builds it with bun; `zig build` takes `build/ui` in when it is there (`-Dui=on` builds it first, `-Dui=off` leaves a small built-in page). `zn serve --ui DIR` serves another build.

It has the conversations of the server, web search, files, code and MCP tools, thinking levels, settings, and the numbers of the machine. Choosing among models is not in it.

The llama.cpp chat UI is copyright © 2023–2026 The ggml authors and licensed under MIT (`web_ui/LICENSE`). Its license ships in the binary and is served at `/licenses/llama-ui.txt`.

## From the original weights

```sh
hf download OBLITERATUS/Qwen4-35B-A3B-OBLITERATED --local-dir model   # 112 GB, or: zn pull --run
zn gen --model model --user "What is 17 * 3?"

zn quant --model model --measure 10                       # compare formats on one layer
zn compile --model model                                  # make an experts file and measure it
zn kld --model model --text some.txt --save ref.logits    # the original's answers, once
zn kld --model model --experts ~/.zinc/models/experts.q4x --ref ref.logits
```

`zn bench model` measures speed, `zn gate` and `zn eval` quality ([docs/04](04-quality-pipeline.md), [docs/40](40-evals.md)). A run on a busy computer is marked INVALID and exits with 2.
