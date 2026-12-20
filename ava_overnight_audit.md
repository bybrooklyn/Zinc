# Zinc overnight audit

Base commit: 48c24d7 (main + owner's 19 Dec work). Branch: claude/brave-cannon-fsv8x7.
Read-only audit. Nothing under src/, tools/, ui/ or docs/ was changed.

Status: IN PROGRESS. Findings are appended as each area is read.

## Method

- Docs first (decisions, then status), then code by area: build, CLI, server, engine, GPU kernels, CPU kernels, quant, tokenizer, ZIR/pack, tools, UI, install/CI.
- Each finding: severity /10, confidence /10, type, one-line summary, file:line, explanation.
- "Verified" means I re-read the code path end to end or ran it. Everything else says "suspected".
- GPU kernels cannot run here (no GPU). They are reviewed by reading only.

## Findings

