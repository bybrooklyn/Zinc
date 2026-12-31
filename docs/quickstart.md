# Quickstart

## Use Zinc

1. Install it: see [the README](../README.md#install). The installers also run `zn doctor` and `zn setup`, which downloads the model, Qwen4-35B-A3B (42 GB, so have 45 GB of disk). On a Mac `install.sh` leaves `zn setup` to you. If setup was left out: `zn setup`, or `zn pull` for the download alone.

   Coming from Zinc 1.0 to 1.2: the model you have keeps working. The default is now Qwen4 as Qwen made it, and `zn pull Zinc-Inference-Runtime/Zinc-Qwen4-35B-A3B-normal` gets it (42 GB more). The old one, with its refusals removed: `zn pull Zinc-Inference-Runtime/Zinc-Qwen4-35B-A3B`.
2. For the coding agent, run `zinc` in a project folder, or in your home folder to work on any project below it. It starts the server when there is none. `/help` in it lists the commands. Without Zinc's own model on the computer it works with another one: `/model` connects them.
3. For the web page, run `zn serve` and open <http://127.0.0.1:8080>. `zn stop` ends the server, `zn pause` gives its memory back for a while.
4. Something wrong? `zn doctor` checks this machine and says what to fix. `zn help` lists everything else, and [docs/16](16-cli-and-config.md) explains it.

## Work on Zinc

You need Zig 0.17. The other tools are optional: `bun` for the chat UI, `nvcc` and `clang++` only to rebuild the GPU kernels.

```sh
git clone https://github.com/bybrooklyn/Zinc.git
cd Zinc
just setup                  # checks your tools (needs just)
dev_tools/start/run-tests.sh        # the fast tests: no GPU, no model
dev_tools/start/start-server.sh     # builds zn if needed, then starts it
```

| Script | What it does |
|---|---|
| `dev_tools/start/start-server.sh` | The API server on port 8080. Flags go to `zn serve`. |
| `dev_tools/start/start-gui.sh` | The same with the chat UI built in, opened in your browser (needs bun). |
| `dev_tools/start/run-tests.sh` | The fast tests. `gpu`, `e2e` or `all` for the others ([TESTING.md](TESTING.md)). |
| `dev_tools/start/run-benchmark.sh` | Speed and quality on the real model. Flags go to `zn bench model`. |

`start-server.sh` and `run-benchmark.sh` build only when there is no `zig-out/bin/zn`. After a change, run `zig build --release=fast`.

Zinc keeps models and data in `~/.zinc`, never in this folder. To use a model from another place, pass `--model DIR`.
Git ignores `models` and `.worktrees` here, so you can keep your own there. `git clean -x` deletes ignored files: use a link to a folder outside for anything you want to keep.

`just` lists every other command. Before you send a change, read [CONTRIBUTING.md](../CONTRIBUTING.md).
