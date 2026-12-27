# Docs

Start with the [quickstart](quickstart.md). What comes next is in [TODO.md](../TODO.md).

The code points to pages by number, like `docs/36`. A page keeps its number when it moves: find it here.

## Guides and how Zinc works now

| No. | Page |
|---|---|
|  | [Quickstart](quickstart.md) |
|  | [Testing](TESTING.md) |
|  | [Benchmarks](benchmarks.md) |
|  | [Telemetry](telemetry.md) |
| 01 | [Decisions](01-decisions.md) |
| 04 | [Quality pipeline](04-quality-pipeline.md) |
| 11 | [Transfers and scheduling](11-transfers-and-scheduling.md) |
| 13 | [Backends: CUDA, ROCm, and "general compute"](13-backends-and-portability.md) |
| 16 | [CLI and configuration](16-cli-and-config.md) |
| 23 | [ZIR, the downloadable model package](23-zir-format.md) |
| 25 | [Constrained decoding](25-constrained-decoding.md) |
| 26 | [A conductor: scheduling, threads, batching and memory budgets](26-scheduler-design.md) |
| 27 | [Detailed status, by system and by part](27-status.md) |
| 28 | [Saved conversations and notifications](28-saved-conversations.md) |
| 29 | [Tools, conversations and the web UI: the contract](29-tools-and-ui.md) |
| 31 | [Portability: older NVIDIA, x86 without AVX-512, other GPUs, ARM, CPU-only](31-portability.md) |
| 32 | [ARM and Apple Silicon: NEON kernels, the Metal backend, a 16 GB Mac](32-apple-silicon.md) |
| 34 | [Windows](34-windows.md) |
| 35 | [Long context: cost model, what runs where, 1M on a 30 GB box](35-long-context.md) |
| 37 | [HIP](37-hip.md) |
| 40 | [Evals: public benchmarks and KL at scale](40-evals.md) |
| 42 | [Low RAM and idle cost](42-low-ram-and-idle.md) |
| 45 | [AMD graphics: install, what fits, chips that share the RAM](45-amd.md) |
| 46 | [Metal without a Mac: the kernels on the CPU](46-metal-simulator.md) |

## Reports: what we measured

| No. | Page |
|---|---|
| 10 | [Corrections](reports/10-corrections.md) |
| 21 | [Measured dead ends](reports/21-measured-dead-ends.md) |
| 22 | [Roadmap status](reports/22-roadmap-status.md) |
| 33 | [Prefill: where a chunk's time goes](reports/33-prefill-timeline.md) |
|  | [Review: DFlash2](reports/dflash2-review.md) |

Raw results: [the runs behind the README's numbers](reports/runs/README.md), [the expert quantization runs](reports/handoff/).

## Research: what we read, or want to try

| No. | Page |
|---|---|
| 09 | [Open questions](research/09-open-questions.md) |
| 12 | [What TurboQwenFare already proved](research/12-borrowed-from-tqf.md) |
| 24 | [Research sweep, December 2026](research/24-research-2026-12.md) |
| 30 | [Expert quantization research, December 2026](research/30-quant-research.md) |
| 36 | [Inventions, December 2026: split-link experts, and the ideas that did not pay](research/36-inventions.md) |
| 38 | [Full-quality experts on a 16 GB machine, at 2-bit speed](research/38-three-tier-16gb.md) |
| 39 | [A tiny dense drafter for Qwen4-35B-A3B](research/39-drafter.md) |
| 41 | [Expert-prediction lab](research/41-predictor-lab.md) |
| 43 | [Quantization correction head](research/43-qch.md) |
| 44 | [Old experiments, December 2026](research/44-old-experiments.md) |
| 47 | [Candidate: Muse Glimmer 1.5 30B](research/47-candidate-glimmer.md) |
|  | [Five minutes or an hour in Anthropic's cache](research/prompt-cache-2026-12.md) |
|  | [OpenUI and generative UI, for Zinc's rich answers](research/openui-2026-12.md) |
|  | [Web search and page reading for the model, December 2026](research/web-search-2026-12.md) |

## Archive: the first plans

Kept for the reasons behind the design. The code went another way in places; each page says where.

| No. | Page |
|---|---|
| 02 | [Hardware and budget](research/archive/02-hardware-budget.md) |
| 03 | [Quantization format](research/archive/03-quantization-format.md) |
| 05 | [Context memory](research/archive/05-context-memory.md) |
| 06 | [The 30-minute translation run](research/archive/06-translation-run.md) |
| 07 | [Runtime throughput](research/archive/07-runtime-throughput.md) |
| 08 | [Kernels and native codegen](research/archive/08-kernels-and-native.md) |
| 14 | [Trace and profile formats](research/archive/14-trace-and-profile-formats.md) |
| 15 | [Implementation plan](research/archive/15-implementation-plan.md) |
| 17 | [Runtime structures](research/archive/17-runtime-structures.md) |
| 18 | [Observability and failure](research/archive/18-observability-and-failure.md) |
| 19 | [Testing, oracles, and kill criteria](research/archive/19-testing-and-oracles.md) |
| 20 | [zn Runtime, Qwen4-Specific Architecture & UX](research/archive/20-zinc-architecture-and-ux.md) |
