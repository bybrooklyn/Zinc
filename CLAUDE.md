# Zinc

A local inference engine for Qwen4 and a coding agent in the terminal (`zinc`), in Zig 0.17.
The program is `zn`; `zinc` is a link to it (chat needs that name).

## Build and check

    zig build --release=fast -Dcpu=native   # plain `zig build` is DEBUG: never benchmark it
    just test                               # unit tier, no GPU
    zig build test -Dtest-filter=cli.       # one area while iterating
    just fmt-check
    just test-all                           # everything, before saying work is done

## Where things are

- `src/cli/chat/` the agent in the terminal. `loop.zig` input, `repl.zig` the chat, `display.zig` drawing.
- `src/cli/providers/` cloud and local model providers.
- `src/server/` `zn serve`. `access.zig` decides who may talk to it: reuse its checks.
- `src/tools/` what the model can do. `src/engine/`, `src/gpu/` inference. `ui/` the web page.
- `docs/` numbered guides; `docs/reports/` results, also the ones that did not work.

## Zig 0.17 traps

- `std.mem.trimStart`, not `trimLeft`.
- Signed division needs `@divTrunc` or `@divFloor`.
- A file's tests run only if something imports it in a `test` block (see `src/root.zig`).
- Copy `std` usage from neighbouring files, not from memory.

## Rules

- One change, one commit, signed off (`git commit -s`), with a test when behaviour changes.
- No `Co-Authored-By` trailers.
- Branch from `dev`. See CONTRIBUTING.md.
- Do not change the system prompt or a tool's description without a maintainer's yes.
- Small files, short comments.
- Speed and quality claims need the machine, the command and the numbers.
- This repository is public: no keys, addresses, home paths or private names.
- Tests never touch the real HOME, clipboard, display or network accounts.
- One GPU user at a time.
