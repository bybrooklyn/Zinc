# 16 — CLI and configuration

One program with two names. `zinc` opens the coding agent, `zn` is every other command. `zn help` lists them, and `zn COMMAND --help` says what one takes.

## Commands

| Command | What it does |
|---|---|
| `zinc` | The coding agent in this folder. `zinc "fix the tests"` sends a first message, `zinc -c` goes on with the last chat here, `zinc --resume` with the latest anywhere or, with an ID, with that one. [docs/29](29-tools-and-ui.md) |
| `zinc -p "TASK"` | One task without the screen, for scripts ([below](#zinc--p)). |
| `zinc --prompt TEXT [--image FILE]` | One plain answer without tools. Piped text is added to it. |
| `zn serve` | The server: web page, OpenAI, Anthropic and Responses APIs. |
| `zn status`, `zn stop` | Is it running, with which model, speed and memory. End it. |
| `zn pause`, `zn resume` | Give its RAM and VRAM back for a while; take them again. |
| `zn service install` | Start it with the computer (systemd, so Linux only). Also `uninstall`, `status`, `print`. |
| `zn host` | Chats here, from a browser over Tailscale: approve folders with `zn host allow DIR`, then open `http://this-computer:<port>/host` elsewhere and sign in with the `/remote` code. Also `forget`, `folders`, and `install`/`uninstall`/`status` for a systemd user service. |
| `zn claude`, `codex`, `pi`, `hermes`, `opencode` | Run that agent on the local model. Starts the server when there is none. What stands behind `--serve-args` goes to that server. `--dry-run` only prints what would run. |
| `zn setup` | Get a working model, step by step. `--web`: in the browser. `--yes`: ask nothing. |
| `zn pull` | Download the model, Qwen4-35B-A3B (resumable, checked against its signature). A folder keeps the model it has. `zn pull Zinc-Inference-Runtime/Zinc-Qwen4-35B-A3B`: the former default, with its refusals removed; there `--variant lite` is 31 GB instead of 42, with the n-gram table in 4 bits and no vision. `--run`: the raw 112 GB checkpoint. `--mtp`: the MTP head only. `--drafter`: the DSpine2 drafter only. |
| `zn doctor` | Check this computer and say what to fix. `zn devices` lists the graphics cards. |
| `zn plan` | Where the model's parts would go, without loading anything. |
| `zn sandbox-check` | Try to break each rule of the sandbox that `zinc`'s commands run in, and say what held. |
| `zn mcp` | Add tools from MCP servers ([docs/29](29-tools-and-ui.md)). |
| `zn mcp-server` | Let Claude Code, Codex and others give Zinc work ([docs/29](29-tools-and-ui.md)). |
| `zn acp` | Let an editor (Zed) use Zinc as its agent, over stdin and stdout ([below](#zn-acp)). |
| `zn telemetry` | `on`, `off`, `status`, `preview`. Off unless you turn it on ([telemetry](telemetry.md)). |
| `zn bench model`, `zn bench --share` | Measure speed and quality here; one table to paste ([benchmarks](benchmarks.md)). |
| `zn gen` | One answer in this terminal, no server. |
| `zn over-ssh` | What a `zinc` on another computer of yours starts here (`/providers`, "Your other PC"). Not typed by hand. |

The rest is for work on Zinc itself: `compile`, `quant`, `calib`, `calib-gen`, `alloc`, `sensitivity`, `expert-ladder`, `zir`, `ple-extract`, `kld`, `gate`, `eval`, `mtp-accept`, `mtp-tune`, `mtp-small` (the MTP head as a 0.47 GB file for drafting on the processor), `draft-dump`, `qch-train`, `tune`, `tokenize`, `vision-check`, `metal-check`, `preflight`, and `pack` / `inspect` (an old format that the engine does not load). `just --list` has the common ones as recipes.

## `zinc -p`

With a server running it uses that; else it starts one, which stays for the next task and ends when unused (`server_idle_min`; `zn stop` ends it at once). The model last chosen in the chat answers (`zn chat -p`: always Zinc's own); a connected provider's where Zinc's own is not on the computer. It has the tools of the chat and nobody to ask, so what would ask is refused and named at the end.

| Flag | Effect |
|---|---|
| `-p -` | The task comes from the input. |
| `--output-format text\|json\|stream-json` | The answer; one object `{answer, reasoning, model, cost, total, conversation_id, usage, truncated, outcome, refused}` (`cost`: dollars of the whole run, `null` where Zinc does not know the price; `total`: the tokens of all replies of the run, subagents' too, `prompt_tokens` with the cached ones in it; `usage`: of the last reply only; `conversation_id`: for `--resume`); or an event a line: `reasoning_delta`, `text_delta`, `again` (what came of the answer is void and comes anew), `tool_call`, `tool_result`, `context_full`, `looped` (a reply that repeated itself was ended), and `final` with `text`, `usage`, `outcome` and `refused`. |
| `--allowed-tools a,b` | Only these tools, without a question. The sandbox stays. `--no-tools`: none. |
| `--use NAME` | This once with that model: `PROVIDER/MODEL` (`openrouter/mistralai/mistral-5-flash`), a word of its name, or `zinc` for its own. What you chose with `/model` stays. A chat that goes on (`-c`, `--resume`) keeps its own model; with `--use` this one goes on with it. The first line on stderr says who answers. |
| `--whole-machine` | For a container, or a machine to throw away. Commands run as you, on all of the computer, and nobody is asked; `/undo` does not bring back what they change. Also in a chat, which says so at its start. In a container logins are not held back from a provider's model either; on an ordinary computer they still are. Not on Windows. |
| `--cwd DIR` | Work in another folder. |
| `--timeout SEC`, `--max-turns N` | An end after so long, or so many steps. After the last step the model gets one more reply without tools, to say what it found; `outcome` is `truncated` then. |

`outcome` is `ok`, `error_reply`, `timeout` or `truncated`. The exit code is 0 for `ok` and never 0 for the rest.

## Instruction files

At its start `zinc` reads `~/.config/zinc/AGENTS.md`, `~/.claude/CLAUDE.md`, and AGENTS.md and CLAUDE.md in each folder from the git root down to this one. The nearest comes last and wins. A line `@file` takes that file in, one level deep. A project's file may not lead out of the project. At most 32 KB a file and 128 KB in all; `/instructions` lists them and says what was cut. API clients get none of it.

What Zinc notes by itself from chat to chat lies in `~/.zinc/memory`; `/memory` shows it ([docs/29](29-tools-and-ui.md)).

## `zn serve`

| Flag | Default | Effect |
|---|---|---|
| `--port N`, `--host IP` | 8080, 127.0.0.1 | Where it listens. Who may use it: [docs/29](29-tools-and-ui.md). |
| `--api-key KEY` | none | Other computers need it, and get nothing where none is set. Tailscale devices may chat without it. |
| `--model DIR`, `--experts FILE` | what `zn setup` made | A package or a checkpoint folder, and its experts file. |
| `--mtp FILE`, `--dflash DIR` | what is there | Draft with the MTP head, or with a DSpine2 or DFlash2 model (DFlash2: CUDA only). By default on NVIDIA: a DSpine2 drafter from `~/.zinc/models/drafters`, else the head in the package or at `~/.zinc/models/mtp.safetensors` when all of it fits in VRAM, else prompt lookup; the DSpine2 drafter works for several conversations at once. A Mac drafts with the small head where `zn setup` got it, else with prompt lookup. On AMD and Intel (Vulkan) nothing drafts by default, because drafted text is not quite the plain one there with the real model: `--spec N` (prompt lookup), `"mtp": "on"` or `ZINC_DS2_VK=1` (DSpine2) asks for it. |
| `--spec N` | adapts | At most N drafted tokens a round; `0`: no drafting. |
| `--ram N`, `--lite` | no limit | A limit in GiB for the whole engine; `--lite` is 8. Under 20 GiB of RAM Zinc sets one itself: 12 GiB, or 4 less than there is. `ZINC_NO_LITE=1` stops that. [docs/42](42-low-ram-and-idle.md) |
| `--ctx N` | 1M | The longest conversation in tokens. A cap: nothing is reserved for it. |
| `--kv bf16\|int8\|nvfp4` | int8 on a graphics card, else bf16 | How a conversation is kept. [docs/35](35-long-context.md) |
| `--kv-nvfp4-after N\|never` | 131072 | Past N tokens it may go over to 4 bits, when RAM would not hold it else. |
| `--sessions N` | 3 | Conversations held at once, 1 to 64. |
| `--gpu auto\|off\|N`, `--threads N` | auto, half the logical CPUs | |
| `--vram-keep MIB` | 256, or 512 with a display on the card | VRAM left to other programs. |
| `--expert-cache-max MIB` | no cap | The most VRAM the experts may take; `0`: none. |
| `--image-max-pixels N` | 4,194,304 | Larger pictures are made smaller. 1,048,576 where the CPU reads them. |
| `--compact-at N` | 131072 | Where a stored conversation is shortened, less under `--ram`; `0`: never. [docs/28](28-saved-conversations.md) |
| `--conv-budget GB`, `--conv-idle MIN` | a tenth of the free disk within 0.5 and 20 GB, 5 | Saved conversations on disk, and after how long a quiet one is written. |
| `--gen-timeout SECS`, `--gen-idle SECS` | 3600, 300 | A reply ends after so long from its first token, or so long without progress; `0`: off. |
| `--read-timeout SECS`, `--queue-timeout SECS` | 60, 600 | For the request to arrive (then 408), and for the model to be free (then 503, Anthropic 529). |
| `--no-tools` | | No built-in tools anywhere. |
| `--no-grammar`, `--tool-grammar` | | Do not enforce `response_format`, tool schemas and `tool_choice`; or enforce them for `tool_choice: auto` too. |
| `--ui DIR` | the built-in page | Another build of the web page. |
| `--embed-model DIR`, `--rag-dir DIR` | none | A model for `/v1/embeddings`; a folder to search in. |
| `--ascii-only`, `--ascii-output` | off | Reduce what clients send, or what the model writes, to ASCII. |
| `--verbose` | off | Every line of the start. |

An experts file replaces the checkpoint's own routed experts, so the checkpoint's files that hold nothing else need not be there (9 of the 33 files of the normal Qwen4-35B-A3B, 29.5 GB). `zn` then takes only an experts file named with `--experts` or in `config.json`, says that it cannot check which model it was made from, and still refuses files of another shape. A missing file with any other tensor in it is an error that names both. `quant`, `calib` and `kld` with the original experts need every file.

A DSpine2 drafter is not part of the package. It is Tencent's, 1.1 GB, Apache-2.0. `zn setup` downloads it by itself on an NVIDIA card with 8 GB or more (RTX 20-series or newer); `zn pull --drafter` does the same by hand. Both take the version that was measured here, by its commit and its SHA-256. That is Tencent's second design, of 25 December 2026. The first one (1.2 GB) still runs: `zn serve` takes it from `~/.zinc/models/drafters` when the newer one is not there, and `--dflash DIR` runs either, its `config.json` says which it is.

What runs worse than it could (the card lost, a picture read on the CPU, a chat gone to 4 bits, experts read from the disk) is said in one line each by `zinc` when it begins and by `zn status`, and stands under `fallbacks` in `/health`. A server that lost the card starts itself again to get it back, when nothing has run for 10 s and the card has room, at most once in 30 minutes (Linux).

With a temperature above 0, a fixed seed does not fix the text while drafting is on: a drafted token and an undrafted one use the random draw differently, DSpine2 draws its guesses from the same generator, and the length of the drafts follows the clock. Each token's chances stay the model's. At temperature 0 drafting left every logit as it was on an NVIDIA card (one prompt, 519 tokens).

## `zn host`

`zn host [--port N]` (default 8090) listens on 127.0.0.1 and this computer's Tailscale address only, and serves a projects page at `/host`. Sign-in is the `/remote` authenticator code (made the first time, and shown in the terminal then). What may be opened is decided on this computer: `zn host allow DIR` approves a folder (`zn host forget DIR` takes it back, `zn host folders` lists them, in `~/.zinc/host-folders.json`); no web request changes that list. A project is an approved folder or a folder directly inside one, links resolved first. From the page a new project is a name inside an approved folder: the folder is made and `git init` runs there. The model selector holds Zinc's own model and every connected provider model in use, defaulting to the one the settings last chose (`main` in `providers.json`), and is chosen per new chat. Each chat is its own `zn chat` process in its folder, behind the host on loopback; permission questions reach the page as they do with `/remote`, and nothing is auto-approved. The microphone button on the chat pages needs an https page or localhost (browsers allow no less), and over plain http the button says so; `tailscale serve` is the https path for the `zn serve` page ([docs/29](29-tools-and-ui.md)), whose proxy the host's own stricter gate does not take. `zn host install` (Linux) starts it at login through a systemd user service (`zn-host`); `uninstall` and `status` manage it.

## `zn acp`

`zn acp` (also `zinc acp`) speaks the Agent Client Protocol, version 1: JSON-RPC 2.0 over stdin and stdout, one message a line. An editor starts it and gives it each session's folder. Only the protocol goes to stdout; everything else Zinc says goes to stderr, where the editor's log can keep it.

The methods taken are `initialize` (protocol version 1, with Zinc's name and version in `agentInfo`, and `loadSession` on), `session/new`, `session/load`, `session/prompt` and the `session/cancel` notification. A prompt's blocks may be text, a resource with text, or a `resource_link` to a file in the session's folder (a picture link is attached as in a terminal chat); image and audio blocks are off. `mcpServers` in `session/new` and `session/load` are refused plainly: Zinc's own MCP servers are the ones in `mcp.json`, as elsewhere, and an editor's cannot be started here. One prompt runs at a time; a second is refused plainly.

While a prompt runs, `session/update` notifications carry the user's message, thought and answer chunks, each tool call (`tool_call`, then `tool_call_update` when it ends: its kind, where it went, and for a file change the diff as `oldText`/`newText`), and a plan when the reply gives one (its lines after a "Plan" heading, all pending). Every question Zinc would ask in a terminal goes to the editor as `session/request_permission` instead, with the same answers the panel offers (`allow_once`, `allow_always` where Zinc offers always, `reject_once`); the model's own questions (`ask_user`) go there too, one choice an option, except a secret answer, several at once, or one that needs typing, which no answer can carry and which are left unanswered as a closed panel would leave them. Nothing is approved without the editor's answer. The permission rules are the terminal's: the saved mode (Manual asks before a change, Auto goes ahead where its rules say so), the sandbox, and the saved always list. A prompt is a message, not a chat command, so nothing in it can turn on a mode that asks nobody (`/sudo`, manual-to-auto, a whole-machine run), and `allow_always` is only offered where a terminal panel would offer always, and then does only what that always does.

A session is a saved chat: `session/new` makes its place in the conversation store and answers with that id, prompts go into it and are read back from it, and `session/load` with that id (in this run, or after a restart) replays its messages, thoughts and tool steps as `session/update` notifications before answering. The folder is checked at `session/new`, `session/load` and every prompt: a full path that is there, is a folder, is the session's own once named, and is no place where programs keep settings or logins (`~/.ssh` and the like are refused). One prompt may be cancelled with `session/cancel`; its answer then is `cancelled`, and the session goes on.

## What a request may ask for

- **Length.** `max_tokens` (also `max_completion_tokens`, `max_output_tokens`), 131072 without it. Thinking and answer share it. A reply that says the same again and again is ended as at this limit.
- **Sampling.** `temperature`, `top_p`, `top_k`, `min_p`, `seed`, up to 8 `stop` strings. A request with none of them gets the model's own defaults. One with some gets those and nothing else.
- **Thinking.** `reasoning_effort` or `thinking_budget` (OpenAI), `thinking` and `output_config.effort` (Anthropic), `reasoning.effort` (Responses). A level is a cap in tokens: `minimal` 256, `low` 512, `medium` 2K, `high` 8K, `xhigh` 32K. At the cap a closing sentence goes in and the answer follows. With no ask it is `high`, and about 90 s at most (`ZINC_THINK_SECONDS`).
- **Pictures.** PNG, JPEG or WebP as base64 data, up to 8,192 pixels a side and 16 million in all. Web addresses are refused. A request holds 16 MiB.
- **Zinc's own tools.** Off unless asked for: [docs/29](29-tools-and-ui.md).

On `auto` (the default in `zinc` and the web page) the model decides how long it thinks; `high`'s 8K is only a brake. In `zinc`, later steps of a reply are capped by what the last one did. `/think` and `/config` change it.

## Files

Zinc keeps everything in `~/.zinc` (`%LOCALAPPDATA%\zinc` on Windows; an old `~/.q4z` goes on being used).

| File | What is in it |
|---|---|
| `config.json` | What `zn setup` saved, and the keys below. |
| `serve.env` | Variables for the service, one `NAME=value` a line. `zn setup` puts `ZINC_API_KEY` here, and `zn serve` and `zinc` read it from here, too. `ZINC_ASR_MODEL` here (or in the environment) names the folder holding the Parakeet model files for the web UI microphone button ([docs/29](29-tools-and-ui.md)); Zinc never downloads it. |
| `settings.json` | What the web page and `/config` change. |
| `mcp.json`, `search.json` | MCP servers; the search engines you set up in `/config`, Web search ([docs/29](29-tools-and-ui.md)). |
| `providers.json`, `provider-keys.json` | Connected providers; their keys where the system has no keyring. |
| `allowed.json` | Commands you allowed for good, by project. |
| `held-folders` | Folders of a project that no skills are loaded from until you take their line out. |
| `keys.json` | Keys for `zn mcp-server --http`, as hashes. |
| `conversations/`, `undo/`, `workspaces/` | Chats, what `/undo` needs, and the folders of the server's own tools. |
| `chat_history`, `commands.json`, `spent/` | What you typed, how often you run which command, what providers cost. |
| `models/`, `cache/` | The model, and what can be made again. |
| `serve.log`, `chat_diag.log` | Logs of a server that was started for you, and of the chat. |

### `config.json`

A flag goes before a variable, and a variable before this file. Unknown keys are kept.

| Key | Default | Effect |
|---|---|---|
| `port`, `host`, `api_key` | 8080, `"127.0.0.1"`, none | As the flags. `ZINC_PORT` and `ZINC_API_KEY` go before. |
| `tailscale` | `false` | Also listen on this computer's Tailscale address. |
| `device_mode`, `gpu_ordinals` | `"auto"`, `"all"` | `"cpu"`: no graphics card. `[1]`: the second one. |
| `ctx` | `0` | As `--ctx`; `0`: the default. |
| `experts`, `mtp` | `""`, `"auto"` | An experts file; the MTP head `"on"` or `"off"`. |
| `ram_mib`, `vram_mib` | `0` | Plan with no more than this. `0`: with what is free. |
| `vram_keep_mib`, `expert_cache_max_mib` | `null` | As `--vram-keep` and `--expert-cache-max`. |
| `gen_timeout`, `gen_idle` | 3600, 300 | As the flags. |
| `server_idle_min` | 30 | A server that `zinc` or `zn chat` started ends after so many minutes with no open chat and no request; `0`: never. A `zn serve` you started stays until you stop it. |
| `gpu_restart` | `true` | `false`: a server that lost the card does not start itself again. |
| `mac_gpu` | `"auto"` | On a Mac, who writes the answers: `"on"` the GPU, `"off"` the processor; `"auto"`: by the chip and the free memory ([docs/32](32-apple-silicon.md)). `device_mode` does not count there. |
| `embed_model`, `rag_dir` | none | As the flags. |
| `ascii_only` | `false` | As `--ascii-only`. |
| `telemetry` | `"off"` | `zn telemetry` changes it. |

## Exit codes

| Code | Meaning | What to do |
|---|---|---|
| 0 | It worked | |
| 1 | Wrong command line, or an error it names | |
| 2 | Not enough memory or disk, or a download that failed | Free some, or `--ram N`, `--lite` |
| 3 | A quality gate or a comparison failed | |
| 4 | A model file is damaged or cannot be used | `zn doctor`, or `zn pull` again |

5 to 10 belong to parts that report them inside of Zinc (`src/config.zig`).

## Variables

| Variable | Effect |
|---|---|
| `ZINC_PORT` | The port, for `serve` and for whoever looks for it. When another program has 8080: `ZINC_PORT=8081 zinc`. |
| `ZINC_API_KEY` | The API key: `serve` asks callers for it (as `--api-key`, but out of the process list), and `zinc`, `zn status` and `zn stop` send it. |
| `ZINC_GPU` | `cuda`, `vulkan`, or `cpu` for no card. Default: CUDA when an NVIDIA driver answers, else Vulkan. `metal` on a Mac ([docs/32](32-apple-silicon.md)). |
| `ZINC_HIP` | `1`: ROCm in place of Vulkan on AMD ([docs/37](37-hip.md)). |
| `ZINC_VK_DEVICE` | Which Vulkan device: its number, or a part of its name. |
| `ZINC_GPU_CHECK` | `0`: use a Vulkan card without trying it first ([docs/45](45-amd.md#the-first-start-tries-the-driver)). |
| `ZINC_GPU_TIMEOUT_S` | How long queued work on the card may take before Zinc gives it up. Default 30; `0`: no end. |
| `ZINC_NO_LITE` | `1`: no RAM limit of Zinc's own on a computer with under 20 GiB. |
| `ZINC_VRAM_KEEP_MB` | VRAM (MiB, or `3G`) zn leaves free for other programs, as `serve --vram-keep`. Default: 256 MiB with no display on the GPU, 512 with one. Set, the startup plan, the trunk upload and its retry, the cache's first size, the attention mirror and the MTP head's experts all leave it free (docs/26 §11.1). |
| `ZINC_XCACHE_MAX_MB` | The most VRAM (MiB, or `3G`) the routed experts may hold, the cache's slots and resident layers together, as `serve --expert-cache-max`; `0`: no VRAM expert cache. Default: no cap. It also bounds `ZINC_XCACHE_MB`. |
| `ZINC_PLE_VRAM` | Vulkan only. `1`: the n-gram table moves at startup to VRAM the CPU can address, where 24 GiB stay free after it (graphics that share a large RAM), so no row waits on the drive. Default: it stays a mapped file. |
| `ZINC_PLE_CACHE_MB` | PLE n-gram rows kept in RAM (as stored, 256 B a BF16 row); `0` off. Default 8% of total RAM, at most 4096 (512 if the total is unknown). Decode's read-ahead threads come with it. |
| `ZINC_IDLE_RELEASE_MIN` | After so many minutes without a request the caches in RAM and VRAM are let go. Default 15; `0`: never ([docs/42](42-low-ram-and-idle.md)). |
| `ZINC_WARM` | `0`: do not read the start of every new chat ahead when the server starts. |
| `ZINC_KV` | The K/V format: `int8` (the default on CUDA and Vulkan), `bf16` (the default elsewhere) or `nvfp4`. Tests ignore it. |
| `ZINC_THINK_SECONDS` | `serve`: seconds of thinking an API turn with no budget or effort gets, at the last measured decode rate. Default `90` (~900 tokens at 10 tok/s) since the 12-12 eval A/B (docs/40: same tool-call and coding scores, ~30% less coding time); `0` turns it off (the level's tokens only). |
| `ZINC_EARLY_200` | `1`: a slow buffered (non-stream) reply sends its 200 headers early (after 15 s) plus whitespace keep-alives, so a proxy's idle timeout does not abort it. Trade-off: a failure after that point arrives as a 200 with an error body, which SDKs like openai-python return as an empty reply instead of raising/retrying. Default off (unset/`0`): real status codes. Once admitted only; a request queued for memory keeps its 503/529 + Retry-After either way. |
| `ZINC_SUBAGENTS` | How many subagents of one reply work side by side. |
| `ZINC_WIN_COMMANDS` | `1`: `zinc` runs commands on Windows, for trial ([docs/34](34-windows.md)). |
| `ZINC_DIAG` | `0`: no check of a file after an edit. |
| `ZINC_ERRORS`, `ZINC_OUTLINE` | Two trials of the agent's tools, off ([docs/29](29-tools-and-ui.md)). |
| `ZINC_SCREEN` | `1`: `run_command` can run a program on a screen, press keys and read it back ([docs/29](29-tools-and-ui.md)). Off. |
| `ZINC_STALL` | `1`: stop a command that waits for a key nobody can press, background one that only waits ([docs/29](29-tools-and-ui.md)). Off. |
| `ZINC_CHECK` | `1`: the check after a change gets 300 ms a run and also parses shell scripts (`bash -n`). Off. |
| `ZINC_TELEMETRY` | `0`: off, whatever is saved. |
| `ZINC_NO_SCOPE`, `ZINC_NO_FLOOR` | Set: do not start again inside a `systemd-run --user` scope; no memory floor for the experts. |
| `ZINC_PLAN_DRY` | `serve`/`gen` print the plan for the real model's sizes and exit, loading nothing (also `zn plan [--vram-free 12G --ram-free 50G --ctx N --mtp]`). |

### For work on Zinc

Those named `ZINC_NO_*` and a few others are on as soon as they are set, also to `0`.

| Variable | Effect |
|---|---|
| `ZINC_EXPERTS_RAM` | `0`: keep the experts file mapped; `1`: when it is not locked or floored, copy it into anonymous RAM even on a small machine (on Linux the only way to a copy: it cannot be taken back, only swapped). Windows copies by default when the file plus 2 GiB fit. |
| `ZINC_NO_MLOCK` | Do not try to lock the experts in RAM: they stay pages of the file. |
| `ZINC_NO_XREG` | Off switch: do not register (page-lock with the GPU driver) the experts' RAM at load. By default the cache's fills copy straight from the registered RAM (four uploads a slot) instead of staging through a pinned buffer; if the driver refuses, one `zn: experts not registered for fills` line is printed and the staging copy is used. While the experts still move into RAM (`zn serve` at start) the same line is printed, and the next prompt that streams experts asks again. |
| `ZINC_GPU_WEIGHTS` | `bf16` or `q8` for the trunk in VRAM; default int8. `q8` keeps hyper+GDN bf16 when they fit. |
| `ZINC_GPU_EXACT` | With int8 weights, classes kept bf16 (default `gdn_ab,mixer`: the GDN a/b gates and the HC mixer; the hyper-connections are int8 (+5.8% MTP speed, KL +0.0013, recall unchanged); `hyper,gdn_ab,mixer` keeps them bf16 as before; `none` turns it off; the tiered plan takes `hyper,gdn,mixer`). These classes go up raw, so the 6-bit/4-bit trunk packing does not apply to them. Classes: `lm_head mixer hyper_down hyper_up hyper_inj gdn_ab gdn_qkv gdn_z gdn_out attn shared ple`, groups `hyper gdn gdn_rest`. |
| `ZINC_GPU_FINE` | Classes as int8 with a scale per `ZINC_GPU_FINE_GROUP` (16, 32 default, 64) and float activations (default `none`). |
| `ZINC_GPU_SIZES` | Print each class's VRAM bytes as int8, fine int8 and bf16. |
| `ZINC_GPU_ACT8` | `0`: float activations into the int8 matvecs (default int8, per 64). |
| `ZINC_TRUNK_Q6` | Packed 6-bit trunk (q6g64: 6-bit codes, f16 scale per 64). `1` turns it on (CUDA and Vulkan); by default the trunk goes up as int8, or as the `ZINC_GPU_WEIGHTS` tier says. Off by default for its KL: 0.0521 against 0.0393 with int8, same experts (2026-12-18, [handoff](reports/handoff/2026-12-18-quant468/README.md)). |
| `ZINC_TRUNK_Q4` | `1`: 4-bit trunk (q4g64) instead of the int8 default (KL 0.1180 against 0.0393 for int8, 18 GiB experts, assistant tokens). Hyper-connections, GDN gates and `mixer.up` stay int8. |
| `ZINC_NO_DEVSTEP` | Decode with host copies per matvec instead of the GPU-resident trunk. |
| `ZINC_NO_DEVPREFILL` | Prefill on the host path. |
| `ZINC_NO_GRAPHS` | No CUDA graphs. |
| `ZINC_XCACHE_MB` | VRAM expert cache size; `0` off. Default: the plan's (what is left after the trunk, the attention mirror and the MTP head, 700 MB kept; none under 8 experts a layer). |
| `ZINC_XCACHE_FILLS`, `ZINC_XCACHE_FLOOR` | The expert cache keeps what is used most (counts halve every 64 tokens); the best 8 misses (`ZINC_XCACHE_FILLS`) are filled after each token or speculative round, up to 32 more into empty slots. Per-layer quotas follow the counts every 128 tokens, with at least 2 slots a layer (`ZINC_XCACHE_FLOOR`). |
| `ZINC_XRES_LAYERS` | Layers whose 256 experts all sit in VRAM (the file's tiles: ~332 MiB a layer at BP3/Q4, 396 at Q4), run there with no CPU experts. Default: the plan's (only past 96 cache slots a layer; a layer if there is no room for 8). |
| `ZINC_VRAM_ADAPT` | `0`: serve sizes the expert cache and resident layers once at startup. Default on: they follow free VRAM (docs/26 §11); `ZINC_XCACHE_MB` / `ZINC_XRES_LAYERS` pin their part. |
| `ZINC_NO_VMM` | The cache's slots in one plain allocation (no CUDA virtual memory): it cannot resize. |
| `ZINC_ROUTE_TRACE` | File: every routing choice, for `zn bench xcache --trace FILE` (`--slots N`, `--conv-us 0` raw-copy fills, `--seed-from TRACE` a saved profile). |
| `ZINC_TOP_IN` | A file that `ZINC_TOP_OUT` wrote: its words are written, whatever the model would choose, so two engines can be compared at every word of one text. |
| `ZINC_TOP_OUT` | File: a line a written word, its id and the 64 likeliest ids with their logits, `z` the logarithm of the sum over all, to compare two engines (`--spec 0`, plain steps). |
| `ZINC_PF_SIDE` | Mac with the GPU on: `cpu` or `gpu` reads prompts; unset: the faster one, measured once a run. |
| `ZINC_PREFILL_CHUNK` | Tokens of a prompt that go through the model at once; unset: 512, and 1,024 on a Mac whose processor reads, with 8 GB or more to be had (docs/32). A larger piece reads cold experts fewer times and takes more memory. |
| `ZINC_PF_JOIN` | `1`: where the processor reads, a last piece of a quarter or less joins the one before, past a restart point in between (which is then not saved). Off: not timed. |
| `ZINC_ANE` | Mac, off: `1` multiplies a prompt's large trunk matrices on the Neural Engine through Core ML (docs/32, "The Neural Engine"). The engine computes in fp16: not the processor's bits. Being measured. |
| `ZINC_ANE_PROF` | A line for each Neural Engine call: the time to fill its surfaces, to run and to read the answer. |
| `ZINC_ANE_CHECK` | With `ZINC_ANE=1`: a few tokens of each call against the float product of the same int8 weights, the engine's error and the processor's. |
| `ZINC_ANE_SKIP` | With `ZINC_ANE=1`: matrix sizes that stay on the processor, as `2048x4096,512x2048`. |
| `ZINC_ANE_SCALE` | With `ZINC_ANE=1`: `0` gives the engine weights and activations unscaled (else each weight row and token is scaled by a power of two and the answer scaled back). |
| `ZINC_KLD_SELF` | `zn kld --save F`: `write` saves this run's logits after reading the text as a prompt (every 8th position), `read` compares with them; `ref` takes `F` as a directory of BF16 reference windows and reads each on the processor, on the Neural Engine, and on the processor with float activations in its place, for `ZINC_KLD_SECONDS` (420). |
| `ZINC_SME` | Apple's matrix unit (SME2) multiplies a prompt's large trunk matrices: the processor's own bits (docs/32, "Apple's matrix unit"). On by default on macOS where the chip has it; `0` off. |
| `ZINC_PF_NEXT` | A prompt read on the processor asks the drive for the next layer's experts early (docs/32). On by default on macOS, off elsewhere; `0` or `1` decides. |
| `ZINC_METAL_DRAFT` | Mac with `ZINC_XGPU=1`: `1` lets the small draft head (`mtp-small.safetensors`) guess up to three words ahead on the CPU, and the GPU checks them in one go. Default: off, being measured. |
| `ZINC_METAL_FILL` | Mac with the GPU on. A tiny kernel runs beside a reply or a prompt, because macOS takes the GPU's clock down to a quarter in the gaps between launches. It ends 50 ms after the last launch. `0`: off. Default: on. |
| `ZINC_METAL_GEMM` | Mac with the GPU on. `1`: a prompt's int8 matrix products run on simdgroup matrices, which round weights and tokens to half. Default: off, sums in float. |
| `ZINC_METAL_PROF` | Mac with the GPU on. `1`: a line a written token and a table at the end of `zn gen`: GPU time and gaps, sending, waiting, missing experts and their reads, wiring. `2`: also by kernel, each launch in a command buffer of its own (slower). Default: off. |
| `ZINC_NUDGE` | `1`: every number that goes into a written token on the CPU is moved by its last bit. For tests: how far does rounding alone change a text. Default: off. |
| `ZINC_XGPU` | Mac with the GPU on, whose memory holds a part of the experts. `1`: the GPU computes them where they lie, in the mapped file, and the CPU only reads the missing ones. Default: off, the CPU computes them. |
| `ZINC_XGPU_CHECK` | With `ZINC_XGPU=1`: for the first N steps the CPU computes each layer's experts again from the same input, and what differs is printed. Slow. Default: 0. |
| `ZINC_XGPU_WIRED` | With `ZINC_XGPU=1`: percent of the Mac's memory that all programs together may have wired before no more experts are, at most 55. Default: 48, which on an M4 with 16 GB was as fast as 55. At least 3 GB stay free in any case. |
| `ZINC_XCACHE_SEED` | `0`: no saved counts; `1`: saved counts in every command. Default: `zn serve` writes the cache's counts to `~/.zinc/cache/xfreq-VARIANT.bin` (per weights and experts file) at exit and fills the slots from them at start; other commands start cold, so their outputs do not depend on the last session. |
| `ZINC_MIRROR_BORROW` | serve's expert cache holds the attention mirror's unbuilt room; the mirror takes it back as the context grows. Default: on in `zn serve` on CUDA with adaptive VRAM (`ZINC_VRAM_ADAPT`), off elsewhere; `0`: off, `1`: on. |
| `ZINC_DEFER`, `ZINC_DEFER_MINW` | Expert deferral (`engine/experts/choosing/defer.zig`, docs/24), off by default, lossy: each layer's `k` lowest-weight routed experts (or those under weight `x`; with both, at most `k` under `x`; 2 always stay) run while the GPU runs the next layer, and land at the end of that layer's MoE block with their own layer's inject weights. Device-step decode only (not prefill, verify rounds, resident layers or the last layer). |
| `ZINC_CPU_ROUTE` | `1`: resident layers route on the CPU (router logits come back) instead of the GPU's k_route; same logits either way. |
| `ZINC_XROUTE` | Decode routes cached layers on the GPU (`engine/experts/choosing/xroute.zig`; off until measured on the real model): k_xroute picks the experts and finds the cached ones, the hits start at once, x comes down only for a miss, and the host runs a layer behind. `2` (any value but `0` or `1`): on, as designed; `1`: on, each flag taken at once (no layer behind); `0` or unset: the CPU routes. Same logits, hits and fills in all three. lfu only; tracing, deferral and prefetch keep the CPU routing; batched and verify rounds are unchanged (their hit lists are one row's). `ZINC_BENCH_HITS=5,38,85 zn bench step` compares them at set hit rates (`ZINC_BENCH_ALLHIT`, `ZINC_BENCH_ROUNDS`). |
| `ZINC_GPU_PROF` | `1`: time every kernel (graphs off), print totals per kernel and matrix shape. |
| `ZINC_PLE_ROUND_GPU` | Vulkan and CUDA (not HIP). `1`: a drafted round's PLE step runs on the GPU (not for two-branch or long rounds). Default: on the CPU, with a round trip. CUDA gives the CPU step's bits (the same text); Vulkan rounds in the last bits otherwise, so greedy text can part there. |
| `ZINC_VK_GRAPHS` | Vulkan only. `1` / `0`: replay captured command buffers in decode, or record them again each step. Default: replay, except on AMD's Windows driver, where it is slower, and under `ZINC_VK_PROF`. |
| `ZINC_VK_PROF` | Vulkan only. `1`: GPU time per kernel at exit (a timestamp around each dispatch, summed by kernel name, most first). `2`: matrix kernels (`mm*`, `mmw_*`, `mmb_*`) split by shape (`rows x cols`). The window is 131072 dispatches. `ZINC_VK_PROF_SKIP=N`: start the window N dispatches in; with a skip it prints at the next host sync once the window fills, so it works in a long-running server. |
| `ZINC_VK_F16_GEMM` | Vulkan only. `1`: a prompt's matrix products run on f16 cooperative matrices, which round each operand once to f16. Default: the int8 ones, with the int8 kernels' floats bit for bit. |
| `ZINC_VK_ISA` | Vulkan only. A directory: per pipeline, the driver's statistics (register count, binary size, stack and local memory as reported) to stderr as `zn vk isa:`, and the ISA text to `<dir>/<kernel>.<block>.txt`. Needs `VK_KHR_pipeline_executable_properties`; skipped cleanly when the driver does not offer it. |
| `ZINC_VK_SPV` | Vulkan only. A directory: `<name>.spv` in it takes the place of the built-in kernel, to try one without a rebuild. |
| `ZINC_TTFT_PROF` | `1`: break a prompt's time to first token into tokenize, prefix lookup, setup, chunks, finish, head, snapshot and push (host wall time), and inside the chunks: GPU waits, experts, attention, attention prep, GDN, PLE, hyper-connections and the rest. Backend-neutral (CUDA, Vulkan, Metal, CPU prefill). |
| `ZINC_PIN` | Default on: pool worker i on physical core i (both SMT siblings), core 0 left to the step thread. `0`: off; `cpu`: the first sibling only. |
| `ZINC_SERIAL_SHARED` | A/B switch: shared expert after the routed ones. |
| `ZINC_ROUTE_HIST` | `kld` only: routing histogram. |
| `ZINC_KV_FAST` | With `ZINC_KV=bf16`: a chat past this many tokens goes on in NVFP4 (`card`: where the card is full). Off. |
| `ZINC_QCH` | `0`: ignore a correction head `<experts>.qch` beside the experts file (docs/43). Tests ignore it. |
| `ZINC_NO_GEMM` | Prefill uses the old batched int8 kernel (float activations), not the tiled int8 GEMM. |
| `ZINC_NO_GROUP` | Matrices uploaded together still run one launch each. |
| `ZINC_GPU_ATTN` | `0`: decode attention on the CPU. Default: on the GPU. |
| `ZINC_NO_FUSE` | A/B switch: no fused decode kernels. |
| `ZINC_BF16_DOWN` | With a qmat experts file, keep `down` BF16. |
| `ZINC_MTP_HOST` | Keep the MTP head off the GPU-resident path. |
| `ZINC_MTP_HEAD_Q4` | Vulkan only. `0`: the draft vocabulary's rows stay int8 where the trunk is 4-bit. Default: 4-bit too; they only choose drafts, the main model checks each. |
| `ZINC_MTP_TOP` | Vulkan only. `0`: a draft of the MTP head brings its whole row of logits down and the CPU picks. Default: the GPU picks, and 33 numbers come down. |
| `ZINC_HC_SLICE` | A prompt chunk's hyper-connections in slices of N tokens (whole 64s), so that they stay in the graphics card's cache; N = 256 gives the same bits as whole on the int8 kernels. Default `0`: whole. |
| `ZINC_ROUND_PARTS` | `N` (1 to 16): a drafted round's experts on the processor are cut into N pieces each, whatever their count (else 1 to 8, about two pieces a thread). The same numbers; unset: as before. |
| `ZINC_L3_AHEAD` | `N` (1 to 4): while a drafted round waits for the card's expert picks at a layer, N threads read the experts the processor ran there the round before, so that some are in the L3 cache when wanted. Reading only; the text is the same. Unset or `0`: off. |
| `ZINC_PF_AHEAD` | Vulkan only. `0`: in a prompt, the graphics card waits while a layer's expert picks and new K/V rows come down. Default: it goes on with the experts meanwhile (layers whose experts are all in VRAM). |
| `ZINC_MTP_XHOST` | Keep the MTP head's routed experts on the CPU (not in VRAM, whatever the plan reserved); otherwise the plan reserves them beside the mirror's first 16K tokens when they fit past the expert cache's floor, and the plan and head lines say when they are on the host instead. |
| `ZINC_DFLASH_MIX` | With `gen --dflash DIR`: lookup, the DFlash2 drafter and (with `--mtp`) the MTP head as sources; each round takes the one, or the two-branch tree of two, with the most expected tokens a ms (`spec_mix.zig`). |
| `ZINC_DFLASH_BF16` | With `gen --dflash DIR` on a GPU: the drafter's weights. Unset: BF16 when the startup plan has room for them after the trunk, the mirror and the MTP head (and they leave some experts in VRAM), else int8; the plan line says which. `0`: int8. `1`: BF16, or no drafter (`NoVramForDrafter`) if they do not fit. Greedy output is the same either way; only the drafts change. |
| `ZINC_HOST_VERIFY` | Verify speculative drafts on the host path (A/B). |
| `ZINC_SPEC_MIN_ACCEPT` | Plain steps while the share of accepted drafts is below this (e.g. `0.5`); default off. Only with `ZINC_SPEC_FIXED=1`. |
| `ZINC_EXACT` | `1`, for tests: the same requests in the same order, one at a time, to a freshly started server give the same text word for word at temperature 0, so a change of speed can be shown to change nothing else (`src/engine/text_generation/many_chats/exact.zig`). Fixes what is else picked by measured times and free memory: no long lookup rounds, prompts in chunks of 1,024 with their experts on the card, the trunk in int8, no thinking cap by time, no warmed prompt, nothing read back from an earlier run's files. Slower. Still up to you: enough free VRAM, and one request at a time (rows of several streams share a multiply, and past 16 rows it is another kernel). `zn bench step repeat` shows which ways of feeding tokens give the same bits at the real shapes. |
| `ZINC_SPEC_FIXED` | `1`: always draft `--spec N` (MTP default 2) with the acceptance gate, instead of the adaptive depth (`spec.Depth`: per-position acceptance and measured round times, 0 when plain steps win; MTP up to `--spec N`, else 4). |
| `ZINC_SPEC_FIT` | With a block drafter (DSpine2), the pick of how many drafts to verify uses one cost line and one table of how often a confidence held, learned over all chats since the start (`spec_fit.zig`). On by default; `0`: each chat learns anew. 1.055 of that pooled on an RTX 3070 Ti (8 tasks, two turns each: 1.00 to 1.12 a task), the same text in every run. |
| `ZINC_SPEC_EVICT` | `0`: verify every draft, as before. Default (with the adaptive depth): `spec_pick` keeps the prefixes of both branches with the most tokens per ms, each draft priced by the distinct CPU experts it is guessed to add (a token's last routing; resident and cached experts free). Drafts that were drawn (a sampled reply) are kept up to the first that does not pay, so the choice does not bend the reply's chances. |
| `ZINC_DRAFT_DEPTH` | `N`: that many drafts every round, none trimmed, where the depth adapts (to measure a depth against the choice). |
| `ZINC_HOST_ROUNDS` | `1`: `zn gen` with drafts lists each round after the reply: its rows, time, experts read, drafts and how many were taken. On a Mac's processor it also says where a written token's experts came from. |
| `ZINC_SPEC_PRIOR` | `0`: the adaptive depth starts each position's MTP acceptance at 0.5. Default: at the head's measured chat rates (`spec.mtp_prior`: 0.69 / 0.65 / 0.63 / 0.58). `gen` only. |
| `ZINC_SPEC_RECYCLE` | `1`: prompt lookup with no match drafts a chain of the model's last top token after each token (token recycling, arXiv 2408.08696; every verified row's argmax is kept). Default off...`: lookup with and without it on recorded text, no model. |
| `ZINC_SPEC_ROUTE_KEY`, `ZINC_SPEC_ROUTE_STATS` | `pair`: guess a draft's experts by (previous, token) instead of token. `1`: print the guesses' recall and how many rounds were cut, at exit. |
| `ZINC_COMMIT` | `gate`: the commit recorded in the report. |
| `ZINC_BENCH_TOKENS` | `bench gpu`: tokens in the prefill GEMM (default 32). |
| `ZINC_GDN_BENCH`, `ZINC_FUSE_BENCH`, `ZINC_ATTN_BENCH`, `ZINC_NO_THP` | Tests and benchmark programs only. |
| `ZINC_ATTN_QUAD` | `1`: a prompt's attention on the processor takes four heads against each decoded K row. The same bits. Default: off. |

`zn ple-extract [--model DIR] [--format q8|bf16|q8g128|q4] [--from FILE.bf16] [--hot N] [--hot-text FILE]`: writes the PLE n-gram table once, uncompressed (btrfs `FS_NOCOMP_FL`), to `~/.zinc/cache/ple/ple-<fingerprint>.<codec>`: 41 GB BF16, 21.8 GB q8 (`q8g32`, the default: int8 in 32-value groups, least-squares scales, 0.47% row error), 20.8 GB q8g128, 11.5 GB q4g32. In q8 the `--hot N` rows (default 1% of the table) that `--hot-text` (default `~/.zinc/calib.txt`) reads most stay BF16 in a side table (+256 B each). `--from` converts a BF16 extract instead of reading the checkpoint (the model dir is still read for the hot rows: config, tokenizer, hash vectors). A stopped run resumes. The loader takes the q8 extract, else the BF16 one; `ZINC_PLE_CODEC=bf16` (or a codec) picks one. Cold random rows: 4x faster than the zstd-compressed checkpoint.
