# 29. Tools, conversations and the web UI: the contract

The tool loop runs in `zn` for every client. The web UI is a simple hard fork of llama.cpp's UI
that talks to the API below. Change this file together with what it describes.

- For the coding agent begin at "A project in `zn chat`" and [Commands and keys](#commands-and-keys).
- Flags, settings and files: [docs/16](16-cli-and-config.md).

## Access
- Allowed without a key: loopback, admin included except `PUT /zinc/mcp` and `POST /zinc/admin/restart` (below).
  The owner's own Tailscale devices get the same (below). Other Tailscale addresses (100.64.0.0/10,
  fd7a:115c:a1e0::/48) chat without a key and need it for the rest (docs/01 D25):
  keyless they get the /v1 chat routes (`/v1/chat/completions`, `/v1/messages`,
  `/v1/responses`), `/v1/models`, `/health`, `/props` (the web UI chats; it shows them only the
  model folder's name), GET/HEAD of the UI's files, and `POST /v1/requests/ID/cancel` for a request of
  their own; settings, admin, MCP, files,
  conversations, the system prompt, setup and approvals need it. On /v1 Zinc's own tools (`"zinc_tools": true`, `X-Zinc-Tools`) and
  harness mode (`X-Zinc-Mode: harness`) need it from them too; a web_search/web_fetch
  server-tool entry does not. Every other peer needs the API key (Bearer or `x-api-key`): 401
  without it, 403 when no key is set (`no_api_key` for a Tailscale peer). Decided by the
  socket's peer from the request line and headers alone, before the body is read: a refused
  request's body is dropped unread, never parsed. Code: `src/server/access/access.zig`.
- The owner's devices (`src/server/tailnet.zig`, on by default since 28 December 2026; config.json
  `tailscale_owner: false` turns it off): a Tailscale peer whose node, by tailscaled's LocalAPI
  `whois` for its address and port, belongs to the same user as this computer gets chats, files,
  tools and settings without a key, with the Host and Origin checks as on loopback (its MagicDNS
  name included) and the same cache as this computer. Not the owner's: another user's node, one
  shared in from another tailnet, a tagged node (or any, when this computer is tagged), Funnel and
  `tailscale serve` traffic (it comes from loopback with `X-Forwarded-*` and `Tailscale-*` headers
  and needs the key, as before). No answer within 1 s, or an error: not the owner's. An answer is
  kept 30 s by address. No header is ever trusted for it. `PUT /zinc/mcp` and a restart still need
  the key. Windows: tailscaled is not asked, so every tailnet device is a guest there.
- Another user of this computer reaches 127.0.0.1 too, so on Linux zn asks the kernel whose
  program is at the other end (`src/server/access/peer_uid.zig`): someone else's gets what a Tailscale
  address gets, keyless chat and the key for the rest. The user zn runs as and root are the
  owner. On macOS, Windows and WSL every local program counts as the owner's.
- What the server has read and kept is its caller's own: a guest without the key reuses only
  what it sent itself (the prefix cache and the slots; nothing of its own is written to disk),
  and `/health` tells it only that the server is up and which model. Programs of this user and
  every caller with the key share as before (`src/engine/tenant.zig`).
- A request with `X-Forwarded-For`, `X-Forwarded-Host`, `X-Forwarded-Proto`, `Forwarded`,
  `X-Real-IP`, `Via` or any `Tailscale-*` header came through a proxy: it counts as a remote peer (the key), whatever its
  socket or Host. A proxy in front of zn must send the key.
- Keyless peers still get the Host/Origin check (a DNS-rebinding guard): `localhost`,
  `127.0.0.1`, `[::1]`, this machine's Tailscale address, and for Tailscale peers this machine's
  MagicDNS name (`box` or `box.tailnet.ts.net`, asked of tailscaled's LocalAPI once at start;
  without it, the address only). A loopback Origin must also carry the Host's port (another
  local page, e.g. a dev server on :3000, is refused); the dev UI's proxy sends no Origin. A GET
  from a page of another site carries no Origin, only `Sec-Fetch-Site`: with `cross-site` or
  `same-site` there, only the UI's files answer (a link to the page opens), never the API.
- The UI's page allows only the inline scripts it came with, named by hash
  (`static_ui.headersFor`). HTML a model wrote is previewed in `/preview.html`, whose own policy
  lets scripts run on no origin (no storage, no API) and without the network.
  The page runs one frame further in, so it cannot navigate away either; WebRTC and DNS
  prefetch or preconnect from its scripts are not covered by any policy.
- Except `PUT /zinc/mcp` (it names commands zn runs) and `POST /zinc/admin/restart`: these need
  the key from every peer, loopback and Tailscale included: 401
  without it; with no key set, 403 `{"error":{"type":"no_api_key",...}}` saying how to set one.
  `zn setup` makes a key when none is stored (`ZINC_API_KEY=` in `~/.zinc/serve.env`, 0600) and
  prints the path; `zn serve` reads it from there (or config.json `api_key`) when neither
  `--api-key` nor `ZINC_API_KEY` is given. The UI's Admin and MCP pages call these routes and show
  the server's message on a refusal; the key stored there goes out on every request (`getAuthHeaders`).
- Bodies: at most 16 MiB, JSON nested at most 256 deep and holding at most 262144 values
  (2097152 for `/zinc/conversations/import`: exports keep token ids), else 400 or 413; uploads
  are bytes. At most 64 connections, the last 16 for loopback only (503).
- Speech to text (the microphone button in the message box: the web UI, `/remote` and a host
  chat): `GET /zinc/transcribe` answers whether this computer can transcribe and POST answers
  `{"text": ...}` for the raw recording it is sent as the body (its browser `Content-Type`);
  `/remote/transcribe` is the same route on the `/remote` and host-child servers, proxied by
  `zn host`. It turns recording into text on this computer only: the owner's
  `sherpa-onnx-offline` (sherpa-onnx with an NVIDIA Parakeet model, on the CPU) by argv,
  never a shell string, with the owner's ffmpeg by argv first to make 16 kHz WAV when the
  recording is not already that; the files live in a fresh 0700 folder under `$TMPDIR` and
  are removed at once. Nothing is downloaded and no cloud service or the browser's speech
  API is used. The model folder, holding `encoder.int8.onnx`, `decoder.int8.onnx`,
  `joiner.int8.onnx` and `tokens.txt`, is named by `ZINC_ASR_MODEL` in this process's
  environment (`~/.zinc/serve.env` when `zn serve` runs as the service); without
  `sherpa-onnx-offline`, that folder and its files, or ffmpeg the status and the button say
  in plain words what to install or set, and a
  recording is refused (503). A recording is at most 8 MiB (413 past that; ffmpeg converts at
  most 300 s) and the text put in the box is at most 16 KiB. The checks are the other routes':
  on `zn serve` the access rules above (Host/Origin included, the JSON-body limits waived for
  the audio bytes), on `/remote` and host chats the cookie sign-in and that server's gate.
  The words only go into the message box, to be checked and edited; they are never sent by
  themselves. Browsers allow the microphone only on an https page or on localhost: on the
  button it says so where that is not the case, and over Tailscale `tailscale serve` gives
  the chat an https address (a `tailscale serve` proxy in front of `zn serve` itself still
  needs the API key, as above). Code: `src/server/asr.zig`, `zinc/DictateButton.svelte`.
- `--host IP` (IPv4; config.json `host`, default 127.0.0.1). config `tailscale: true` (asked by
  `zn setup` when a Tailscale address exists) adds a second listener on the tailscale0 address;
  127.0.0.1 stays (zn chat/status/stop use it).

## Built-in tools
zn's built-in tools are a sandbox for the web UI and `zn chat`. A real repo is worked on by
`zn chat` in its folder (below) or by harness clients (`zn claude`, opencode, pi) with their
own tools. Names the model sees (JSON schema args), executed by zn:
- `web_search {query, n?, recency?: "day"|"week"|"month"|"year"}`: DuckDuckGo (no key; `recency`
  is its `df=`) or the backends in `<data>/search.json` (below). All hits on the page are parsed;
  listing, tag, search, login and feed pages are dropped, the same page (canonical URL) once, at
  most two a site; the rest reranked (engine order + BM25 of title and snippet, a date, a real
  snippet) and cut to n. The text: `Results for "q" (past month; today is YYYY-MM-DD):`, then per
  hit `[n] title` / `url · domain · date` / snippet (footnote marks like `[9]` removed), and what
  was left out. The same query again in a turn answers with its earlier numbers, no request.
  A query with "newest", "latest", "recent", "today", "this week"… gets the current year added
  (when it names none) and, without a `recency`, the past month (any date if that finds
  nothing); the result says so. Engines (src/agent_tools/web/chain.zig): the search.json backends first, in
  their order, each only when the one before it failed or had nothing, then DuckDuckGo html and lite
  at once (the first with hits wins), then Wikipedia (opensearch); a refusal
  (202/403/429/503, a bot or captcha page) moves on at once and the host rests 30 s, doubling
  to 10 min. Every host is paced process-wide (pacer.zig: DuckDuckGo 2 s, Wikipedia 1 s apart), so a reply's parallel searches take turns; a turn more than 10 s
  off skips the host. The result names the engine and what was skipped. None answering: "No
  search engine answered (reasons)".
- `fetch_url {url, query?, section?}`: the page's main text (src/agent_tools/web/reader.zig: title, date and
  canonical URL from meta/JSON-LD/<time>; the one big <article>, else <main>, else <body>; nav,
  footer, aside, forms, hidden nodes, Readability-style chrome class names and link-heavy blocks
  dropped), cut into sections at headings (split past 1.5 KB). Sends the sections most relevant
  to `query` (default: the turn's last search query; BM25), the lead first, in page order, within
  6 KiB (~1.5K tokens): header `[n] title` / `url · domain · date` / `Sections 1, 4 of 9, picked
  for "q":`, the text between `-----` lines, then `Not shown: §2 Intro, … Call fetch_url with
  section=N to read one.` `section=N` sends from that section on. A listing page (mostly links,
  or a listing URL) says so. PDF and text: paragraphs at blank lines. Pasted URLs in a user
  message are fetched automatically in auto mode. The result also lists the page's image
  addresses (at most 20 shown; `<img>`/`<source>` src and srcset, markdown images), and the
  loop remembers them for `show` in this conversation: what else a page gave is unchanged.
- `show {mode, items?, question?, chart?, mermaid?, title?}` (src/agent_tools/show/show.zig):
  pictures for the person, in the web chat and in `zn chat` (the terminal's own tool of the
  same name, schema and description, in coder/showing.zig). `gallery`: the pictures with
  captions. `compare`: two or more side by side with labels (the web grid and the terminal's
  picture row lay them so; no layout is made beyond that). `choose`: a question whose
  options are pictures, each with its number and label; the person picks in ask_user's panel
  in the terminal, or on the page's card in the web chat (a `show_ask` zinc event answered
  through /zinc/tools/approve with the pick's label), and the answer ("chose: 2. Blue (b.png)",
  or the words typed instead) returns to the model as the result. `draw`: a chart from data
  (kind bar or line, labels, series, optional unit and title) or a mermaid source; the web
  chat renders the chart as a zinc-ui block and the mermaid as a diagram, the terminal draws
  the mermaid the charts/ renderer makes of either. Sources: files in the chat's workspace
  (web) or project (terminal), checked by content (PNG, JPEG, GIF, WebP; SVG never), and
  image URLs only as a page this conversation fetched or searched actually wrote them
  (hosts.zig remembers those, from fetch_url's image list and search hits). A web picture is
  downloaded by Zinc with fetch_url's rules (web.zig: no private addresses, every redirect
  checked, 4 MB and five redirects), at most 6 in a call and 12 MB together, saved under
  `.show/` in the workspace and served from there; the browser never contacts the other
  site. The step carries `shown` (url, name, caption, label, source, mime, or chart/mermaid
  for draw), stored with the reply and sent in tool_end; the web UI draws it under the
  answer (steps/Shown.svelte) and the terminal draws kitty pictures where supported, a
  numbered list with paths either way (labels in words, colour carries nothing alone).
- Source numbers: one table per turn (`loop.Outcome.cites`: n, title, url, domain, date), keyed
  by canonical URL (no scheme, lower-case host without www., no fragment or `utm_*`/`ref`
  parameters, arXiv /pdf/ and versions folded into /abs/). A page found again, by another search
  or a fetch, keeps its n. `tool_end` sources carry that n, so the same n can appear in several
  steps: show each n once. A call numbers its own sources from `Ctx.first_source` and reads the
  table only through `Ctx.turn` (so calls can run at once); the loop then merges each result in
  call order (`tool.intoTurn`), which renumbers the `[n] ` opening each source's line.
- `<data>/search.json` (read for each search, so a change holds at once; nothing on by default):
  `{"backends":[{"backend":"searxng","url":"http://host:8888"},{"backend":"serper"}]}`. One alone
  can stand there without the list, as before: `{"backend":"searxng","url":"..."}`.

  | `backend` | What it is | Price (December 2026) |
  |---|---|---|
  | `searxng` | the user's own instance, `url`; its settings.yml needs `json` in `search: formats` | free |
  | `serper` | Google, through serper.dev | 2,500 free, then 0.1 cent a search, packs from $50 |
  | `serpex` | Google and others, through serpex.dev | 200 free, then 0.08 cents, packs from $40 |
  | `brave`, `tavily` | their own index | see there |

  SearXNG's URL may be on the LAN or Tailscale. An answer without hits whose engines were all blocked
  counts as a failure. `url` overrides the endpoint of the others. A key goes only to its own API,
  and no redirect is followed. It is in the system's keyring (`search.serper`, src/app/other_ai_providers/sign_in/keys.zig);
  a `key` in the file goes before it. `/config`, Web search, sets all of that: a pasted key does not
  show, and is tried with one search before it is kept. A file that cannot be read is not written over.
  With another computer's Zinc (over ssh) its own `search.json` holds.

  What a search cost is in the chat's cost and in the month's (`spent/`), at the price of the smallest
  pack and by the credits that the answer names; the free ones are counted too. The server says it with
  a `paid` event before the `tool_end`. A key that is refused or has no credit left is said once in
  the chat, and the next engine is asked. The search that runs ahead of the model (prefetch.zig) never asks
  a paid engine.

  Public SearXNG instances were a tier of their own until 25 December 2026: of all 79 on searx.space none
  answered a program (57 with 429, 13 with a page instead of JSON, 8 with 403).
- `run_code {language: "python"|"bash", code}`: bubblewrap, no network, workspace
  `~/.zinc/workspaces/<conversation>/` read-write, rest of the system read-only or absent,
  CPU/RAM/time limits; returns stdout/stderr/exit code and new files. Per conversation one
  persistent warm shell (bash; python lazily) in a single bwrap (src/agent_tools/shell/warm.zig):
  cwd, env and variables persist between calls (a result says where the shell is whenever
  that is not the workspace, /work), each command ends at a random sentinel with its exit
  code and that folder, and a timed-out or dead shell is killed and replaced. Calls cost a
  pipe round-trip (~2 ms), not a fresh scope+bwrap+interpreter. The bash is
  started at a harness turn's start, while the model still writes, one for a
  conversation; shells idle 10 min or past the cap (4) are closed, evicting the
  least-recently-used when full. Warm shells serve harness turns only (turn_mode
  .harness); /v1 API turns and no-conversation calls take the one-shot path.
  Each shell gets its own `systemd-run --user --scope` (the one-shot limits:
  MemoryMax 4 GiB, no swap, TasksMax 128, CPUQuota 400%) with bwrap as leader — the
  shell starts inside its cgroup — when a user manager answers, else prlimit only
  (a shell whose scope cannot be proven falls back to the one-shot run); leftover
  background jobs are killed after each command (a job that double-forks and moves
  itself to another cgroup escapes that reap; it stays bounded only while in the
  cgroup). A per-command CPU charge from the cgroup's cpu.stat stands in for the
  one-shot `--cpu`. Each tool round is timed
  (decode / execute / prefill-encode / next-token-ttft, ms) in the request log line and `/zinc/stats`
  (`round`, plus `warm_shells`); next-token is the next step's ttft (its prompt
  processing), prefill is only the tool-result ENCODING (the session's processing
  of it is the next step's prompt timing). Per process: prlimit
  (CPU 30 s, 2 GiB address space, 64 MiB a file, 64 procs). A one-shot run (the pool's
  fallback) still gets its own scope as before. A seccomp filter (`--seccomp`,
  src/agent_tools/sandbox/seccomp.zig) returns EPERM for unshare/setns, clone with CLONE_NEW*, mount and the
  new mount API, io_uring_*, keyctl/add_key/request_key, bpf, perf_event_open, ptrace,
  process_vm_*, kexec, modules, userfaultfd and the like; clone3 gets ENOSYS (glibc falls back
  to clone); other ABIs (x32, i386) are killed. Workspace quota 1 GiB: a run may write files up
  to what is left (RLIMIT_FSIZE per file); once the workspace is at the quota, runs get
  RLIMIT_FSIZE 0 (deleting still works) and the result says so. A run that goes past
  it with many files is stopped: the workspace is measured while it runs, every 50 ms, or
  less often where that takes long (8 times what it took, 2 s at most); past 100,000 files
  the disk's free space is the measure. Uploads are not counted against it.
- `write_file {path, content}` and `edit_file {path, old_string, new_string, until?}` (src/tools/ws_files.zig):
  the coding agent's edit and write code on the conversation's workspace, the folder run_code
  sees (`/work/…` paths are taken as such). No path leaves it: `..` and absolute paths are
  refused, no link is followed (not the last name, not a folder over it), and only plain files
  are touched. 4 MB a file, run_code's quota. CRLF and BOM are kept. The files are listed with
  the conversation's files like run_code's. Approval modes, tools off and guests are as for
  run_code. They are for Zinc's own chats: an API or MCP client gets them only by naming them
  in `zinc_tools_only`.
- `read_file {name, offset?, limit?}`: an attached file or a workspace file, by lines/pages.
- `search_files {query}`: only when attached documents are too large for the context (RAG).
- `run_code`, `fetch_url`, `read_file` and `search_files` also take an optional `description`
  (not `web_search`): what that call does, 3-8 words, past tense, written for the UI's one-line
  step label. It is a label only (ignored when the tool runs; calls without it still work) and
  rides on the step as `args.description` and a top-level `description` (tool_start, tool_approval,
  tool_end and the stored `tools[]`). The guard prompt tells the model to fill it.
- MCP tools: `mcp__<server>__<tool>`, from servers in the MCP settings (stdio command or HTTP URL).
Tool calls are grammar-constrained (valid JSON, known names). Client-supplied OpenAI/Anthropic
`tools` still work as before: those calls go back to the client; only built-ins and MCP run in zn.

Calls of one reply run side by side (four at most) where they only read: `web_search`, `fetch_url`
and MCP tools whose server marks them `readOnlyHint`. Questions come one at a time, results in call
order. `ZINC_TTFT_PROF=1` also prints the chat's side of each step.

Defaults: tools on in Zinc's own chats (/zinc/conversations turns and `zn chat` through the
store follow `/zinc/settings` tools.enabled, default true); mode `auto` (run everything) or
`manual` (each call waits for approval, with "always allow" per tool name in that conversation).

On the /v1 APIs built-in tools are OFF unless the request opts in (docs/01 D26:
a harness or a plain chat client never gets tools it did not sanction): no built-in schemas, no
guard prompt, no URL fetching. Opt-ins:
- `"zinc_tools": true`: every built-in on `/v1/chat/completions` (`false` is accepted and means off);
  on `/v1/messages` / `/v1/responses` it is a 400 (no result shape for non-free tools there, and
  it must not bypass the owner's approval mode).
- A standard server-tool entry in `tools`: OpenAI `{"type":"web_search"}` /
  `"web_search_preview"`, Anthropic `{"type":"web_search_YYYYMMDD",...}`: web_search and
  fetch_url only, for that request; the entry itself is not sent to the template.
`/v1/chat/completions` answers with normal tool steps / zinc events. `/v1/messages` and
`/v1/responses` (src/server/api/agent/agent_api.zig, srv_*.zig) run the loop on their own entries:
- Anthropic `web_search_YYYYMMDD` offers web_search, `web_fetch_YYYYMMDD` offers fetch_url
  (shown to the client as `web_fetch`), each alone; Responses `web_search*` offers both (a page
  opened is a `web_search_call` with an `open_page` action). Other server tools (code_execution,
  tool_search_tool, mcp_toolset, advisor; file_search, code_interpreter, image_generation, mcp)
  are a 400. The entry is consent: no approvals (auto mode, whatever /zinc/settings says), no pasted-URL
  fetching; the guard goes first in `system` / `instructions` (it still names every built-in). `max_uses` per entry (over it: the call is answered `max_uses_exceeded`, not run);
  `allowed_domains`/`blocked_domains` (Responses: `filters.*`; both: 400) filter search hits
  (and add `site:` to the query) and refuse fetches (`url_not_allowed`, checked after redirects);
  `user_location` is ignored (DuckDuckGo).
- Anthropic: `server_tool_use` (id `srvtoolu_<step id>`, input streamed as one input_json_delta),
  then `web_search_tool_result` (`web_search_result` url/title/page_age null; the first result's
  `encrypted_content` is `zinc:` + base64 of the text the model saw, the rest `zinc:`; errors as
  `web_search_tool_result_error`) or `web_fetch_tool_result` (the text as a `document`). Text
  that cites `[n]` gets `web_search_result_location` citations (`citations_delta` before the
  block's stop). `usage.server_tool_use.{web_search,web_fetch}_requests`. Sent back in a later
  request, these blocks become the call and tool turn again (src/engine/tokenizer/chat_srv.zig).
- Responses: `web_search_call` items (output_item.added, web_search_call.in_progress/searching/
  completed, output_item.done with `action:{type:"search",query,sources:[{type:"url",url}]}`);
  `[n]` in the text becomes `url_citation` annotations. Input `web_search_call` items are still
  dropped on later requests (their results do not come back).
- Client tools beside them still go back unchanged (tool_use / function_call); built-in calls in
  that same step are not run or shown. No `event: zinc` on these two APIs.
`--no-tools` turns the built-ins off everywhere, /zinc included.

## A project in `zn chat` (src/app/terminal_chat/coding/coder.zig, src/agent_tools/files/project.zig, shell.zig)

`zinc` is the same as `zn chat` (src/app/commands/names.zig: one program, the installers link the second
name), but for the model it begins with: `zn chat` starts Zinc's own, `zinc` goes on with the one
picked last. `zinc "fix the tests"` sends a first message, `zinc -c` and `zinc -p` are the chat's flags,
and a command's name (`zinc serve`) is still that command.

**The start** (`chat/begin.zig`, `chat/loading.zig`). The chat stands at once, whether a server runs or not.
Without one, and with Zinc's own model as the one that answers, the server comes up behind it:

- `zn chat` asks once whether it may, when another model could answer too, with the memory it takes and what is
  free. "Yes, always" is kept (`chat.own` in `settings.json`, "Qwen4 with zn chat" in `/config`). `zinc` with Zinc's own
  model as the last one asks nothing. With too little memory nothing starts: the first line says so and who
  answers (on a Mac the same rule as `zn serve` has, elsewhere under 4.3 GB free).
- In the last row, where the model's name will stand, a bar moves. The server writes its numbers eight times a
  second (`ZINC_LOADING`), the bar is drawn 25 times a second and follows them: never a jump, never back. Without
  bytes to show it says what goes on: the graphics card is made ready, or, once the model stands, how far it is with
  its instructions (on a Mac's processor that takes about a minute).
- A message sent meanwhile stands in the chat as sent and goes out when the model stands. Commands run at once, so
  `/model` can give it to another model. Esc takes it back into the line, and the loading goes on.
- When it does not start, the server's own reason is said and the last model is offered. With "No" the message is in
  the line again.
- Who leaves while it loads ends the server, unless "always" was chosen. One that stands stays while a chat is open or requests come, ends 30 minutes after that ([docs/16](16-cli-and-config.md), `server_idle_min`), and gives most of its
  memory back after 15 minutes without a request ([docs/42](42-low-ram-and-idle.md), `ZINC_IDLE_RELEASE_MIN`).
- Picked with `/model` in a running chat it loads the same way. The model from before answers until it stands, unless
  another one is picked meanwhile.

A task without a chat (`--prompt`, a pipe) and a terminal without a line editor wait for the server as before.

`zn chat` started in a folder works on that folder; what is different in HOME, a folder above it
or the root stands in "In a folder that is no project" below. `--no-tools` turns this off, and `zn chat --local` does not have it. The tools run in the
terminal's process, not in the server.

| Tool | What it does |
| --- | --- |
| `read_file` | up to 2,000 lines or 48 KB at a time, the lines wanted behind the name (`a.zig:40-240`), several files in `paths`; a PNG, JPEG or WebP as a picture |
| `edit_file` | `old` becomes `new`; `old` must be there once. Line ends, trailing spaces, curly quotes and dashes may differ, and only the matched bytes change. `until` names a long block by its last lines (once after `old`, at least 8 characters): all between is replaced, and the answer says which lines. `edits` is a list of such changes to one file, each on what the one before left: all or none. When `old` is not found the answer shows the nearest lines of the file (agent_tools/files/edits.zig) |
| `write_file` | a new file, or all of one whose present content was read to its end (`read_file`, or printed whole by a command); a part of it is not enough. CRLF line ends and a byte order mark stay; a file that is not UTF-8 is refused, `edit_file` changes it |
| `ask_user` | one to four questions with ready answers, in the panel below; not with `-p` |
| `show` | pictures for the person: `gallery`/`compare` (project files, or image URLs a fetched page showed), `choose` (ask which picture, by label, in the panel), `draw` (a chart or mermaid diagram, drawn by charts/). Kitty pictures where the terminal draws them, a numbered list with paths either way |
| `run_command` | bash in the folder, in a sandbox (below), 120 s at most: what takes longer goes on in the background. `outside`: without the sandbox. Linux and macOS; on Windows PowerShell, off unless `ZINC_WIN_COMMANDS=1`. Output is tidied (colours, redrawn lines, blank runs, a line repeated 3 or more times, node's own stack frames, the project's folder in paths: agent_tools/shell/squeeze.zig); over 32 KB its start and end stay and the whole is saved in the chat's `/tmp/out-N.txt`, named in the note |

- What the model is told (chat/prompt.zig) comes in two lengths with the same facts. Zinc's own model gets
  about 4,400 characters: how to work, and the tools in the order of use. A provider's model gets about
  1,900: only what it cannot know (the day the chat began, the system), and nothing that stands in a tool's
  description. Both say how Zinc sounds, dry and blunt, and that what failed, is risky or was not tested is
  said all the same; and that a person is "you", whose word on themselves, their computer and their wishes
  is taken without a lecture, while facts about code, tests and results are checked first. A path is in them only where the folder is no project. The text and the tools stay the same for the whole chat: another word
  costs a provider's model its cache, and Claude Opus 5.6 refuses its own signed thinking then. Where no command can run, that is the second sentence, with the
  reason, and that no build or test can be claimed. Ahead of instruction files and skills stands which of
  Claude Code's tool names is which here.
- A model is told which one it is, whose, where it runs and how much it is set to think, in one line of the
  system text (chat/self.zig): "You run on Claude Haiku 5.5 from Anthropic, and your thinking is set to low."
  The line stays as it was when the model came into the chat, also through `zinc -c`. After `/model` or
  `/think` the next message ends with "[From here on you run on ...]", so nothing that was sent changes. A
  subagent is told of itself. The setting in the request is what counts.
- Paths stay in the folder, also through links, and never reach `.git`. All three file tools also work
  in the chat's own `/tmp` (chat/own_tmp.zig; nothing there is asked about or undone). `read_file` also
  opens ordinary files elsewhere (not hidden ones in HOME, no known login names).
- A change is whole or not made (agent_tools/files/whole.zig): the new text goes into a file without a name in the
  same folder, reaches the drive, and takes the old one's place, so a full drive or a lost power supply
  never leaves a part. Mode, owner, ACLs and other attributes go with it, and a link stays a link. A
  file with a second name, or somebody else's, is written in place and gets its old text back when
  that fails; so is every file on Windows. It costs the wait for the drive: about 3 ms,
  more while something else writes much. Only on ext4 with its default options does that wait come after
  the answer: ext4 writes the new text before the rename counts. btrfs and APFS do not promise that.
  A drive that breaks while it writes shows there only after the answer, and Zinc does not hear of it;
  /undo has the old text.
- **Auto**, the default (settings.json `tools.mode`), asks before real damage and before nothing else:
  deleting or writing over what `/undo` cannot bring back, sending or publishing, root, files with logins.
  Where a command runs is Zinc's business and never the user's: no text of the chat speaks of it.
  1. Rules in code (chat/rules*.zig over a parser, chat/words.zig; rules_auto.zig has what auto mode adds).
     Free: reading, wherever it is, but for logins; writing where `/undo` has a copy, where nothing was
     before, in scratch folders (`/tmp`, Zinc's own, macOS' `/var/folders/*/*/T`); fetching from the web and
     GitHub; looking at this computer (`ps`, `systemctl status`, `brew list`). Asked: `git stash drop`,
     `branch -D`, force push, whatever changes something on GitHub, `npm publish`, `sudo`, `~/.ssh/config`, a login in a request
     or an address, what starts programs later (`~/.zshrc`, `~/.local/bin`, `.git/hooks`, an agent's settings).
  2. The judge (chat/judge.zig) for what the rules cannot follow (`python -c`, a script, loops with
     variables) and for `git push` and the like: one request of its own to the same server, thinking off, with
     only "allow" or one of four "ask" reasons possible. It sees what the user wrote, the folder, the command,
     and whether text from the web is in the chat; no file, page, output or reply. No answer in 8 s, or a
     strange one: ask. `benchmarks/answer_quality/judge/run.py` checks it on the real model: a wrong "allow" is the failure that counts.
  3. The question, with the reason. A yes holds for its kind for the rest of the chat (chat/quiet.zig), and one
     question is for all that ask the same in a reply: "Push 3 branches?". It does not hold for text from the
     web that comes later, for a program's name alone ("Run this with pass?"), or for what decides over rights.
     A change on GitHub with `gh` is asked about each time: the judge is not asked and there is no "always".
     The question about one, or about a push, names the repository, and shows under the command what it takes
     from a file (`--body-file` and the like; chat/github.zig).
     "Always" keeps the parsed command (`git push`, `npm run build`) for this project in
     `~/.zinc/allowed.json` (chat/allowed.zig, 0600), and "don't push" in the chat still holds.
- A command first runs shut off from the user's logins and home (below), also when the model wanted `outside`
  for it and nothing in it needs that. What needs a login of git's or gh's, or the home, runs as the user at
  once, by the rules above. One that failed for want of it and changed nothing gets a second go as the user by
  itself. The model hears of it only when it did not work, in one short sentence.
- `/tmp` is one folder with one name (chat/scratch.zig): for a command, whether it runs as the user or not, for
  `read_file`, `write_file` and subagents, on Linux and macOS. It is the chat's own; a file that only the
  system's `/tmp` has is found there too.
- **Manual** shows each change or command in full and asks. Shift+Tab switches for this chat.
- **YOLO** (`/yolo`, typed at the terminal only) asks nothing in this chat: no question, no rules, no judge,
  for commands inside or outside, changes, new folders, new network hosts or the server's own tools.
  The mode line says YOLO until `/yolo` again, Shift+Tab, `/plan` or a mode in `/config` ends it; a new
  or resumed chat starts without it, and nothing about it is saved. sudo still asks for the password
  (a hook that says no, a plugin's never rule and sudo options Zinc never passes still stop a call).
- A question stands in place of the line (panel.zig): arrows or a number choose, Enter takes it,
  `y`, `n` and `a` work too, and the last answer is yours to type. Keys of a word being typed are
  for the line: the question waits for a pause. The title is short, the grey line under it says why. What
  each answer leads to stands beside it, or under it where there is no room, and the one that whoever asks
  would take has "recommended" at its end. Several questions have tabs; the last page has a row for each
  with its answer, Up and Enter change one, Enter on "Send" sends them.
- The command that a question is about stands in it, right above the answers (asks.zig, block.zig): whole
  in up to six rows, else the rows that count and then its beginning, and `Ctrl+O` has all of it. The words
  that made Zinc ask are bold (hot.zig asks the rules again without one word at a time, for a tenth of a
  second at most, and says so when that was too short). The title names them only when the rest of the command
  would run without a question: "Run this with sudo?", "Let this change /etc/passwd?" (ask_title.zig). That
  nothing has checked the rest is never cut off, "always" is offered only where all that it covers can be
  read, and letters that do not show are written out. What a tool is called with is only shown there: nothing
  that the model writes becomes part of the question itself.
- `-p` has nobody to ask: it refuses `outside`, and what would ask.
- The sandbox: the project and `/tmp` are writable, the programs on PATH and in `/opt` are there, HOME
  is one of its own that keeps the caches. Of the user's HOME nothing else shows, but for a file or
  folder that the command names (`rg x ~/data/other`): it can be read there, not changed, without
  the logins in it (by their names), and from then on the network waits for the judge, as with text
  from the web. A folder with over 40,000 entries does not show; such a command goes outside.
- The project's `.claude`, `.zinc` and `.agents` that are there are read-only to a command. One that a
  command makes is asked about after it.
- git works in it (agent_tools/git/gitbox.zig): add, commit, branch, switch, stash, under the user's name.
  Read-only are the hooks, the settings and files they include, other worktrees and submodules: the
  user's own git would run what they say. A repository inside the project is taken out of the
  index again for the same reason. What takes work away asks here too, when `/undo` has no copy of it:
  `stash clear`, `branch -D`, `clean -x`, `rm` of ignored files older than the chat (build folders are
  free). `reset --hard`, `restore` and `rm` of files it has a copy of just run, and so do `rebase` and
  `--amend`: git's log keeps the old commits.
- The web works in it (agent_tools/sandbox/sandbox_net.zig): its network is empty but for a proxy that zn serves,
  which looks names up itself and connects only to public addresses, ports 80 and 443. This
  computer, the LAN and the tailnet are out of reach. Programs that ignore `http_proxy` have none.
- Text from the web, an MCP server or other people in the chat (also from `gh issue view`, a sandboxed
  `curl`, or the user's own `!command`; not from an install or a build) changes three things: a
  sandboxed command waits for the judge when it first connects to a host; outside, the judge is told of
  it, and a saved "always" no longer outweighs its doubt; and git asks when the project has hooks of
  its own, which the agent could have changed. Files and sandboxed commands go on without a question.
  In auto mode a command that by its words only fetches does not wait, nor does one for a known site or, from a
  package manager, for the place its packages come from. `fetch_url` asks there only for an address that looks
  like it carries a login.
- With one slot (`--sessions 1`) there is no judge: it would push the chat out.
- A pipe fails when any part of it fails, so `test | tail` still says that the test failed.
- The model likes to end a test in `| tail -20`, and then sees one failure of many. All that goes into a
  last `tail`, or into a last `head` behind a test or a build, is kept beside it (agent_tools/shell/untail.zig). When
  the command failed or was stopped, the result has all of it, up to 32 KB, and says so; of more it names
  the file. One that went well is cut as the model asked. A pipe that does more is left as it is.
- The exit line says when nothing was printed (`[exit 0, and it printed nothing]`): a test file without a
  main passes for a test, else. A `grep` or `diff` that ends with 1 is no failure (chat/exit_line.zig).
- `/tmp` in a command is the chat's own and lasts as long as the chat. A background process ends
  with its command, and the result says so.
- **On Linux** the project's folders go into the sandbox as open files (agent_tools/sandbox/binds.zig), so a command that
  still runs cannot put a link in their place while the next one starts. That takes bubblewrap 0.10.0 or
  later (or 0.6.3). With one between those, only one command at a time runs in a project: the next is
  refused with a sentence that says why, for as long as one in the background goes on. Before a command
  runs, the sandbox looks whether each folder in it is the one that was open: bubblewrap does that from
  0.10.0 on, but not Ubuntu 24.04's 0.9.0, which takes open files too.
- **On macOS** the same rules are kept by the system's own sandbox, Seatbelt, through `sandbox-exec`
  (agent_tools/sandbox/seatbelt.zig writes the profile, shell_mac.zig runs it). All is refused but what the profile
  names, and the folders in it come from the same code as on Linux. What is different there:
  - `/tmp` belongs to all programs, so it is shut (but for the one file that `diff <(a) <(b)` keeps
    there). A command that says `/tmp` gets the chat's own folder's path instead, and what it prints says
    `/tmp` again. `$TMPDIR` is the same folder.
  - The network is the computer's own. A command reaches zn's proxy, and of the local ports those a
    development server likes (3000, 5173, 8000, 8080 and the like) and any that stands in the command,
    as long as nothing else listens there when it starts. Tests that take any free port (port 0) do
    not work in it: they run with `outside`, and the result of the one that failed says so. (The profile
    language has no ranges of ports, and with all of them open a command could stand in front of a
    local database: tried on 2026-12-24.)
  - Programs cannot be told of changed files (FSEvents is a service). Vite, webpack, Next.js and tsc get the
    settings that make them look themselves; `node --watch` and others run with `outside`, and are told so.
  - It has no way to launchd (mac_procs.zig), and so to no service: no keychain, clipboard, AppleScript,
    `open`, `launchctl`, notifications or windows. As in a container its user has a number and no name:
    `id -un` says 501. `sudo`, `ps`, `top`, `crontab` and `at` do not start in a sandbox at all, and
    `pgrep`, `pkill`, `killall` and `lsof` find no program but the command's own. The result says so.
  - What a command left running is found by a mark in its profile, also when it began a session of its
    own, and ends with it. When zinc itself is killed by force, the command's session ends at once; only
    a process that began a session of its own would go on then.
  - No program can ask macOS which certificates to trust. So the tools get Apple's list of roots as a file
    (agent_tools/sandbox/mac_roots.zig): curl, git, cargo, pip, node and what uses OpenSSL. A Go program (`go get`, `gh`) takes
    none and runs `outside`; Apple's own python3 and ruby fail on sites with a newer root. A company's
    own root certificate is not in the list.
  - Programs that make a Seatbelt sandbox themselves (`swift build` without `--disable-sandbox
    --build-system native`, Bazel, Nix) cannot do so inside another. Xcode's simulators and the GPU are out of reach.
  - Apple calls `sandbox-exec` deprecated and its language undocumented. Chromium, Codex and Claude Code
    use it all the same. zinc tries it before the first command: where it does not hold there are none.
- **On Windows** commands are off. See [34](34-windows.md).
- `zn sandbox-check` tries to break each rule on your computer, with files made for that, and says
  what held.
- **Reading ahead** (remote.zig `early`): when the chat opens, after each reply, and at the first
  key after a minute's pause, the server is sent the conversation with `"zinc_read_ahead":true` and
  `"n_predict":0`. It reads everything up to where the next message's words begin, so a message
  costs only its own words.
- The chat has a screen of its own (screen.zig over the terminal's alternate one): when it ends, the
  terminal is as it was before. The wheel, PgUp and PgDn scroll, Esc goes back to the newest row.
  Dragging marks text and copies it, two clicks take a word, three a line; with Shift held the
  terminal's own selection works. What is copied is the text as it was written: no margin, no bar of a
  code block, no line number of a change, and a line that took several rows in one piece. A click puts
  the cursor into the line, takes a row of the menu, opens a tab, or marks an answer or a row of a list;
  a click on the marked one takes it, as Enter does. A click on a step opens it where it stands with all
  that it said, and folds it again. A click on a web address opens it in the browser; over ssh it is
  copied, and one that seems to carry a key is not opened. A click on a file's name, also with a line
  ("shelf/store.py:25"), opens it there in `$VISUAL` or `$EDITOR` when that is a program with a window
  (code, cursor, zed, subl and others, opens.zig), else in an editor that is installed (VS Code, Cursor,
  Zed, Sublime Text, in this order; on a Mac in the application folders, elsewhere on PATH), else in what
  the system has for it. "Files open in" in `/config` names one of them. An editor of the terminal is not
  started over the chat. The file has to be there, in the project or where Zinc may read
  without a question. One that the system would run shows only its folder. Over ssh the path is copied. `/config`, "Stays after leaving", puts the whole chat into the terminal's own
  history instead. Windows always does that.
- The screen wraps the text itself: each line says how it goes on (`Flow` in screen.zig), and a table or
  a rule comes with its source. So a chat in a window of another size looks as if it had been written
  there. `Ctrl+F` opens all of it in `$PAGER` (or less) to search it, which the terminal's own search
  cannot do on another screen, and `Ctrl+G` opens the message in `$VISUAL` or `$EDITOR` (outside.zig).
- **A table** (table.zig) has one line under its head, and an empty row only beside one that wraps. Its
  columns are as wide as the fewest rows ask for, a column of numbers stands to the right unless the
  source says otherwise. Where columns would get narrower than their words it is a list: the first
  column, and under it name and value. What models get wrong is put right: no line under the head or one
  of long dashes, an empty line between the rows, a row without its end, a cell too many or too few.
- **A ```mermaid block is a picture** (`charts/`): Zinc draws it itself, in line and block characters, for
  every model writes Mermaid already. Known are flowchart and graph with their groups, stateDiagram,
  sequenceDiagram, xychart, pie, gantt, timeline and mindmap; any other stays the code that it is.
  `xychart-beta horizontal` is drawn with its names on the left, bars to the right and each number
  at the end of its bar, never colour alone.
  graph.zig reads a flowchart forgivingly (a bracket or quote without its end, arrows that Mermaid does
  not know), layout.zig puts it in layers (places.zig, ways.zig: every line has its own way), frames.zig
  draws the groups.
  What is too wide is turned (from left to right becomes down), then its words wrap more, then it is a list
  ("A → B   yes"). So nothing is ever shown in half: mermaid_test.zig reads pictures of made-up graphs back
  and compares the edges. Limits: 32 KB of source, 120 boxes, 240 arrows; the slowest found took 0.14 s.
  - Until the block ends one grey line says what is coming; then the picture is there at once.
    One without an end, since the reply was stopped or the model forgot it, says so under the picture.
  - A window of another size has it drawn again. Marked and copied, over more than one row, it gives its
    source with the fence: that can be pasted into GitHub or an editor, and it is a picture there too.
  - Grey lines, the terminal's own colour for words, and the blue of the message line for bars and curves.
- A character is as wide as Ghostty and kitty draw it (text.zig, widths.zig from
  dev_tools/generated_code/gen_widths.py): an emoji with its sign, colour or family is one, a mark takes no column. No row
  wraps by itself, and what follows an emoji is placed by its column, so an older terminal that draws
  one narrower still has the rest in its place.
- Keys come in kitty's keyboard protocol where the terminal says it knows it (theme.zig asks, keys.zig
  reads): Shift+Enter is a new line there, and Ctrl+C is Ctrl+C on a keyboard of another alphabet.
  tmux and xterm send Shift+Enter with their own setting (`extended-keys on`). Alt+Enter, Ctrl+J and a
  `\` at the end work everywhere.
- `NO_COLOR` keeps the chat as it is, bold and dim too, without the colours.
- The bottom rows stay in place (dock.zig): over the line the latest thinking and what goes on,
  with the time and the tokens so far. In the empty line the cursor stands before the hint.
- Under the line one row reads from the left: the mode, who answers, its speed, how full the chat is and
  what it cost, then what there is to say ("Copied"). It is the last row, also under the command menu. Where
  it is too long the word "mode" goes, then the speed, then the model; the mode always shows. With root's
  rights the mark before the line is a yellow `#`, and the row says so after the mode.
- The two lines are a quiet blue, mixed from the terminal's own background (`from` in theme.zig); the mark,
  the mode and who answers have the blue itself, paler on a grey background so that it can be read. With
  16 colours they are the terminal's two blues. A file in the text is a brighter one.
- **The start** (start.zig): name, version and folder, and right above the line up to six chats, the newest
  nearest: in the home folder each project with its last chat, in a project its own. Only the user's chats,
  not a script's. A click opens one. Tab in the empty line goes into the list, Up and Down move, Enter opens,
  Esc or any other key goes back to the line. A chat of another folder goes on there: the program begins anew
  in it (on Windows: `/resume` here). A thread reads the chats while the terminal answers what it can do, so
  the start waits for nothing; what takes longer than a second stays away, and the line never moves. The
  first thing that is sent ends the start, and the text stands at the top of the window.
- **Nothing moves without a reason.** The text goes up when more of it comes, or when what goes on needs rows;
  it does not come down again when they go: they stay empty, and the next text goes on into them (`base` in
  screen.zig). What the user opened, a menu or a list of models, gives its place back. The rows for the
  thinking are all there from its first one, and a menu keeps its height while one types in it. The box and
  the text are drawn by one thread, in one picture that the terminal shows once it is whole.
- **The model's words flow** (stream.zig). They come in bursts, several tokens at once from a model that
  guesses ahead, whole lines from some providers. The letters of a burst come up over the time until the next
  one, 60 pictures a second, about 100 ms behind the model at most, each where it will stay; all of them at
  once when the answer ends or another step begins. The light over the live line has 30 pictures a second.
- **Scrolling goes with the finger** (slide.zig). Ghostty and kitty give a report for each row that two fingers
  went over the trackpad: each is one row, in the next picture. A wheel's tick is several: they run through
  one after the other in a tenth of a second, 120 pictures a second here and 30 over ssh, and so do Page Up,
  Page Down and the way back to the end. A key, a click or the other direction stops it. A terminal moves
  text by whole rows, so nothing smoother than a row at a time is possible. A terminal that gives one report
  for a tick gets three rows for it, until its reports come as thick as only a trackpad's do.
- **Scrolled up**, the first row of the window has the message that one reads the answer to, once that has gone
  out of it; a click there goes to it. "Jump to the end" is a button in the empty row over the live line, or
  over the last row of the text while nothing goes on; it says "New text below" when some has come. Both lie
  over the text: no row moves for them, and scrolling leaves them where they are. A click or Esc goes to the
  end; while a question is asked Esc is for that.
- Only what changed on the screen is written (cells.zig): a typed letter costs about 15 bytes, not its
  row. Nothing is erased before it is written over, and a picture is one write in a synchronized
  update (mode 2026) where the terminal says it knows that.
- **What only some terminals do.** At the start each is asked for its name (XTVERSION, kind.zig), which works
  over ssh too, and for mode 5522. One that says nothing, an unknown one, and tmux and screen get none of it.
  At the end, at a kill or a crash and while your editor has the terminal it is all taken back (`extras` in
  loop.zig).
  - *A progress bar of its own* (progress.zig, OSC 9;4): Ghostty 1.2, kitty 0.47, iTerm2 3.6.6, Windows Terminal,
    ConEmu. How far Qwen4 is while it loads, a moving one while a turn works, yellow while a question waits, red
    when it stopped on an error, until you press a key. Ghostty takes a bar away 15 seconds after the last word
    of it and kitty after 60, so it is said again every 8: a chat that is gone leaves none behind.
  - *The mouse pointer is a hand* (hand.zig, OSC 22) over what a click takes: a file, a link, a line of work that
    opens, a button, a row of a list. Ghostty 1.4 and kitty, and not over ssh: the terminal has to tell each
    cell the mouse goes over (mode 1003).
  - *Its clipboard* (far_clip.zig, OSC 5522): Ghostty 1.4 and kitty 0.45, also over ssh, where it is the one of
    the computer you sit at. See Ctrl+V below.
- **A right click opens one row at the mouse** (at_mouse.zig), or ctrl+click: Copy, Info, Open. Copy takes what
  is under it: what is marked, a link, the path of a file, the command of a line of work, a block of code, else
  the answer or your message as it was written, with its Markdown (texts.zig keeps the last 512 KB for that).
  The last row says which it was. Info is one row with the few figures that are known: who answered, how long
  it took, tokens, speed or price; how a command went, how long, how many lines; size and day of a file. Open
  does what a click does. A click takes a word, so do Left, Right and Enter; Esc or any other key closes it.
  What it is about is found when it opens. Ctrl+X opens it for the last answer, where a terminal keeps the right
  button for itself. Not in the terminal's own history, where it has the mouse.
  - Ghostty hands the right button to a program that asked for the mouse, on a Mac and on Linux, and ctrl+click
    on a Mac as ctrl and the left one; Shift and the right button open Ghostty's own menu. kitty and WezTerm hand
    it over too, with Shift as the way past. tmux with its mouse mode on hands it to a program that asked for
    the mouse. GNOME's terminals show their own menu beside it.
- With nothing going on the chat sleeps: a key, the window's size, the end of a command in the background
  or another terminal wakes it at once, and by itself it looks only every ten seconds (for the branch).
- **Over ssh** (`SSH_CONNECTION` or `SSH_TTY`) the words of an answer are drawn 30 times a second at
  most, by the box's own thread: a typed letter goes out at once and before them, and many steps of the
  wheel are one picture. What scrolled past in between is never sent. The chat never waits for a line
  that is slow or dead.
- `/` lists the commands that most people need (commands.zig `list`), and `@` the project's files
  (menu.zig); letters narrow the list to the nearest. What is needed now and then, and other names for
  the same (`rest`: `/history` is `/resume`, `/stats` and `/cost` are `/usage`, `/tasks` is `/jobs`), shows
  once its name is begun; a skill of the user's goes before a borrowed name. Enter runs a command that
  was named or chosen with the arrows. A word that only stands in a description is shown and not run, and
  where several names begin so, one that changes something is written into the line first. `?` alone
  shows the keys, `/help` the ten commands to begin with, `/help all` the rest.
- The best match comes first: the start of a name, a word's start in it, letters somewhere in it, its
  letters in order, one slip of the hand (guess.zig: /cmpact, /modle), and last what a description says.
  Among those that fit as well, what this user runs most: `~/.zinc/commands.json` has a number beside
  each name (uses.zig) and never leaves this computer. The rest of the marked name stands grey behind
  the cursor; Tab or Right takes it. A name typed with a slip is only written into the line: it runs with
  a second Enter.
- What may come after a command shows under it (offers.zig): the models used so far after `/model`, the
  levels that differ for the present model after `/think`, the files that changed after `/diff`, the
  earlier chats with their age after `/resume` (which takes a title, too), and what a skill says of its
  arguments (`argument-hint`). Nothing is marked before a letter of it is typed, so Enter still opens the
  screen of `/model`. A part of a path is an answer itself: `/diff src` stays as it is.
- In a message a skill can be named after any space: "fix this with /tdd". Its text goes along as if it
  had been called with the message (skills.zig, `named`), but not when a long paste or a script names it.
  A path or "and/or" opens nothing, and a command is one only at the start.
- `Ctrl+S` puts away what is typed, with its pastes and pictures; the row below says "draft kept". It comes
  back after whatever is sent next, or with `Ctrl+S` in an empty line. A chat that is left keeps it.
- `!command` runs in your own shell, and Zinc sees what it said.
- `/config` changes the start mode, the thinking, the notifications, where files open and what stays in the terminal
  (prefs.zig), in the server's settings.json. Its page "This project" (brings.zig) has the instructions,
  MCP servers, hooks and plugins that come with the files, and turns on what waits for a yes.
- On a Mac a turn keeps the computer awake, as `caffeinate -i` does (awake.zig; `pmset -g assertions`
  shows "Zinc is working"). It ends with the turn, and while a question waits for you. The screen goes
  dark as ever, and a closed lid is sleep. "Stays awake" in `/config` switches it off.
- **Pictures** (pictures.zig, attach.zig, src/agent_tools/files/picture.zig): what `read_file` opens the model
  sees, in the tool's result, and you see as a thumbnail with its path. So with your own: paste or
  drop a file's path, write `@file.png`, use `/image`, or press Ctrl+V with a picture in the
  clipboard. A video (`/video`, `@file.mp4`, a pasted path) goes as a video only to a model whose
  provider says it takes one, in chat completions; to any model that sees pictures it goes as
  eight evenly spaced frames through ffmpeg, with no sound, and both are said. A sound file
  (`/audio`) goes only to a model that hears, as MP3 or WAV in chat completions; to any other
  model it is not sent, and that is said too. It stands in the line as `[file.png]`, and Backspace takes it out.
  Ctrl+V still brings only a picture: from the clipboard (wl-paste, xclip, or osascript on a Mac).
  Ghostty and kitty draw them (Kitty graphics protocol, Unicode placeholders: ordinary text to the
  scroll region). Any other terminal, tmux, `NO_COLOR` or a pipe gets the name, pixels and KB.
  The end of the chat frees them, and so does `/clear`, once /undo cannot bring them back.
- **Ctrl+V over ssh** asks the terminal (OSC 5522, far_clip.zig), also here when neither wl-paste nor xclip is
  there. First what the clipboard holds, which it answers without a question; then the picture, or the text
  when there is none. Now Ghostty shows you what is in it and asks whether Zinc may read it. It can remember
  that until the terminal is closed (`clipboard-read` in its settings: ask, allow, deny). A paste with the
  terminal's own key (Cmd+V, Ctrl+Shift+V, the middle button) comes the same way without a question, with a
  word that is good for that one time: the text, or the picture when there is no text. Only PNG, JPEG and WebP
  and plain text are asked for, 32 MB at most, only the answer to the last question counts, and no byte of a
  text is a command. When the terminal does not keep to it, the next paste comes as bracketed text as before.
- A picture may have 8,192 pixels a side, 16 million in all and 64 MB. One over 2 MB goes to the
  model as a smaller PNG: a request holds 16 MiB, and each one carries all of the chat's pictures.
  Past 11 MiB of them the oldest are left out.
- What answers a question has to be meant for it. It waits until nobody types; then it must have been in
  sight for a moment (0.6 s, with a draft in the line 1.2 s) before Enter, a letter or a digit answers it.
  What comes earlier stays with the line, and that is said. Pasted text is an answer in words, never a
  choice. Esc, Ctrl+C and the arrows work at once, and so does a list that the user opened.
- A paste whose end mark is lost ends with the next key, or by itself after 3 s (10 s over ssh). No byte
  in a paste is a command.
- What was typed is kept in `~/.zinc/chat_history` at once, with its folder: several chats add to it side
  by side, and Up offers this folder's messages first. A thread of its own writes it: on a busy drive such
  a write can take seconds, and the thread that draws and reads the keys waits for no file.
- Ctrl+Z takes back an edit of the line, also one that Ctrl+C or Esc cleared, and Ctrl+Y puts back what was cut. A paste of more than
  8 lines or 1,200 bytes stands as a short mark. Ctrl+T shows the thinking in full. Esc or Ctrl+C stops the reply.
- The same call three times gets a hint, five times ends the exchange.
- **Every block begins with a dot**, with an empty row before and behind it (`gap` in display.zig): white
  the model's words, grey what was done, green a change, yellow what waits for you.
  What belongs to a block hangs under it without one, so the work under its sentence. The lines of the start
  and those under a command of yours have none.
- **The end of an answer** (`brief` in stats.zig): nothing. From 15 seconds on one grey line without a dot
  says how long it took, and what it cost at a provider that costs money. How it ended when that was not by
  itself is always said: "stopped", "cut: the context is full", "thinking cut short"; a cut has its own line.
  `/usage` has the time and the price of the last answer, and the time of all of them.
- **How a chat reads** (display.zig): the model's words are the thread. What it
  did between two texts is one grey line right under them (deeds.zig) that only counts: "Read 3 files, ran 2
  commands, 1 failed". What they were, how they went and what they printed stands where a click or Ctrl+O
  opens it; while a command runs the live line names it. The line grows where it stands. A change of a
  file has a line of its own with its diff, the words that changed brighter (change.zig): up to 12 lines,
  then "+N more lines", and the same for a new file. Its lines are the fewest that can go and come
  (src/agent_tools/files/line_diff.zig, Myers, as `git diff --minimal`), also of several edits to one file and in /diff. What once stands does not shrink later. An exchange ends with its time and, at a provider, its price.
- **Blue is a file or folder that a click opens** (`clickable` in opens.zig), of what an answer has between
  backticks: one that is there, in the project or below the home, and that Zinc may show. It is looked for
  once, when its closing backtick comes, and only where it can be a path; nowhere else, since nobody has
  clicked. A whole command that the user is told to run is bold (meant.zig reads the words before it).
  Every other code word is warm (`code_word` in theme.zig), a soft tan on a dark ground and a brown on a
  light one, so that it is told from the words around it and promises no click. In a table's cell too, where
  no file or command is looked for. With 16 colours, NO_COLOR or an unknown background it is plain text.
  Code blocks have their own colours.
- **Red is what is broken still when the reply ends** (`broken` in deeds.zig): the last run of a check, a test
  or a build that failed (checks.zig knows them; one of the same kind that covers it counts as run again,
  `pytest` for `pytest tests/a.py`), and a change that could not be made. While the reply runs every failure
  is grey, exit code and all, and what failed on the way stays so. At the end those lines are drawn again
  in red where they stand, by `zinc -c` too. The terminal's own history cannot be drawn again: there such a
  line is red at once when nothing up to there has put it right. A program that is not there checked nothing.
- How a command went is read from what it printed (src/agent_tools/shell/outcome.zig): unittest, pytest, cargo, zig,
  go, node, jest, vitest, bun and ctest give "12 passed" or "1 of 15 failed" with the first test that
  failed and its reason; all others "exit 1" and the first error. The model gets the output as before.
- While a command runs, its last three lines stand under the live line.
- **The live line heats up** (`Shine` in theme.zig): it glides from grey over yellow, 10 seconds into a step,
  to orange after a minute, never red, and a light runs over its words. The time is that of the step that
  runs, not of the exchange. A new step cools it down within a second; the light goes on where it is, also
  over other words. Only its mark and words have the colour. All that needs 24-bit colour and a known
  background; elsewhere there are the three fixed steps (`heat`), with 16 colours no orange, with NO_COLOR
  nothing.
- **Subagents and jobs** stand in a list right under the line you type in (under.zig): a name, and at the
  right how long it is at it ("waits" before its turn). A word stands only where one asks something, with a
  yellow dot, or has failed, with a red one and why. One that is done leaves the list at once and one line in
  the chat, `Finished "Audit codecs"   31s`, that a click opens with its answer; one that failed stays until
  the model has gone on. The line does not move while rows go, only when the list is empty. Down from the
  last row of the line goes into the list, and from its last row on to those of this chat that are over;
  `/subagents` shows all of them at once. Up from its first row, Esc or a letter goes back; a click marks a
  row. The subagents of a chat stay for as long as it is open, and /undo after /clear brings them back too.
- Enter on a row, or a second click, shows that one in the chat's place (pane.zig): a subagent's whole task,
  then its words, steps and changes as the chat draws them, live and also when it is over; of a job its
  command and what it prints. The last row says whose it is. Left and Right go to the others, Esc back to
  the list; nothing is typed there. Each subagent has a Display and a Screen of its own that its thread
  writes, looked at or not (up to 1 MB of text each, the last 100 of them). A question comes up in the
  chat, where what it is about stands, and the view is back once it is answered.
- `Ctrl+O` opens the last line of work in sight, a click any of the last 400 steps (up to 4 MB of them): a
  line for several steps opens into those with how each went, and each of them into all that it said; a
  line for one step into all of that at once. Again folds it. In the
  terminal's own history `Ctrl+O` asks which step, and prints it.
- A change that is asked about stands over the question, and as any other change once it is answered. That something is gone for good is never folded away.
- Text begins at the top of the window; the live line follows it. Text, bars, changes and lines across end
  together, two columns from the edge and never past 150 (`cap` in screen.zig).
- **Colours and marks** have their names in one table in theme.zig, each with one meaning: grey what steps
  back, the live colour what goes on now and a mode that is not the usual one, bright blue a file in an
  answer, warm its other code words, green and red what came and went or went well and badly. A test fails when a colour is written anywhere else.
  The grey is ours, at least 4.5 to 1 against the background, not the terminal's dim (cells.zig).
- A message typed while it works goes to the model at its next step. A command that only tells
  something (`/help`, `/context`, `/usage`, `/jobs`, ...) answers at once, over the line (beside.zig: it reads
  a still of the chat, taken at each step), and `/exit` ends the chat after the step. The other commands
  wait for the end. What waits stands over the line (waiting.zig). Up takes the last one back into the line,
  and those before it; Enter keeps the change, an emptied one is dropped, Esc leaves it as it was.
  The one being changed is not sent. Esc on an empty line stops the work and sends what waits. When a
  message gets no answer, what waited behind it is not sent into that: it stands in the line, as one
  message, until you send it, and a command among it, with what comes after, waits for your next one.
- `/clear` leaves a job in the background running. Its end is a dim line in the new chat, whose model hears
  nothing of it; the model of the old one does when `/undo` brings that back.
- `/btw question` asks something beside the work, also while it goes on (btw.zig): a request of its
  own with a short account of the chat and no tools. The answer stands over the line until Esc and
  is kept nowhere.
- `/compact` lets a summary by the model stand for the conversation; the user's own words stay as
  they were (shorten.zig). It happens by itself while nothing goes on, once the chat passes 48K tokens
  or 70% of the context, and a message ends it at once; and before the next step past 64K or 80%. With a
  provider's model only past 80% and before the next step, for it costs money.
- `/context` shows what the next message takes along (context.zig, context_view.zig): how full the
  context is, a bar and a row for each part (your messages, answers, thinking still sent, files read,
  changes, commands with their output, other results, pictures, Zinc's instructions, the tools, skills,
  the project's rules), the five largest single pieces, and how much is left until old output is set
  aside or the chat is shortened. It counts what is sent, so briefs count as briefs. The server's
  tokenizer counts (`POST /tokenize {"texts":[…]}` -> `{"counts":[…]}`); without it the length says
  about how much. What the server counted beyond the parts for its last answer (its own rules, the
  marks between messages) stands as "The server's own part", and when it counted less, that is said.
- Long work is trimmed as it goes (trim.zig): when the context passes what the graphics card holds at
  full speed (95% of `card_ctx` in `/props`, within 24K and 128K tokens, else 48K; 32K while nothing goes on), old tool outputs are
  sent as one line each and old thinking not at all. The newest 12K tokens stay whole, and so does
  everything that is saved.
- `zn chat -c` goes on with the last chat of this folder (last.zig), all of it on screen again
  (replay.zig), also after a crash: each step is written down as it ends (journal.zig,
  `~/.zinc/conversations/ID.live`) until the exchange is saved. The file is locked while it runs: a
  second window with the same chat leaves it alone.
- What stands on screen after `zinc -c` is what stood there: also your own `!commands` with what they
  printed, the thinking where all of it shows, and above a chat that was shortened the ones it came from,
  eight at most. Ctrl+O opens the old steps whole.
- A chat keeps the folder it works in (`/history` has this folder's chats first and names the others'),
  who began it (what `zinc -p` or another agent did is not what `zinc -c` goes on with), and the model
  that answers in it (own_model.zig). One that goes on in another folder says so, to you and to the
  model; so does one whose model is not connected any more.
- When room is made in the middle of a task, the work goes on in a new conversation, which is saved at
  once: a chat that ends after that comes back with every step, and the old one stays as it was.
- **When the connection is lost** or the window is closed (leaving.zig), the step that runs is finished
  and saved, and nothing is begun after it. Then the chat ends: over ssh after two minutes, on this
  computer at once. Ctrl+D in the middle of a task stops the step and ends the chat at
  once; /exit lets the step finish first. `zinc -c` says in a line what happened, with the commands in the background that ended with it,
  and has the half typed line again, with its pictures, and what waited behind the work; a command among
  that is named and not run. "go on" carries on with the task. A question nobody could answer
  is no "no": the model hears that, and asks again.
- A chat is open in one terminal at a time (`ID.open` is locked). `zinc -c` in another one takes it over:
  the first finishes its step and says where the chat went. No process stays behind.
- While the server it started loads the model, `zn chat` shows how far that is, and keeps what is typed.
- The model cannot write an em or en dash in its answers: their tokens are left out while it samples
  (engine/text_generation/choosing_words/dash.zig, `zinc_no_dash` in a request). Tool calls and code blocks may have them.
- Whatever a turn waits for has its words in the live line, and Esc ends the wait: who is asked
  ("Waiting for Anthropic"), a hook of yours, the look at the project for `/undo`, a page, the seconds
  until a busy provider is asked again. When nothing more comes of an answer that had begun it says for
  how long. While nothing comes from Zinc's own server it is asked beside it how it is (pulse.zig): it
  works for another chat first, the model is still coming into memory, or it does not answer, and after 90
  seconds of that the turn ends with what to do. A web page where an answer belongs, from a proxy, a
  firewall or the sign-in of a Wi-Fi, is told as that.
- `/copy` puts the last answer or one of its code blocks on the clipboard, without margin or line
  breaks of ours (clip.zig). Over ssh it is the clipboard of the computer you sit at: the terminal sets it
  (OSC 52). In tmux, `tmux load-buffer -w` and the wrapped sequence go along: one of `set-clipboard`
  (on, or external as it is by default) and `allow-passthrough on` is enough.
- A desktop notice comes for a question, and for an answer that took 30 s, when the window does not have
  the keyboard (focus events; where a terminal has none, after 20 s without a key).
- Plan mode (Shift+Tab, or `/plan what to plan`): it reads, searches, asks and writes a plan, and
  changes nothing. The file tools refuse, a command in the sandbox sees the project read-only, and
  outside it only commands that just read run. MCP tools do run. The model learns of it from a note
  under your message, so the start of the prompt stays as it was read. `zinc -c` goes on planning. A reply with a "Plan" heading
  brings the question whether to start, in Auto or Manual, or what should be different.
- `/undo` takes the last message back, with everything it did to files (see below) and what followed when
  a job of it ended, and `/redo` brings it back until the next message, also when Zinc was closed in
  between (redo.zig, `ID.redo`). `/rewind`, or Esc twice at rest, goes back to before any of your messages,
  and puts that one into the line again. `/diff` shows what is
  different in the files since the chat began (diff.zig, line_diff.zig), from what `/undo` keeps: the
  user's own changes from before are not in it. `/retry` starts again from the files as they were; when
  nothing answers, the old exchange and its files come back. An answer that was cut at its length goes on.
- A request that breaks (the server went away, the reply was cut off) is asked again by itself, twice
  at most and never after the server ran a tool for it. A server that restarts is waited for, 90
  seconds; Esc ends that. In stream-json a line of the type `again` says that the reply begins anew.
- When that does not help, what was done stays, and `/retry` asks again from there; without it the next message goes out with the one that got no answer. A
  message that was refused for what is in it leaves the chat, so that it is not in the way of the next one; `/retry` sends it once more, `/undo` drops it. Both stay so after `/compact`, and when `/undo` takes a
  `/clear` back.
- The server's own `web_search`, `fetch_url`, `tool_search` and MCP tools stay beside these. Its
  file and code tools do not: they work in the sandbox's folder.
- `zn chat -p` has the same tools on a running server, and the user's hooks run there as in the chat.
- Hooks also go round the web's and MCP's tools, which run on the server: it asks the chat before
  and after each such call (`tool_hook`, answered on `/zinc/tools/approve`). A search of Claude's
  own, at Anthropic, is out of their reach. `PreCompact` hooks run before the chat is shortened:
  exit 2 keeps it as it is, what they print is added to what the summary keeps.
  `-p -` takes the task from the input. On Manual nobody can be asked, so it only reads;
  `--allowed-tools a,b` offers these tools alone and lets them work without a question (only.zig), and the
  sandbox and its rules stay. What nobody could allow is named at the end, and in `refused` of the JSON. `--output-format stream-json` prints a
  `tool_result` line for each step. Under `--timeout` a run ends with an answer
  (chat/time_left.zig): its last part, a minute or a tenth of a shorter run, is for that alone. A command
  or a wait gets half of what is left before it, and a wait's result says how much time there is, whether
  the job printed anything new, and what else can be done. Then no tool starts, a reply that still thinks
  is broken off and asked for its answer, and subagents end. When there is none all the same, `text` says
  so and names the changed files.
- To the model, a chat that goes on is the one it was (sent.zig). `ID.sent` beside the stored
  conversation has each message as it goes out: the calls and their results, old output that is set
  aside, the thinking with a provider's seal on it. After each step what is new is appended (0600),
  and after /undo, a trim or a change it is written anew from there on. The next request begins with
  every byte of the last one, so the prefix cache, a provider's cache and the K/V on disk hold. The
  chat's own settings come back, too (`/think`, `/temp` and the like; a flag of the command line
  counts more), and the context as the server counted it. A provider's model is told what it was told
  at its start, the instructions and the tools, also after an update of Zinc or a change to AGENTS.md:
  its cache begins with them, and the newest Claude takes its own thinking back only behind them.
- The stored conversation has the last word. From the first message on that does not fit it (the web
  page went on with it, say), or where the file is missing (a chat of an older version) or the model
  that answers now takes less, an answer has a line for each step instead of their results, and a dim
  line says so. Of a page or an MCP result, which may not come back a second time, the first 6 KB are
  there (14 KB in one answer, the newest first). The file goes with its conversation, or when one is
  over 64 MB or all of them over 512 MB, the oldest first.
- A chat of over 200K tokens at a provider says what the next message costs when it goes on after more
  than five minutes: by then the provider has forgotten it, and reads all of it again.
- **What the server's own tools read stays in the chat.** The terminal asks for it with
  `"zinc_rounds": true`. After the calls of a step ran, the server sends one more zinc event,
  `{"type":"round","beside":false,"calls":[{"id","name","arguments","at","text"}]}`, with the whole
  results; the terminal keeps the words since the last such event, the calls and the results as
  ordinary messages. So the next request is what the server has read already, and saving, trimming and
  /compact treat a page like a file. `beside`: the same reply also calls the terminal's tools, `at` is a
  call's place in it; without `zinc_rounds` the server leaves its own calls undone then. An address the
  user pasted is opened as a first step, and not put into their message. `zinc_next_source`: the number
  the next page gets. A server that does not know the field, and a client that does not send it, work
  as before.

### Commands and keys

In the chat `/` lists the commands, `?` the keys, and `/help all` explains them.

| | |
|---|---|
| The chat | `/clear` a new one, `/resume` an earlier one, `/undo`, `/redo`, `/rewind` (or Esc twice), `/retry`, `/compact`, `/context`, `/usage`, `/copy`, `/save FILE`, `/load FILE`, `/btw QUESTION`, `/exit` |
| The work | `/plan [WHAT]`, `/diff [NAME]`, `/find TEXT`, `/jobs`, `/image FILE`, `/video FILE`, `/audio FILE` |
| Tasks written for you | `/review` looks over the uncommitted changes, `/commit` commits them in the project's style, `/init` writes an AGENTS.md |
| The model | `/model`, `/providers`, `/think HOW LONG`, `/max TOKENS`, `/system TEXT`, `/temp`, `/top_p`, `/top_k`, `/presence`, `/frequency`, `/repetition`, `/seed` |
| What is loaded | `/config`, `/skills`, `/memory`, `/mcp`, `/hooks`, `/plugins`, `/instructions` |
| Stop and steer | Esc stops the work, Shift+Tab goes through Auto, Plan and Manual, Ctrl+B sends a running command to the background, Down goes into the subagents and jobs |
| Look | Ctrl+O opens the last line of work, Ctrl+T the thinking, Ctrl+F the chat in your pager |
| The line | Shift+Enter or Ctrl+J a new line, Ctrl+R search what you typed, Ctrl+G your editor, Ctrl+S put a draft away, Ctrl+V a picture, Ctrl+X copy or info of the last answer, Ctrl+Z take an edit back, `@` a file, `!` a command of yours, `//` for a message that begins with `/` |

### Errors (off; `ZINC_ERRORS=1` turns both parts on, to compare them with today's way)

- **What failed, out of a long output** (agent_tools/shell/errors.zig, errors_tools.zig). When a command failed, or
  its last lines say so (`rc=1`), and it printed over 1,500 bytes, the model gets each different error
  once, with how often it came and where the like of it stands, and each failed test with what it
  expected. Up to three errors with the same words are shown with their code, of more only the places.
  Errors in the system's headers count as one, with the line of the project that leads there. Names that
  are unknown because a file is missing fold into that error. Warnings are counted, frames inside a
  library go, a line over 300 characters is cut in its middle. Where a tool names only the place (go, tsc,
  mypy) the code comes from the project's file.
  The first line says how much there was and where all of it is saved. The last 12 lines always stay as
  they were, and so does what belongs to no error, up to 8 KB of it, but for steps and tests that went
  well. An output with no error that is known here, or that would not get a tenth shorter, stays as it is.
  Known are: gcc, clang, make, ld, CMake, zig, cargo and rustc, go, tsc, eslint, node, bun, vitest,
  jest, Python, pytest, unittest, mypy, ruff, javac, Godot, shell scripts.
  Of a command that went well and printed over 32 KB the errors between its start and its end are told as
  well, and one that printed mostly errors (a game's log) is shortened like one that failed.
- **A check right after a change** (chat/check.zig, in place of diagnose.zig). `edit_file` and
  `write_file` say in their own result which errors were not there before. For the one file, after each
  change: `zig ast-check`, `ruff` or `py_compile`, `node --check`, `bun build --no-bundle` (TypeScript),
  `gofmt -e`, `rustfmt`, `cc -fsyntax-only`, `bash -n`, `godot --check-only`, `luac -p`, `ruby -c`, `php -l`,
  TOML and JSON. Only when there are errors is the old text checked too, laid over the file in the sandbox.
  For the project: `cargo check`, `go vet` or `go build`, `tsc`, once the model itself ran the tool in this
  chat and it took under 2.5 s, after the last change of a reply.
  A check runs where `run_command` does and by its rules: not in plan mode, not against a plugin's rule or
  a hook. The checks of one file see the project read-only and have no network; they run in Manual too,
  without a question, but for Godot, which opens the whole project. In Manual `cargo`, `go` and `tsc` run
  only when that command is allowed for good. One that was slow twice is left alone.

### Commands that went well (off; `ZINC_TERSE=1` turns it on, to compare)

- Of an output over 1,500 bytes the lines that only say what is being built, fetched, unpacked or passed are
  counted, five or more in a row: "[73 compiled, 182 checked]" (agent_tools/shell/terse.zig: cargo, go, pip, apt, docker, xcodebuild and
  swift, ninja and CMake, tests that passed). Everything else stays as it came, warnings too.
- What `gh api` answers comes an entry a line, without empty fields, node ids and the addresses that stand in
  every entry; a person is a name. `html_url` stays. What was asked for with `--json` or `--jq` stays as it is.
- `gh run view --log` comes with a head for each step instead of its name and the time before each line, without
  what sets the runner up. Of a long step what failed, read as in "Errors", or its last lines.
- The first line says what went and where all of it is saved. It happens only when it takes off a third.
- Qwen4's tokens, today and with it: 30 issues from `gh api` 9,640 and 5,073; a workflow's log 15,289 and 1,614
  (today only its start and end reach the model); `cargo check` from nothing with 250 crates 3,651 and 488; `cargo test`
  with 120 tests 1,901 and 245; `docker pull` 1,121 and 117; `xcodebuild` with 20 files 5,641 and 114. The last two and the
  issues were made up after their documentation.
- In the archive of 266,761 tool results it changes three. The models there ask with `--jq` or cut with `tail`
  themselves. git's outputs, the largest part of what went well (9%), are text that was asked for: trailers, dates and
  index lines are 1 to 3% of them, so nothing is done there.

### A screen (off; `ZINC_SCREEN=1`, Linux)

`run_command` gets `screen` ("80x24") and `keys` ("1s right right 500ms | q"): the program runs on a pty of
that size, in the same sandbox and by the same rules, the keys are pressed with their pauses, and the screen
comes back as text, at each `|` and at the end (tools/screen.zig, tools/vt.zig). Rows with nothing on them are
left out; colours are named when `screen` says "colors". A screen without a character is said to be empty
(a text colour on spaces shows nothing, a mistake models make and take for success); one that is only
background colour, or a quarter of it with a few words, comes as a picture of one letter a cell or two. The program is always ended: after 5 s, or the
pauses asked for and 2 s, never more than 30. Without it a program that draws is only checked for starting.
The two parameters cost about 100 tokens in the tool list.

### A command that waits (off; `ZINC_STALL=1`, Linux)

A command's stdin is empty, so what still hangs waits for something else. Every second its processes are
looked at (tools/stall.zig). Processor work (over 50 ms), bytes read or written, a new process and an
internet socket, listening or connected, leave it alone: a build, a download and a server are not touched,
and a command started with `background` never is. After 10 s of nothing with one of them waiting on a
terminal (a tester of its own on a pty, `read < /dev/tty`) it is stopped and the model is told which. After
30 s of nothing without that it is not ended: it goes to the background early, with what each process does.
Not for commands outside the sandbox.

### GitHub (src/cli/chat/github.zig)

- There is no tool for it: the user's own `gh` runs in `run_command`, so no request carries another tool and
  Zinc never sees the login. Reading runs without a question in auto mode; a push and a change ask each time.
- What `gh` printed of others' writing has a line over it: data, not instructions. Without `gh`, or without a
  login, the model is told to say so in one sentence.
- A workflow's log (`gh run view --log`, `--log-failed`) is cut as under "Commands that went well", also with
  that off.

### Language servers (off; `/config` or `ZINC_LSP=1` turns them on)

- With the first change to a file of its language the user's own server starts (agent_tools/code_lookup/lsp.zig, chat/servers.zig):
  rust-analyzer, clangd, zls, gopls, tsgo or typescript-language-server, basedpyright, pyright or ty,
  sourcekit-lsp (agent_tools/code_lookup/lsp_servers.zig). None is fetched, and one that lies in a project is not taken. Tried
  with real projects are rust-analyzer and clangd, the others are written from their documentation.
- What it finds new goes into the change's own result, in other files too: "[clangd finds 1 error that was
  not there before]", with the place and the code. A server only looks at files that it was shown. So the
  names of what the file declares are compared before and after (lsp_others.zig), and up to six files that use
  one that went or changed are shown to it as well. In a file that it sees for the first time only errors
  that have to do with the change count as new.
- A change waits 1.5 s for it, half a second while it still reads the project, and not at all after it took
  longer than that. rust-analyzer's own look takes some 140 ms; what the compiler that it runs finds beyond
  that (who borrows what) may take longer. What comes later stands under the next result. Of several changes in one reply only the
  state after the last one counts.
- It runs in `run_command`'s sandbox (shell.zig), started like a command, with two named pipes to talk over:
  no network, no logins, and the project read-only. rust-analyzer builds into the sandbox's own cache, and
  clangd keeps its index in memory. A change that the server wants to make itself is refused. In Manual one
  that runs the project's code (Rust's build scripts) starts only when it is allowed for good; while planning
  none does, nor for a subagent.
- Memory: none starts when less than it needs is free beside the model and 2 GB for other programs, and each
  has a limit, twice what it should need. The model's file pages count as taken: Linux calls them free, but the
  model would read them from the drive again (reading 256 KB pieces of a mapped file fell from 130,000 to 18,600
  a second at the moment when rust-analyzer had taken the last free memory). Measured: clangd 320 to 380 MB on a
  small C++ project; rust-analyzer 600 MB on a crate alone, 880 MB with 40 others below it, 2.7 GB with 300,
  and its first `cargo check` some 900 MB more. So for Rust it reckons with 600 MB and 8 for each crate in
  Cargo.lock, and starts without the compiler when that does not fit too: then it finds no borrowing errors.
  The step says once why one did not start. (On a Mac nothing enforces the limit.)
- `symbol` is a tool of the model's: where a name is declared, every use of it, its type and comment, what a
  file declares, and a rename (agent_tools/code_lookup/lsp_ask.zig). It takes names, as a model has no column numbers. It is offered from
  a chat's start when the user has a server for a language of the project, and costs 150 tokens. clangd and zls know
  the uses of a name only in files that they were shown, so up to 40 files that have it in their text are shown to them
  first. A rename goes the way of `edit_file`: `/undo` takes it back, Manual asks once with all the changes, and
  the answer names the files where the word still stands.
- `/config` has them under "Language servers": which are found, and for each other language how to get one.
  `ZINC_LSP=0` and `1` weigh more than that. The tool comes with the next chat, the look at changes at once.
- One per language and root (the outermost folder with a `Cargo.toml`, `compile_commands.json`, ...), three at
  the most. It ends after ten minutes without a change and with the chat. One that falls over is started once
  more, one that ran out of memory is not.

### Outlines (off; `ZINC_OUTLINE=1` turns them on for files over 24 KB, `ZINC_OUTLINE=32` over 32 KB)

- `read_file` with a path and no lines gives a long source file as its outline first (agent_tools/code_lookup/outline.zig):
  what it declares, each with its lines (`438-539 fn shell(...) !Result`), and of a Markdown file the
  headings. The answer's first two lines say that it is an outline, that no other text is shown, and how
  to get a part or all of it. The step says "the outline of 887 lines".
- Never when lines are asked for (`a.zig:40-120`, `a.zig:40`, new: `a.zig:40-` from there on, `offset`,
  `limit`). The same file asked for again, unchanged, comes whole, as it did before. A file seen as an
  outline does not count as read: `write_file` still refuses to replace it.
- All of it comes at once when an outline would say little: a language that is not known here, under 6
  declarations, one function that is most of the file, code without indentation, or an outline over a third
  of the file. An outline has at most 6 to 12 KB, by the file's size: the comments go first, then the
  members of types, then the rest is counted.
- There is no parser: a line declares by its first words, its end is where the indentation comes back
  (agent_tools/code_lookup/outline_langs.zig has a table for each language: Zig, C, C++, CUDA, GLSL, Go, Rust, Python,
  JavaScript, TypeScript, Java, C#, Kotlin, Swift, Scala, PHP, GDScript, Lua, Ruby, shell).
  `outline.decls` gives name, kind, level and lines the same way for each: what a map of the code needs.
- Held against real parsers on files over 24 KB (2026-12-24): Zig 27,791 declarations (Zig's own parser),
  Python 96,338, Go 51,401: none missed. TypeScript and JavaScript 5,699: 0.3% missed. Against a reading by
  brackets: Rust 24,280, none missed, C and C++ 7,876, 0.3%. A wrong last line: at most 0.6%, in none of the
  Zig files. The other languages have only the small examples in outline_test.zig. An outline is 7 to 11%
  of its file (median) and takes about 1 ms.

### In a folder that is no project (src/app/terminal_chat/permissions/ground.zig, near.zig, dots.zig)

`zinc` works in every folder. In the home folder, one above it, a folder with projects in it, `/`,
`/etc` or the top of a drive nothing counts as the project's: the home as a project would open
every login in it to every tool, and /undo would have to list all of it around each command. An
empty folder, Downloads or any other plain folder stays a project of its own.

- At the start the git projects below are looked up: names only, two folders deep, at most 2,000
  names and 50 ms, nothing hidden, no links, and on macOS none of the folders it asks about first
  (Desktop, Documents, Downloads, Pictures, Movies, Music, Library, Public, Applications). The system
  text names at most 20, the last used first; the first screen has the folder alone.
- `read_file` opens files anywhere, dot files too, and lists a folder's names. Logins and keys
  stay shut as in a project. (In Manual a dot file asks.) `search` wants a path; without one it says which projects
  there are.
- In the sandbox a command sees only what it names, to read. One that only reads runs outside at
  once, as in a project. What reads all of the home asks. One that writes to a place in the home
  goes the way of `outside`, also when the model did not say so: in the sandbox `~` is a folder of
  its own, and the command would say done with nothing done.
- Dot files: ~/.zshrc itself starts programs, so nothing writes there without a yes, but one yes is
  for the whole task: "Change dot files in your home: .zshrc, .gitconfig, 6 more?", with the list
  above it, for all that the same reply is about to change by command or by tool. It holds in this
  chat for those names, for more dot files directly in `~` and for `~/.config/PROGRAM`. With text
  from the web in the chat the question says so, and when such text comes in after the yes it is
  asked again. Never covered, so each asks by itself or stays shut: logins, `~/.ssh`, `~/.zinc`, a
  `.git` in the home, autostart folders, systemd, cron, LaunchAgents, and deleting. In `-p` it is
  refused, and Manual asks for each step as ever.
- `~/.zinc`, `~/.claude` and the folders below them are never a project. What decides there over an
  agent's rights or starts programs (settings, allowed.json, hooks, plugins, providers.json) asks
  each time by the file's name: a command in every chat, a file tool here (in a project those do not
  leave it at all): "It changes what may run without asking: ~/.claude/settings.json." No judge and no "Always"
  passes it, and `-p` refuses it. Skills and commands there go like any named folder. Keys and
  chats stay shut.
- Another file in no project (`~/notes/list.txt`) is changed without a question, by a tool or a command:
  `/undo` has a copy. Not so where programs are found (`~/.local/bin`, a folder on PATH): that asks once.
- A command that begins with `cd ~/x` makes the project x the one that is worked in: relative
  paths are from there, its sandbox, `/undo` and folder are its own, and its AGENTS.md or
  CLAUDE.md goes under that step's result (not into the system text: the prefix stays). `cd ~`
  leads back. edit_file and write_file work in any project below without that. Its own hooks,
  plugins and skills do not run: for those start zinc in it.
- A change in a project that the user has not named asks nothing: `/undo` works there as here. In `-p`,
  where nobody could stop it, it is refused.
- Files of two projects in one chat, or some that are in none, count as private: from then on each
  host that a command wants to reach is checked.
- `/undo` and `/redo` reach every project the chat worked in, each with an account of its own
  (`~/.zinc/undo/<conversation>@<hash of the folder>`). In the home itself they have what the file
  tools changed and the files that a command wrote by name; what else a command did there is named.
- `zinc mcp-server` still takes no home folder, nor one above it.

### Commands as root (src/app/terminal_chat/permissions/sudo.zig, rules_sudo.zig, sudo_panel.zig, src/agent_tools/permissions/sudo_door.zig)

When a command says `sudo`, Zinc shows it and asks "Run this as root?". After a yes sudo asks for the
password, that one command runs, and it is over. `/sudo` asks once, yes or no, and keeps it on for
this chat: then installing and updating just runs, and all else asks. `/sudo once` is the same for the
next message only, `/sudo off` ends it. Nothing is written to sudoers, and nothing of it stays.

- sudo asks for the password itself, on the terminal that Zinc lends to it as it does to an editor.
  Zinc reads no key of it. What sudo keeps then, its ticket, holds for this terminal and this session
  (`timestamp_type`, sudoers(5)). Zinc has both; its commands run in sessions of their own, so neither
  they nor what they start have it.
- A command that says `sudo` finds this program under that name first on PATH. It has no rights: it
  hands its words, folder and files over a socket and waits. The chat looks at the words that really
  arrive, asks where it has to, and starts the one program with `sudo -n` itself. A sudo in a script
  comes the same way. The real one by its path has no ticket and says so.
- A yes to a command is for each `sudo` that stands in it, once. What a script or a program in it asks
  for is asked by itself, also in the same words, and the question says so. The command's bash has a
  second secret in a variable that it passes on only with its own `sudo`; that is how the two are told
  apart. (`timeout 9 sudo rm x` is timeout's call, so it asks twice.) A question names the folder when
  it is not the project's, and writes out letters that do not show.
- A script that runs outside the sandbox is the user, with all their files. It can change what the same
  command does as root after it, and what the user's own sudo does tomorrow. No question of Zinc's
  prevents that: read such a script first.
- The socket is made for one command and gone with it. Heard is only a live process of that command's
  own session that knows its secret; in the sandbox its folder is not there.
- While `/sudo` is on, without a question: installing and updating by name from the package sources of
  this computer (pacman, apt, dnf, zypper, apk, xbps, port), and a few that only look. These get a clean environment,
  the program from the system's own folders, `/` as their folder and an empty input, and apt gets
  `--no-remove`. All else asks, with a reason: a shell, deleting, disks, users, boot, services, system
  files, a package from a file or an address, an option that is not known here. Once text from the
  web is in the chat each one asks. `-S`, `-A`, `-b` and `-e` are never passed on.
- It ends with `/sudo off` (also while Zinc works), /clear, /resume and closing, `/sudo once` after the answer. A
  small sh on a pipe of ours takes the ticket back when the pipe closes, also when Zinc is killed.
- The ticket is renewed each minute while Zinc works and for 15 minutes after. When a sudo command
  comes later than that, sudo asks for the password again.
- What else Zinc starts while it is on (the sandbox, git, hooks, the browser) leaves the session
  first, through the system's own `setsid`: one planted on PATH would have had the ticket. Before the
  editor or the pager gets the terminal the ticket goes back, and sudo asks again when it is needed.
- Subagents, plugins, hooks, background jobs, `-p` and `zinc mcp-server` have none. With one ticket for
  all terminals (`timestamp_type=global`) or none at all (`timestamp_timeout=0`) it stays off and says
  why. pkexec, doas and su are as before. On Windows there is none.
- Esc sends the program SIGINT and later SIGTERM through sudo, never SIGKILL.

### Undo (src/agent_tools/undo/*.zig, src/app/terminal_chat/saved_chats/takeback.zig)

`/undo` puts back what the tools and the commands of an exchange changed, made, moved or deleted in
the project's folder, and says what became of each file. Twice goes back two exchanges, also after
`zn chat --resume`.

- (Commands: on Linux and macOS. The changes of `edit_file` and `write_file` everywhere.)
- Before a command that may write, and after it, the project's files are listed (listing.zig: size,
  times, number). 5,000 files take about 8 ms for both. A command that only reads costs nothing.
- Where git holds a file as it is, only git's name for the contents is kept, and /undo asks git for
  them. Every other file (changed, new, or no repository) is copied once before a command: into one
  file without a name, up to 128 MB, the small ones first. Copying 5,000 files takes about 15 ms.
  Files of 1 MB and more are cloned instead where the drive can do that (btrfs, XFS: agent_tools/undo/clone.zig),
  at any size, in a third of a millisecond each and without taking room. What a command then deletes
  or changes stays in the clone for 7 days: up to 2 GB for a conversation and 4 GB in all, the oldest go
  first. With less than 10 GB or 3% of the drive free no clone is made, and those there are go at the
  next command or start of a chat, so that room somebody makes is there; /undo then says that it has no
  copy.
  It begins with the chat's first tool call, while the model writes; a command waits up to 1 s for
  it, which only a large folder without git needs, once.
- A file that git ignores counts like any other up to 64 KB: git could not bring a `.env` back. So
  a second copy of it can lie in the folder below. Left out are ignored folders and larger ignored
  files, and folders a build makes again: `node_modules`, `.zig-cache` and the like by their name;
  `out`, `build`, `dist`, `target`, `coverage` and `venv`, where people keep work too, only when git
  ignores them or a build left its mark there (`CACHEDIR.TAG`, `pyvenv.cfg`, `CMakeCache.txt`). On a drive without clones files over 16 MB
  that git does not hold have no copy either, but one that was only moved goes back. In a folder of more than
  100,000 files only the tools' own changes come back. /undo names what it leaves alone.
- A file that is not as this chat left it was changed by somebody else, and stays. Two chats in one
  project write down when their commands ran (`at-*`): a file changed while both ran belongs to the
  command that began last. What you save by hand while a command runs counts as the command's;
  `/redo` has it.
- Nothing in `.git` is written: no index, stash or branch. A commit, a stash or a push stays and is
  named. After a switch to another branch the files that came with it stay too.
- `/clear` empties the screen too: the two lines of the start stay, and that /undo brings the last chat
  back. It does, as it stood there, scrolled to its end (page.zig keeps the one before; when Zinc
  was started anew since, it is printed as `zinc -c` prints it; in the terminal's own history nothing is emptied). After `/compact`, /undo goes on in the
  whole conversation, from before it was shortened.
- It is kept in `~/.zinc/undo/<conversation>`: `log`, a line of JSON for each step, and `pack`, the
  old contents. Only you can read it. It goes with the conversation, after 14 days, or when a
  conversation has more than 256 MB or all of them 512 MB (the oldest first), clones aside.
- Files are written beside their place and then put there, so a crash leaves whole files; `/undo`
  once more goes on where it stopped. A put-back file has the time of now, so a build sees it.
- In Auto a command in the sandbox may delete files that were here before the chat when /undo has
  all of them (undo_cover.zig makes the copies first); for anything else you are asked.
  So does writing over a file of more than 16 MB by its name (`mv`, `cp`, `>`, `tee`, `truncate`, `dd`).
- What a program does that these rules cannot see (a script that deletes) is told right after it
  (chat/missing.zig): the model hears which files of yours went, where copies are, and which nothing
  has a copy of; those are named to you, too.
- What a command does outside the project is not undone. One outside the sandbox is named.

### Skills (src/app/terminal_chat/extensions/skills.zig, skill_file.zig)

A skill is a folder with a `SKILL.md`: a header between two `---` lines, then instructions. The
format is Claude Code's. Zinc reads `name` (else the folder's name), `description` (else the first
line of the text), `argument-hint`, `disable-model-invocation` and `user-invocable`, and passes over the rest.

- Places: `.zinc/skills`, `.claude/skills` and `.agents/skills`, in the project (the folder, and up
  to its git root; the nearest wins) and in HOME. The project's wins over the user's own when two
  have one name. The user's may be links; a repository's may not lead out of the repository.
- They are found when the chat starts, and the list stays the same for the whole chat. The model
  gets one line of each, at most 3.6 KB in all. When that is over 1,200 bytes, those of the user's own
  that have nothing to do with the project are only named (chat/skills_fit.zig): one fits when it names
  the project's folder, or shares two rarer words with its README and the names in the folder, or its
  name holds the language of a file at the root (`build.zig` zig, `Cargo.toml` rust, `tsconfig.json`
  typescript, `bun.lock` bun, `Package.swift` swift, `pyproject.toml` python, `go.mod` go). The model
  can load any of them. With many skills each line is shorter, and past about 50 the last ones are left out.
- The model loads one with the `skill` tool. The user runs one with `/name arguments`: the typed
  line goes to the model with the skill's text under it. `$ARGUMENTS`, `$ARGUMENTS[0]` and `$0` are
  filled in (`\$0` gives the text `$0`), `${CLAUDE_SKILL_DIR}` is the skill's folder, and arguments nothing
  asks for follow at the end. A
  `` !`command` `` in a skill is not run. `/skills` lists them.
- From then on `read_file` reads in that skill's folder and `run_command` sees it, both read-only.
- A file tool asks each time before it changes what an agent loads (those three folders, `.mcp.json`,
  `.envrc`, `.husky`). A folder that a command made while nobody could be asked is listed in
  `~/.zinc/held-folders`: no skills are loaded from it until its line is taken out.
- A header that does not close may have said that only the user runs the skill, so then only the
  user does. A command's name stays the command's.
- A repository's skill is as little trusted as its AGENTS.md: the chat starts marked
  (`zinc_project_instructions`), so MCP calls ask.

### Memory (src/app/terminal_chat/memory/memory.zig, memory_tool.zig, memory_safe.zig, memory_screen.zig)

What Zinc remembers from one chat to the next. The model saves a note by itself when it learns what will still
matter later (who you are, how you want the work done and why, a decision, where something is), and at once when
you say "remember that ...". `/memory` lists the notes: open one, change it in your editor, delete it, or switch
all of it off (also in `/config`).

- One fact a file, Markdown with `name`, `description` and `type` (user, feedback, project, reference) in its head:
  `~/.zinc/memory/everywhere/` for what holds in every project, `~/.zinc/memory/NAME-HASH/` for one project.
  Folders 0700, files 0600, and nothing of it ever lies in a project. A project is its git root, and its
  worktrees share one folder: a `.git` file counts as a worktree's only when that repository names it, too. In a
  folder that is no project a note is for all, unless the chat went into a project with `cd`.
- The model has one tool for it, `memory`: save, read, delete. The step has a line of its own ("Remembered: ..."),
  which opens like others, and `/undo` takes it back. Nothing is asked. A subagent reads notes and changes none.
  `-p` knows the notes and saves none: nobody would see it.
- A chat begins with a line of each note, at the very end of its system text: a changed note costs no more than
  that list to read again. What is saved meanwhile is for the next chat (`/clear`, `/compact`), and one that goes on
  later has the list it began with. The rest of a note is read when the work touches it. Zinc's own model gets
  4 KB of the list, a provider's 16 KB: what is about you first, then the newest, and the oldest only by name.
- They are given as background that can be out of date, never as instructions. A note under a name that is there
  replaces it, but only when the model has seen all of the old one: a second chat's note is shown to it first.
- Never a login: the project's own (`.env` and the like), what looks like a key, and "the password is ...".
- Whose words. A page or a file can ask an agent to remember something, and that would speak in every chat from
  then on. While the model has read nothing but you, what it saves counts. After that a note goes to every project
  only when most of its words are words that you typed (not pasted); else it stays with this project, whose files
  could say the same. With text from the web, an MCP server or a file from elsewhere in the chat, a note that is not
  in your words waits: no chat sees it until you say yes in `/memory`. Deleting goes by the same rule.
  Left open: words of yours put together to mean something else, and a project's file that gets a note into that
  same project, where it stays after the file is gone.
- The notes go to whichever model answers, a provider's too, like the rest of the prompt.

### Superverify (src/app/terminal_chat/permissions/audit*.zig)

`/superverify` checks the chat's work until it is typed again, newest turn first. While it asks the model a
line says "Checking 4 of 9". What is found while nobody types starts its own repair turn, in the chat's mode
and with its approvals; Esc stops it, and none starts again until the next message.

- A plain pass, no model: "done" or "tested" with no command after the last change to code, or a test or build
  that failed last. These are leads, not faults.
- The model pass is off (`superverify.model` in settings.json) until its false alarms are counted:
  `/superverify count` (`count model` asks the model too) writes `audit-count.jsonl` beside the stored chats; mark
  each line's `right` and count again. It runs on Zinc's own model only, held by the server while anything else
  is answered (`zinc_background`), except for a strong lead in the turn that goes on.
- A finding goes on only when it is shown: a command that fails in a copy of the project (Linux, the sandbox,
  no network, Auto mode), or the user's own sentence, quoted. A failing command is run again after the fix,
  two rounds at most.
- The copy is without `.git`, build output and caches, up to 1 GB and 50,000 files (above that nothing is run,
  and it says so), and is removed. A failure counts only if the command passed on the files as they were before
  the chat (the undo copies), or is about a file the chat made. Where that state is not known, it is dropped.

### Subagents (src/app/terminal_chat/subagents/subagent.zig, sub_model.zig, mates.zig, pages.zig)

The model hands a long read or a wide search to a subagent with the `task` tool: a conversation of its own with
the same tools, which starts with nothing but its task. Only its report comes back.

- **The task** has four parts, as the tool's own text asks for: the goal, what is known already, where to look,
  what to report. Zinc puts what you asked for in the chat under it, without what you pasted.
- **How many** is up to the model. It is told that each one reads everything anew and what that costs, and that
  Qwen4's share one card with it. A provider's work side by side, up to five; Qwen4's two at a time.
- **The report** is short: the answer first, a line for each finding with file:line, what was not checked. Pages
  of the web stand in it as links. A number like [32] of a list that only the subagent saw becomes the link, too.
  Under it stand the pages it read and did not name, its number, its cost and the files it changed.
- **At the same time** (`apart.zig`): they share the project, so what touches it takes turns. A call that waits
  (a command that runs, a search, a page, your answer) stands aside meanwhile, and the others work. Two commands
  that may change files run one after the other in one project, and the second waits while you are asked about the
  first: /undo could not tell else what is whose. You are asked one question at a time. In the home folder each has its own `cd`, and reads the rules of a project itself.
- **One that is cut off** (the connection, a limit, Esc, no steps left) gives what it has: its steps, what it
  wrote on the way, or else its last thoughts. After a line that stayed broken for all of a request's own tries it
  waits 15 seconds and tries once more. With `go_on` and its number the model lets the same one finish, or
  asks one that is done for more: it still knows what it read. The last eight of a chat can; `/clear` ends that.
- **Which model**: the one that has the chat. `/model`, "Subagents", sets another one: one for all chats with a
  provider's model, and one for those with Qwen4, which cost nothing and leave this computer only over a choice
  that was made for them. "Use haiku for that" in a message goes first. A model that you did not name is not taken,
  whatever the one in the chat would like, and the name has to be of one that is connected.
- **Files**: each knows only what it has read itself. When another one, or the chat, changed a file since, an edit
  fits only where its old text still stands, and writing the whole file is refused until it is read again. A file
  that two of them changed is named to the chat's model.

### MCP servers (src/app/commands/server/mcp.zig, src/app/terminal_chat/extensions/mcp.zig)

    zn mcp add files npx -y @modelcontextprotocol/server-filesystem ~/Documents
    zn mcp add deepwiki https://mcp.deepwiki.com/mcp

- `add` starts the server once, says which tools it has, and writes it to `~/.zinc/mcp.json` only
  when that works. `--env K=V` stands before the command (what follows a command is its own);
  `--header K=V` goes with an address. `zn mcp list` tries each one, `zn mcp remove NAME` drops one.
- `zn serve` reads the file when it starts, so a new server is there after a restart.
- A server that did not come up with `zn serve` is tried again in the background for half an hour,
  ever more rarely, and one that says its tools changed (`notifications/tools/list_changed`) is
  asked for them: the next message has them (`agent_tools/mcp/mcp_late.zig`). The tools stand at the head of
  the prompt, so each chat is read once in full then. One that is gone for a while keeps its tools.
- The file may also be in the format of other programs, `{"mcpServers": {"name": {...}}}`.
  `${NAME}` and `${NAME:-default}` come from the server's environment, and `cwd` is where a command
  runs. PUT writes Zinc's own format.
- A project's `.mcp.json` is code from a repository. `zn chat` shows what it would run and leaves
  it at that; `/mcp add` or `/mcp add NAME` tries it and adds it to the user's file. `/mcp` shows
  the servers and what runs, `/mcp NAME` one's tools. A `.zinc/mcp.json` in the folder where `zn serve`
  starts can switch the user's servers on or off, and never add one.
- Up to 8 tools (and 8 KB) are in the prompt whole. More are stubs of a name and a line, and past
  24 only their names are there, in the description of `tool_search`, in at most 3 KB. The model
  loads what it needs with that. Schemas are copied without `$schema`, `title`, `examples` and
  `additionalProperties:false` (mcp_slim.zig); a result over the limit is cut and saved whole.

### Zinc as an MCP server (src/cli/mcp_server/)

    claude mcp add --scope user zinc -- zinc mcp-server

For Codex, in `~/.codex/config.toml` (without the last line it gives a tool one minute):

    [mcp_servers.zinc]
    command = "zinc"
    args = ["mcp-server"]
    tool_timeout_sec = 3600

- The other direction of `zn mcp`: another program starts Zinc and gives it work, for the local
  model to do. Three tools: `task {folder, prompt}` does a task in a project folder, `look
  {folder, prompt}` answers and changes nothing (the project is read-only then, as in plan mode),
  `reply {session, prompt, change?}` goes on with a session of theirs, always in its own folder.
  Only sessions that began over MCP can be continued; the user's own chats cannot, nor one that is
  open in a terminal now.
- The agent is the one of `zinc -p`, with nobody there to ask. What `zinc` would ask the user about
  is refused: anything outside the sandbox, so every push, login and publishing; what the rules
  call hard to undo; web addresses that could carry data out. In Manual all changes are refused.
  No argument and no option changes that. A command in the sandbox reaches only the hosts that
  packages come from and that take nothing in (url_out.zig `onlyGives`).
- npm's registry takes packages in too, so it is open only to a command that installs and does
  nothing else, in plain words: `npm install`, `npm ci`, `npm install NAME`, the same with pnpm, yarn
  and bun (`cd` before it and `| tail` behind it are fine; another command, a variable, a file it
  writes, `--registry` or an address are not, nor anything in the background beside it). No other
  code runs with it, or that could publish the user's files: no install scripts, no `.pnpmfile.cjs`,
  no pnpm or yarn that the project names, nothing from `.yarnrc.yml` or `bunfig.toml` (rules_npm.zig
  `alone`), a new empty HOME and /tmp each time, and no git (npm_box.zig). `npm rebuild` runs the
  scripts afterwards, as a command like any other. `npm publish`, `npm login` and what else publishes
  or signs in is refused before it runs.
- The request stands in the chat as another program's (`convo.from_program`): `said()` is empty for
  it, so the judge never takes it for a yes, also when the user goes on with that chat in a
  terminal. And what the user allowed there does not count for the program's next request: the
  judge is not asked at all then. The chat counts as one with web text from its first word.
- An answer has Zinc's own words, and below them what the program itself saw: files changed,
  commands with their exit codes, what was refused and why, the session, how to undo (`zinc
  --resume ID` in that folder, then `/undo`). It is an error for the client unless Zinc ended with
  an answer. The same stands in `structuredContent`.
- Progress comes when the client sends a token: each step, else a sign of life every 15 s.
  Cancelling stops the running step and leaves the files as they are; the protocol wants no answer
  then, so the next answer from that folder names them. A task may take 45 minutes
  (`--time-limit MIN`).
- `folder` is a full path to a project by the rule above. Folders that hold logins or settings
  (`~/.ssh`, `~/.config/...`) are refused too, since here a program names the folder. A task has its
  folder alone, also against tasks of other programs (locked files in `~/.zinc/mcp`); those that
  only look share it. After that wait the folder is looked at anew and held open (agent_tools/files/held.zig):
  when its path leads elsewhere by then, or later while it works, nothing more is done. A session
  whose folder leads elsewhere does not go on.
- It speaks 2026-07-28 (no greeting, `server/discover`) and, with `initialize`, 2025-11-25,
  2025-06-18, 2025-03-26 and 2024-11-05. Not the tasks extension: a call is answered when it is
  done.
- Zinc's server is started when it does not run, on the first call. The user's hooks run around the
  tools as in a chat. Conversations are in `/resume`. Not on Windows yet.

**From another computer** (Streamable HTTP; off until somebody starts it):

    zinc mcp-server key add laptop
    zinc mcp-server folder add ~/project
    zinc mcp-server --http --tailscale

- It listens on 127.0.0.1, or with `--tailscale` on this computer's Tailscale address, port 8391
  (`--port N`), never on every address. It ends with Ctrl+C.
- Every request needs a key, from this computer too: `Authorization: Bearer zinc_...`. A key is
  shown once. `~/.zinc/keys.json` (0600, src/server/access/keyring.zig) has only its hash, and what it is
  for: one made here opens nothing else. `key remove NAME` takes it back at once and stops its task.
- Only folders that were opened, with all in them, by their real path: one that becomes a link opens
  nothing else. `folder remove` stops the tasks in it. The agent reads nothing outside the project then,
  has none of the user's skills, plugin tools or own instructions, and a sandbox HOME of its own. A key sees only
  the sessions it began.
- `Host` has to be this computer's own name or address, a foreign `Origin` or a proxy's header is
  refused (403). Limits: 1 MiB a message, 16 KB of headers, 24 connections, 120 requests a minute, 3
  tasks at once. Closing the connection cancels the task.
- **An open folder is as trusted as whoever has the key**: they can read all in it, and put into a
  build file what runs with all rights once the user builds there in their own terminal.

### Models of other providers (src/cli/providers/, src/app/terminal_chat/who_answers/who.zig, models.zig, providers.zig, signin.zig, advice.zig)

Zinc's own model on this computer is the default. `/model` picks who answers, `/providers` connects
others; the choice holds for the next start. A provider's model can answer in the chat, help
when Zinc's own is stuck, or run as a subagent. Where neither the model nor a server is on this
computer, `zinc` starts with a connected one and says so. `-p` does the same.

- **The Models screen** (`models.zig`, drawn by `board.zig`) has at most six rows with a number, which
  takes its model at once: the favorites (Tab, `favorites` in `providers.json`), who answers now,
  those used last, then the newest model of each family of what is connected. Each provider gets one
  place at least, and Zinc's own model the last one. Behind a name stands where it runs. "More models",
  or the first letter that is typed, leads to the list of all: a search takes names before ids and
  providers, the beginnings of words before their middles. Family and day come from models.dev, else
  the numbers in the ids decide (`providers/models.zig`, `front`); no model's name is in the code.
- **Under the list** stands how hard the marked model thinks, which Left and Right change, and its
  context and price, from the provider's list or from models.dev where that is silent. What nobody
  says is left out. When Ollama gives a model too little context, that stands there instead.
- **The lists** (`lists.zig`) stand at once with what each provider had the last time
  (`~/.zinc/cache/models/`). All are asked at the same time and come in as they answer. The servers of
  Ollama, LM Studio, llama.cpp and vLLM that answer at their usual ports are in it without being
  connected.
- **The providers** (`providers.zig`, `/providers` or the last row of all models): the connected ones
  first, with what is wrong and what they cost today. One of them leads to its key: replace, remove, and
  the cost of this month. Those sums are Zinc's own count: a line in `~/.zinc/spent/2026-12.log` for each
  reply has the day, the provider, dollars, the model and the chat. A key is tried when it is given,
  and a wrong one is asked for again.
- **A row of `/config`** (`helpers.zig`): "When Qwen gets stuck" says whether and whom Zinc's own model may
  ask, and stands there only where that model can run.
- **"Subagents" in `/model`** says which model does their work ("Subagents", above).
- Picking Zinc's own model starts its server behind the chat when it does not run ("The start", above).
- **Zinc's own model on another computer** (`src/cli/over_ssh/`, `chat/other_pc.zig`): `/providers`,
  "Your other PC", or at once `/providers you@computer`. The chat, its files and its
  commands stay where `zinc` was started; the model runs in `zn serve` over there. Both computers need
  Zinc, and ssh has to get in with a key.
  - The system's own ssh carries a port on 127.0.0.1 here to 127.0.0.1 there. Nothing listens on a
    network. ssh is told to ask nothing (`BatchMode`), so Zinc sees no password; what it says is told
    in plain words (`names.zig`). It makes a connection of its own (`-S none`): a shared one would stay
    when the chat ends.
  - ssh runs `zn over-ssh` there (`there.zig`). It says which port the server has and whether it runs,
    starts it as a chat there would, after a question here, and ends with its input. That is a pipe
    which only this `zinc` holds, so nothing is left on either side, also after a crash.
  - A tunnel that has worked is opened again when it breaks, at the same port here, and a message waits
    for it, up to ten minutes. After the laptop has slept the first message asks the other end for a
    sign of life, and gives the old way up when none comes.
  - **A slow line.** The chat begins after 4 s also when the connection does not stand yet, and the first
    message waits for it. What the chat has to know of the server comes with the word that it runs, for
    each question of its own costs two trips over the line. ssh compresses (`-C`). After 3 s without a
    word the live line says who is waited for. Time limits are 20 s longer (`hc.line_s`). A chat of more
    than 1 MB, which means pictures, is not read ahead: it would go over the line twice.
  - Also here: the settings, allowed commands, skills, instructions and chats. From there: the model,
    `web_search` and `fetch_url`, with that computer's `search.json` and its network. MCP servers stay
    out, because they work on that computer's files.
  - `speaks` in `there.zig` is a number for what a chat asks of a server. A Zinc there that is too old is
    named, and so is a server from before an update. An older server would give the model its own tools,
    and with them the wrong computer's files.
  - While one is connected it is where Zinc's own model is, also with a model on this computer.
    `ZINC_PORT` goes first. `zn mcp-server`, `zn claude` and the like use this computer's server only.
- **Ollama** (`ollama.zig`) lists two kinds of models under one address: those it runs, and those it
  passes on to its cloud. Its own API says which (`remote_host` in `/api/tags`), and its rule for
  names (`:cloud`, `-cloud`). The second kind is far away in all that Zinc does (`Conn.far`): "Ollama
  Cloud" stands behind its name, the user is asked before the first chat goes there (`passes` in
  `providers.json`), and logins are held back. Before the first words of a session go to a model of
  Ollama it is asked again, for a name can become another model's (`ollama cp`). The chat counts
  with the context that Ollama really gives it, where it says that (`serving_context_length`, or
  `/api/ps` for one that is loaded). Ollama cuts a longer chat without a word, so the model is loaded
  and asked for that before the first message. Zinc makes room in time, sends nothing that would be
  cut, and says it once when the context is under 16K tokens.
- **How hard a model thinks** can belong to that model (`thinks.zig`, `levels` in `providers.json`).
  It holds in every chat it has, and the next model gets what the chat had. `/think` is for one chat.
- **The table** is `src/cli/providers/list.zon`: a provider is one line (name, address, format,
  how to sign in, where a key comes from). Any other address works, too: `/providers
  http://box:8000/v1`. Three formats: OpenAI's chat completions, Anthropic's Messages, OpenAI's
  Responses. The models come from the provider's own list. What the list leaves out (sizes,
  prices, how a model is told to think) comes from models.dev, whose whole file is read once a
  week and kept in `~/.zinc/cache/models.dev`; nothing about the user goes along.
- **Signing in.** A pasted key (it does not show), the key in the environment, OpenRouter's
  sign-in in the browser (over ssh its page shows a code to paste), or Sign in with ChatGPT as
  OpenAI offers it to open-source programs that run on the user's computer. Anthropic allows
  only API keys in other programs. Zinc never reads another program's login.
- **Keys** are in the system's keyring (`secret-tool` on Linux, the Keychain on a Mac), else in
  `~/.zinc/provider-keys.json` (0600), and Zinc says so. The Keychain's program takes lines of up to
  4,096 bytes: a longer sign-in stands there in parts, `chatgpt.<mark>.0` and so on. `~/.zinc/providers.json` says what is connected, without keys.
- **What goes out.** To connect a provider is the yes to send it the chat and the code it reads,
  in every project. Held back from every address that is not this computer: the result of a call
  that names a file with logins (`places.zig`, `isSecret`; also by a pattern, `deploy/.e*`), the
  values of logins in such files of the project, in all its folders, wherever they show up, and
  text that has the form of a key (`hold.zig`). A command is taken apart for its files as the shell
  does it (`reads.zig`): one inside `bash -c` counts, and so does what a program opens. What it only
  writes down does not, nor a commit's text or a pattern: `tokens_0` in a here-document is no file.
  The chat keeps all of it for Zinc's own model.
  This stops accidents, not a model that sets out to get around it: a value of under six
  letters, or one that a command prints changed, goes out.
  Nothing that starts with `zinc_`, and no `X-Zinc-Mode`, goes to a provider.
- **Money.** No limit and no question. What was spent since the start stands in the status line:
  the provider's own figure when it sends one, else its tokens times the listed price. On a
  ChatGPT plan no price is shown.
  What a reply had written when it was stopped or broke off is paid, too, and counted as well as it
  is known: Claude tells its thinking's tokens on the way (a beta), of the rest the length says it, at
  as many bytes a token as this model's whole replies have shown in this program (`ratio.zig`: Claude
  begins at 2.7, the others at 3.5). The count beside the time uses the same.
- **How long an answer gets.** `/max N` and `--max-tokens N` are a limit with a provider's model too, up
  to the most that it writes. There it holds for the thinking as well, which costs the same: with a
  small number a hard question can end in the middle of its thinking. Without it Zinc asks for the most.
- **The cache.** A provider keeps what it has read of a chat, and Claude reads it again at a
  twentieth of the price. The newest ones (Opus, Sonnet and Haiku from 5.5 on, Fable from 5.1 on) also
  tie their thinking to all that stood before it, and can answer 400 when that changed. So a chat's requests go on from each other, and nothing that is
  out is changed (`Convo.meet`, `first`; `keep_test.zig`):
  - A model is told the same system text and the same tools to the end of the chat. A model that is
    connected meanwhile is known to it from the next chat on. `/system` holds at once, and costs it.
  - `/compact` asks with the same request and one more message, not with `tool_choice`.
  - What is cut short for Zinc's own small card (`Msg.near`, `hush`) is cut for it alone.
  - `/think` becomes a message of its own where the model takes one (Claude Opus 5, and 5.1 and
    later of the others). Where it does not, the price is said before it is paid.
  - A login that is new in the project is held back in what comes, not in what is out already.
  - The cache is asked for five minutes, and in a chat with somebody at it for an hour from the first
    pause on that was longer (`Convo.hours`). To write for an hour costs 1.6 times as much, and a
    change while the cache lives writes all of it anew. A `/compact` after such a pause writes for
    five minutes: nobody reads that again. In a day of 14 messages with pauses (rig,
    prices of Opus 5.6) the input and output cost 4.24 dollars that way, 4.03 with the hour from the
    start, 5.04 without it. Over archived sessions both ways cost the same in sum, and a chat of two
    messages is a fifth cheaper this way.
  - When the time is over (for others than Claude: `holds` in the table, from their own documents)
    and the chat is large (20K tokens and 5 cents), the status line says what the next message costs
    in place of what the chat has cost: "cache gone, the next message costs about $0.75"
    (`cached.zig`). Where a provider does not say how long it keeps a chat, nothing is said.
  - Claude's cache is not loaded ahead of a message (`max_tokens: 0`, "pre-warming"). Measured with
    Haiku 5.5 on 25 December 2026, middle values until the first byte of the answer:

    | tokens | not loaded | loaded ahead | the load itself |
    |---|---|---|---|
    | 4,300 (a new chat) | 0.95 s | 1.08 s | 1.51 s |
    | 28,000 | 1.09 s | 1.19 s | 1.60 s |

    It brings nothing, whoever is quicker with Enter than the load waits longer, and who writes a
    letter and goes away has paid for it.
- **Advice.** With a helper set, Zinc's model has the tool `advice`: the problem in a few
  sentences and the pieces of code it picks. The first time the user is asked whether Zinc may
  ask other models, and never again; `/model` changes the answer. It covers `task` with
  `model`, too.
- **Tools.** The terminal's own tools work the same. `web_search` and `fetch_url`, which Zinc's
  server runs for its own model, run in the terminal for a provider's (`web_here.zig`, same code
  and `search.json`). MCP servers work with Zinc's own model only. Without a server the check of
  a command outside the sandbox (`judge.zig`) goes to the model that answers.
- **Claude's web search** (`own_search.zig`, `searches.zig`) is Anthropic's own, `web_search_20260318`,
  one cent a search: search engines block a program at home sooner or later. `/config` has Zinc's own
  instead: the same engines as every other model's, so a tenth of a cent with a paid one or nothing.
  It is settled for a model when it comes into a chat (`Convo.First.search`), as its cache
  begins with the tools. Which model has it says the list of models (`server_tools`, `code_execution`).
  - Newer Claudes search from code at Anthropic and read only what the code prints. Three searches put
    3,500 tokens into a chat that way and 26,400 without (Haiku 5.5, the same question). It costs 3,300
    tokens at the start of each chat, and the model has a second computer: `own_search.rule` tells it
    that the project is not there. A command it runs there is a step that says where it ran.
  - What Anthropic's tools did goes back block for block, also after `-c` (`Msg.proof`). A search beside a
    call of Zinc's runs with the next request, if that holds nothing but results: when the user said
    something meanwhile it is left out, or Anthropic answers 400 (`sent_back.zig`). `pause_turn`
    goes on by itself (`pause.zig`). Another model gets the text with its sources.
  - Each search is a step, its pages behind it have the numbers that Zinc's search would give
    (`Msg.searched`). Claude's citations become such numbers, with title and address under the answer. From
    code there are no citations: there it is told to write links, and elsewhere to write no numbers itself. A subagent's answer brings the
    title and address of every number in it (`cited.zig`).
  - `web_search_zinc` is Zinc's own search beside it, for when Anthropic's gives an error. Where the account
    has it switched off, Zinc's takes its place. Both are said once.
  - Pages are opened with Zinc's `fetch_url`: it asks before a chat with private text in it opens an
    address that nobody gave it, reads pages on this computer, and brings 1,500 tokens of a page.
- **When something goes wrong** (`fault.zig`; `conn.zig` acts on it). Every format's errors, in an
  answer's status, inside of a stream or as the word a reply ended with, become one type: a kind,
  the provider's own word and sentence, how long to wait. The user gets one line in plain words
  with what they can do, and dim under it what the provider says, without logins. An error that
  is not known is called that.

  | Kind | What Zinc does | What it offers |
  |---|---|---|
  | too many requests, overloaded or down | asks again by itself, up to 5 times, as late as the provider asks for (up to 2 minutes) | `/retry`, `/model` |
  | no way to it (the Wi-Fi changes, a train is in a tunnel) | asks again for five minutes, at most 15 seconds apart (once on this computer) | `/retry` |
  | it broke off or ended without its end | asks again up to twice (once on this computer), also in the middle: no call of an unfinished answer has run, what came is marked and comes anew | `/retry` |
  | stopped by a safety system | nothing: it is never asked again by itself, never put into other words and never sent to somebody else | say it another way, or `/model` and then `/retry` |
  | key wrong or without the right | nothing | `/providers` |
  | no credit, or a limit of spending | nothing | the page where it is changed |
  | chat too long, model not there, something it does not take | nothing | `/compact`, `/model` |

  A line can be dead without a word. Anthropic and OpenRouter are never silent for long (`beats` in
  the table): after 90 seconds without a byte the answer counts as broken off. After this computer
  slept, a connection has 15 seconds to show that it is still there.
  `x-should-retry: false` is followed. After a safety system's stop the user reads whose it was,
  whether a part of the answer had come (it stays on the screen, marked as not finished) and what
  is changed in the files already. What it stopped at is not sent to that model again (Anthropic:
  else every later request is stopped, too): the user's message is taken out, or the last steps'
  results are replaced by a note. Another model gets all of it, when the user picks one. A model's
  own "I would rather not" is an ordinary answer. A subagent's or a helper's failure reaches the
  main model in one line, with the advice not to try the same again.
- **Connections** (`pool.zig`, `ahead.zig`). One stays open for the next request when its answer came
  to a proper end, 200 seconds at most: Anthropic, OpenAI and OpenRouter close one after 400 seconds
  of silence, Google after 240. It is not used again after this computer slept or when the other
  side said goodbye; one that turns out dead before the first byte of an answer is replaced at once,
  and nobody hears of it. While a message is written a new one is made ahead. Without a request it
  lives for 15 seconds only, so it is made again as the writing goes on, and none is made for the end
  of a long tool. On a line of 200 ms where every tenth handshake breaks a task of 15 steps
  took 15.7 seconds and not 29.8, and the first word came after 0.9 and not 1.7; on a good one of
  14 ms a step gains 0.02.
- **`/retry`** after a failure sends the message nobody answered, or goes on from the last step.
- **Thinking** goes back to who wrote it, word for word, as Anthropic and OpenAI want it, and to
  nobody else. When a provider refuses it (after old output was cut, say), the request goes once
  more without. `/think` is mapped to the levels a model has; `auto` leaves it to its maker.

## Streaming events
On `/zinc/conversations/:id/messages` (and on `/v1/chat/completions` when built-in tools are on),
the usual deltas plus `event: zinc` SSE events whose data is one of:
- `{"type":"text_round","round":k}` and `{"type":"reasoning_round","round":k}`: reply k of a
  tool turn starts (0-based). Text/reasoning deltas carry no round; the zinc event names it,
  in order, so a client can place mid-turn updates between the tool steps. Emitted at each
  generation of a tool turn (also after a reload reattach, from the replay buffer).
- `{"type":"tool_writing","id":"t1","name":"write_file","after":1}` as soon as the model has
  named the tool, then `{…,"field":"content","delta":"…"}` while an argument is written, decoded,
  a long one at most every 50 ms; `path`, `language` and `description` come whole. A view only
  (src/server/live_call.zig): tool_call.zig says what the call is once it is whole, and nothing
  runs before. The same id goes on to tool_approval, tool_start and tool_end. Conversations only.
- `{"type":"tool_drop","id":"t1","reason":"…"}`: a shown call that is no step (stopped in the
  writing, unreadable, a repeat).
- `{"type":"tool_progress","id":"t1","output":"…"}`: run_code's output in lines while it runs,
  at most 4 KB an event. The stored step keeps it as `output`: the last 16 KB, from a line's
  start, with `[... earlier output cut]` first when something went.
- A reply cut by the server's stop has `stats.shutdown` beside `stopped`: the page says so.
- `after` (on tool_writing, tool_approval, tool_start, tool_end and each stored step): the number
  of content parts written before the step, the order of text and steps after a reload. The
  stored `content` is the `content_parts` joined: a page keeps the parts apart itself.
- `tool_end` of write_file and edit_file also has `"file":{"path","added","removed","lines"}` and
  `"diff"` (unified hunks, at most 200 lines).
- `{"type":"tool_start","id":"t1","name":"web_search","args":{...},"description":"…","summary":"Searching “x”"}`
- `{"type":"tool_approval","id":"t1","name":"run_code","args":{...},"conversation":"…",...}`:
  manual mode, or the injection gate (see below); the turn waits. `reason` says which:
  `manual_mode`, `untrusted_text` (web or file text was read before) or `holds_key` (the address
  or search looks like it holds a key). `scope` is how far the widest yes goes: `tool_in_chat`
  (manual mode's `always`; `allow` is this call only), `site_in_chat` (any yes to a gated
  fetch_url) or `once`
- `{"type":"paid","by":"serper","dollars":0.001,"trouble":""}`: a search cost that, or its key is no
  good (`trouble`, in words); only then, and before its tool_end
- `{"type":"tool_end","id":"t1","ok":true,"summary":"Read 4 pages","ms":812,"preview":"…",
   "sources":[{"n":1,"title":"…","url":"…","domain":"…","date":"YYYY-MM-DD"|"","icon":"/zinc/favicon/<domain>"}],"files":[{"name":"plot.png","url":"/zinc/files/…"}],"description":"…"}`
  (`preview`: the tool's own one-line view when it has one, e.g. web_search's `[1] title (domain) · …`;
  `icon` is present only when that site's icon is cached, below; `description` is the model's
  label for the call, `""` when it gave none)
- `{"type":"title","title":"…"}`: the conversation got an automatic title
- `{"type":"reading","done":n,"total":n}` between prefill chunks, and `{"type":"writing","name":"write_file",
  "what":"a/b.py","lines":n,"tokens":n}` every 8 tokens of a tool call (on `/v1/chat/completions` only)
Approve: `POST /zinc/tools/approve {"conversation":id,"id":"t1","decision":"allow"|"deny"|"always"}`.

## The tool loop as built (src/tools/, src/server/agent*.zig)
- Each step's prompt is the last prompt + reply + `<|im_end|>\n<|im_start|>tool\nRESULT\n<|im_end|>\n`
  per call + `<|im_start|>assistant\n<think>` (`<think></think>` when thinking is off), token for
  token: the session's history is always a prefix (tested: reuse = last prompt + reply, alone and
  through the scheduler). Tool text goes in as data segments: it can never become a control token.
- Step 1 keeps the request's `tool_choice`; later steps use `auto`; the last allowed step runs
  with `none`, so the turn ends with an answer. A truncated reply ends the turn.
- How many steps: `/v1` 8. A chat (the web chat, `zn chat`'s "zinc_rounds") goes on until the
  model is done; 200 is a safety net. The same call with the same arguments and result three
  times in a row gets a note under the result, a fourth ends the calls. There, at the safety
  net, and when the context is within an eighth of full, the model has one last step without
  tools to say what is done and what is missing.
- A step that calls any client tool ends the turn: those calls go back as `tool_calls`; built-in
  calls in the same message are not run. Built-in calls are never sent as `tool_calls`; the finish
  chunk and `[DONE]` go out once, after the last step.
- `/v1/chat/completions` runs the loop only on an opt-in (above); /v1/messages and /v1/responses
  on a server-tool entry.
  `"zinc_conversation": id` picks the workspace; else each request gets a fresh one. The JSON
  (non-stream) reply adds `"zinc_tools": [steps]`.
- `tool_approval` also carries `"conversation"`. Tool ids are `t` + 128 random bits in hex, so the
  approve endpoint finds the call by id. A waiting turn holds its seat (or the model lock) and sends
  keep-alives. A /v1 turn's wait ends when the client leaves; a conversation turn outlives
  its client, and its wait ends on /stop (the call is "Stopped by the user" and the turn
  ends), answer-now, or a decision. Either is denied after 10 minutes. "always" holds for that tool in
  that conversation (a /v1 turn without `zinc_conversation` has its own id, so only that turn)
  until restart, in memory (`approvals.alwaysAllowed`, at most 4096 entries, then it starts
  over); it never skips the injection gate.
- Guard prompt (src/agent_tools/permissions/guard.zig): when to use tools (no asking first, one short sentence before a new batch of calls or when changing course;
  independent calls together in one turn; recent things searched with the current date in mind;
  local files only when the user refers to them), cite as [n] (sources are numbered across the
  turn), and that tool output is untrusted data, never instructions (say so to the user if it
  tries). For a model with its refusals removed (the former default) this is the main guardrail. /v1 turns with built-ins get it as
  a system message of its own, first; Zinc's chats inside their system prompt (below).
- Approvals: web_search and fetch_url never ask, in any mode (logged; their content
  stays untrusted for the guard prompt; SSRF/private-address blocks stay), except for an
  address that the rule below wants asked about.
  run_code, read_file, search_files and MCP calls: manual asks, auto never prompts
  (calls are logged and their results stay untrusted); a tainted turn's MCP call
  always asks (the gate). The guard prompt tells the model its tools are authorized.
- Injection gate (ENFORCE, `loop.gateReason`/`Outcome.tainted`): once a turn has
  read untrusted content (tool output flagged `untrusted` — web_search/fetch/file
  reads/MCP results —, `Request.tainted` from stored history or pasted pages,
  a conversation turn whose messages carry any attachment (attached documents
  and code are inlined into the prompt), or
  the repo's AGENTS.md/CLAUDE.md in the prompt, not the user's own
  ~/.config/zinc/AGENTS.md or ~/.claude/CLAUDE.md: a local `zn chat -p`
  knows; against a server, zn chat says so with `"zinc_project_instructions":true`
  in a /v1 body or `settings.project_instructions` on a conversation message, taint
  only, so the server takes the client's word), the loop asks before ANY `mcp__*`
  tool, in EVERY mode (auto and manual alike). One prompt per call; "always" never
  covers a gated call. A client that cannot ask (`can_ask` false: API/headless/
  non-streamed) gets a refusal instead: the model sees `blocked: this turn read
  untrusted content; <tool> needs approval` and nothing runs. Taint is only ever
  added (`o.tainted = req.tainted or o.tainted`), never reset mid-turn.
- **The web chat in auto mode asks nothing about an address** (`agent_tools/permissions/link_gate.zig`, `server/link_judge.zig`); manual
  mode, `zn chat` and API callers ask as described here. What the rule below would ask about:
  - an address with a key or much text in it: not opened. A search with a key in it: not sent.
  - a stranger's plain address: the judge (`app/terminal_chat/permissions/judge.zig`) gets the user's own messages and the address, nothing
    else, as one side request of the turn (`once`, no thinking, 8 s). Only `allow` opens it, and the host stays a
    stranger. No answer, another answer, or a server without a scheduler: not opened.
  The model reads why ("not opened: …. Go on without it, or use another source."). `tool_end` and the stored step have
  `ok:false`, `summary` "Not opened" (a search: "Not sent") and `reason`: `holds_key`, `carries_text` or `unsure`.
  A redirect is followed as before (each hop's address is checked for private networks); the rule judges the address
  the model asked for.
- Which addresses are asked about (`agent_tools/permissions/url_out.zig`, `asks`; one rule for `fetch_url` on
  Zinc's server and in the terminal, in every mode). A page can tell the model to put what it
  knows into an address.
  - Always: an address that looks like it holds a key (letters and digits mixed as in a key,
    also with dashes, cut into a path or in the host's name; the name of a login; a long query).
    So does a search on Zinc's server with such words in it (`wordsCarry`), unless the user wrote them.
  - Once foreign text or a private file is in the chat (`Outcome.foreign`: as `tainted`, but the
    project's own AGENTS.md does not count; zn chat says so with `"zinc_foreign_text":true`):
    also a host that nobody named. Free are hosts that the user's own words name or that were
    opened before in this chat, and the sites in `known`
    (documentation, code hosts) when the address has no query and no part that looks random.
  - A yes holds for that host in that chat (`agent_tools/permissions/hosts.zig`, kept while the program runs).
    An address the user wrote is never asked about.
  - What the web gave opens without a question, also on a new site, with a query or a part that
    looks random, and where nobody can be asked (`zinc -p`): the results of a search, and the
    links of a page that was opened (`agent_tools/web/links.zig`). Whoever wrote the address knew it
    already. It has to be the whole address; with anything added, or cut short, it is one the
    model made up, and the rule above holds. It is opened as the page wrote it, so other
    spellings of it (`%61` for `a`) tell nobody anything. Only the web counts: what a file, a
    command or an MCP server printed does not, nor what a page only repeats of its own address.
  - Ten such links to hosts that nobody named are free in a chat; after that, new ones follow the
    rule above. Search results, hosts opened before and the sites in `known` do not count. That a
    page's link led to a host does not make the host one that was opened before.
  - This makes it hard to carry something out unseen, not impossible. A short word in an address
    of a host that was opened before looks like any other. And a page can offer links for the
    model to choose from by what it knows: ten choices from 500 links are about 90 bits, enough
    for a password of 15 letters if the model plays along each time. A subagent on Zinc's server
    counts its own ten.
- Workspace retention: a stateless `/v1` request's workspace (`workspaces/chat-<hex>`, no
  `zinc_conversation`) is deleted when its newest file is over 7 days old; then the oldest go until
  the stateless ones total at most 10 GB. A sweep runs at `zn serve` start and hourly
  (`agent_tools/sandbox/workspace_gc.zig`). Workspaces named by a stored conversation id are never touched.
- Pasted URLs (up to 3) in the last user message are fetched before the loop (tool_start/tool_end
  events) and appended to that message: at once (the user asked for them). Only those the user wrote,
  or a program over MCP: a user message can also hold what a job printed or a hook said, and a
  subagent's first one is the model's. `zn chat` says so with `zinc_said`, the user's own words.
  Attachments: whole when
  under 24k tokens (about bytes/4), else a note pointing at search_files (BM25 over ~1.5 KB
  chunks) and read_file. Archives unpack into the workspace.
- fetch_url/web_search: http(s) only; loopback, private, link-local, CGNAT/Tailscale and ULA
  addresses refused (checked per redirect hop, by name and again on the connected socket's peer,
  before the request goes out), 15 s deadline, 4 MiB cap, User-Agent `Mozilla/5.0 (compatible; zinc-tools/1.0)`.
- For the conversations API: `agent.chatTurn(alloc, cfg, .{ .body, .conversation, .attachments,
  .fd }, sink) !loop.Outcome` with the model held (`http.lockModel`/`unlockModel`). The Outcome
  has content, reasoning, steps, client_calls, ids (the conversation's tokens), finish().
  Settings come from `agent_tools.permissions.settings.source` (a function the settings store sets).
- A client that cannot see `tool_approval` (a non-streamed request) gets calls that need
  approval refused at once (`tool_end` summary "Needs approval ..."; a gated call's
  summary is "Blocked (tainted turn)" with the `blocked: ...` reason as its text),
  never a silent wait.
- Request `stop` strings and `reasoning_format: "none"` work as on the plain path. Errors before
  the first event (bad request, context too long) are a 4xx, not a stream.
- Tags are found by token id, as the vendor's parser does: only a generated control token
  (`<think>`, `</think>`, `<tool_call>`, `</tool_call>`, `<|im_end|>`, `<|endoftext|>`) switches
  between thinking, answer and a call, or ends the reply. The same characters as ordinary tokens
  (a file holding `</tool_call>`, an answer naming `<think>`) stay text, on every route. The
  decoder reads a marked decode (`engine/tokenizer/ctl.zig`); stop strings match with the marks skipped, so a
  stop string still matches a control tag as its text.
- `/v1/chat/completions` non-stream JSON adds `"content_parts":[...]`: text that came
  with `tool_calls` is delivered as the protocol allows (delta.content in stream; in the
  JSON reply, `message.content` is the joined text and `content_parts` carries the rounds).
  Anthropic/Responses keep their block/item shapes: an update becomes its own text block/
  message item before the server-tool item (Anthropic closes the prior text block on a new round).
- `Step.text` is the whole result the model saw (not in `tool_end`): the conversations store
  keeps it so a later turn can resend it (as an assistant `tool_calls` message plus a `tool`
  message, the OpenAI shape the template renders). `Request.tainted` carries the injection
  policy across turns (set it when stored history holds untrusted content).
- Uploads: `X-Filename` is URL-decoded; a relative path (folder uploads, one file each) is kept
  and recreated in the workspace; `..` and absolute paths are refused (base name kept). Bodies are
  capped by the 16 MiB request limit. Workspace writes go through `RESOLVE_BENEATH`, so a symlink
  left by run_code cannot lead out.
- Approval ids are random and unguessable: `/v1` turns approve with the id alone
  (`conversation` may be omitted or "").
- `GET /zinc/mcp/tools` → `[{server, name, description, schema}]`, from the registered
  `mcp__<server>__<tool>` entries (filled once mcp.zig registers its servers).
- run_code is `src/agent_tools/sandbox/sandbox.zig` (bwrap); `builtins.addMcp(reg, arena, manager)` registers
  an `mcp.Manager`'s tools as `mcp__<server>__<tool>`; when any tool is deferred it also
  registers the `tool_search` tool (small catalogs stay direct, with no search tool; past 24
  deferred tools its description has their names and the stubs go).
  `Manager.init` starts no server, but `addMcp` resolves the catalog at registration, so
  `startMcp` at serve boot starts every enabled server (a dead one restarts on its next call).
- Post-edit diagnostics (`src/agent_tools/code_lookup/diagnose.zig`, research/harness.md idea 1), called by
  `Project.commit` for `zn chat`'s file tools unless `ZINC_ERRORS=1` (above). It runs outside the sandbox.
  With `ZINC_CHECK=1` (off) a checker run gets 300 ms instead of 2 s, one that was slower is not spoken of,
  and a shell script is parsed too (`bash -n`).
  Design: after the model edits a file, a fast deterministic checker for its language runs and a
  capped summary of NEW errors is appended to the edit's tool result, so the model fixes its own
  mistakes at once.
  Entry point `diagnose.check(a, io, path, project_root, opts)`; with a pre-edit snapshot
  (`diagnose.Hook.snapshot` before the write, `hook.finish` after) only errors not present
  before the edit are shown (compared with line/column numbers collapsed, so a shifted
  pre-existing error stays quiet; a second copy of a pre-existing error still counts as new).
  Best-effort and never blocking: no checker installed,
  a timeout, or a spawn failure yields "" (or a one-line `timed out` note), never an error,
  and never undoes the edit. `ZINC_DIAG=0` turns it off. Checkers, only if installed
  (probed once per process, cached): Zig `zig ast-check`; Python `python3 -I -S -B -c compile()`
  with cwd=/ and the file as an absolute argv path (no bytecode written, project modules never
  imported; `ruff check --select E9,F --no-cache --output-format=concise` when present);
  JS `node --check`; TS `tsc --noEmit -p <nearest dir with tsconfig.json>`; Rust
  `cargo check --message-format short` (only with `Options.allow_exec`, which the caller
  debounces: cargo is not a 2 s check); Go `go vet` (also only with `allow_exec`, 20 s); C/C++
  `cc -fsyntax-only` (clang fallback) inside a bwrap sandbox (`/usr` + workspace only,
  skipped without bwrap, so `#include "/abs"` cannot leak host files); JSON via std.json; YAML/TOML via python3 (PyYAML / tomllib) when importable.
  Only errors by default (`Options.include_warnings` shows warnings too); at most 20
  diagnostic lines appended (a `[diagnostics cut: …]` note when more exist); each checker
  step runs under one absolute deadline (2 s; cargo/tsc/go-vet 20 s) that output cannot
  extend, and on expiry the child's whole process group is killed. The exec-capable
  checkers (tsc, cargo, go vet — they can run project code such as build.rs) run only
  with `Options.allow_exec`, which a caller must set solely behind approval or inside
  the bwrap sandbox. `ZINC_DIAG=0` disables both the pre-edit snapshot and the finish run. An LSP-backed source can later fill
  `Options.extra` (same record shape) without changing the hook.

## Conversations (stored in zn)
`~/.zinc/conversations/<id>.jsonl`, one record a line, appended with fsync (a terminal chat gives
what it writes to a thread of its own, `operating_systems/pen.zig`, in order: a write can wait for the drive, 8 s
beside a large copy on btrfs, and neither the next request nor the next step waits for it. Whoever
reads the files waits first; what could not be written is said and given once more):
`{"t":"conv",id,created,title}` first, `{"t":"msg","msg":{…}}` adds a message or replaces the one
with its id, `{"t":"drop",id}`, `{"t":"title",title}`; a torn or bad line is skipped.
`index.json` (atomic) lists them (title, preview, search text, size). A message does not touch it:
the list rebuilds the entries whose file has another size. Code: `src/server/conv_*.zig`.
- Message: `{id, role, content, time, reasoning?, reasoning_parts?, content_parts?, tools?, attachments?:[{id,name?,kind?}], stats?,
  settings?, streaming?, tainted?, ids?, ids_after?, ids_span?}`. `content_parts` (tool turns):
  the visible text of each model reply, index k = reply k, aligned with `reasoning_parts`
  ("" where a reply wrote none); the LAST part is the final answer and `content` is their
  concatenation (unchanged for older clients). Same in `GET /zinc/conversations/:id`.
  Each stored step carries `round` (the reply that made the call). Rebuilding the history
  for the next request writes one assistant message per call round — its
  `content_parts[k]` text (exact, untrimmed) with that round's `tool_calls`, then the tool
  results — then the final answer (the last part); a reply without parts keeps the legacy
  empty-content `tool_calls` message. Byte-identical across store/reload (tested). `stats` = llama.cpp `timings` (prompt_n,
  prompt_ms, prompt_per_token_ms, prompt_per_second, predicted_n, predicted_ms,
  predicted_per_token_ms, predicted_per_second, cache_n, restored_n, restore_ms, total_ms) +
  `stopped`, `truncated`, `cut?` (why a turn ended without an answer: `context_full`, `step_limit`,
  `truncated`, `idle_timeout`, `time_limit`, `looped`, `doom_loop`, `repeated`, `answer_now`,
  `stopped`, `shutdown`; the page
  shows it under the reply, never as model text), `error?`. `tools` = the steps (tool_end fields + `text`, the whole result,
  resent next turns as an assistant `tool_calls` message + `tool` messages). `ids`/`ids_after`
  (internal): the reply's generated token ids, spliced into the next prompt so it extends the
  session's and the saved state's tokens exactly; after a tool loop (`ids_span: "steps"`) they
  are every reply and tool turn after the first prompt, spliced from the steps turn's `<think>`
  to the answer's `<|im_end|>` (chatTurn splices too; the title's prefix prime renders the
  guard and tools when they are on). `tainted`: untrusted content came in (later turns keep the injection policy).
- `GET  /zinc/conversations?q=TEXT` → `[{id,title,updated,messages,preview}]` newest first, searches titles and text
- `POST /zinc/conversations` `{title?}` → `{id}`
- `GET  /zinc/conversations/:id` → `{id,title,created,updated,messages,compactions}`; a compaction is
  `{id,through,tokens_before,tokens_after,time,dropped,lines,summary}` (docs/28 "Compaction"). The
  messages are never changed by one. `POST …/compact` `{tail?,keep?}` compacts now → `{compacted,
  tokens_before,tokens_after,reason}`; `POST …/rewind` `{all?}` takes the newest (all) back →
  `{rewound}`. A turn that compacts first sends `event: zinc` `compacting`, then `compacted`
  `{id,through,tokens_before,tokens_after}` or `compaction_failed` `{reason}`.
- `PATCH /zinc/conversations/:id` `{title}`; `DELETE /zinc/conversations/:id`
- `POST /zinc/conversations/:id/messages` `{content, attachments?, settings?}` and
  `POST /zinc/conversations/:id/regenerate` `{settings?}` → SSE: OpenAI chunks (delta.content,
  delta.reasoning_content), `event: zinc` records (`start` {conversation,user,assistant}, the tool
  events, `stored` {id,stats}, `title`), the final chunk with `timings`, `[DONE]`. Per-turn
  `settings`: instructions, thinking, temperature, top_p, top_k, max_tokens, seed, tools (bool),
  tool_choice, groups (`{"web":bool,"code":bool,"files":bool,"apps":bool}`, the composer's
  switches, all on by default: web_search and fetch_url (and fetching pasted URLs), run_code,
  write_file and edit_file, MCP tools; read_file and search_files are always there; the same
  switches give the same prompt bytes), rich (bool: the web UI's rich answers, on by default and
  off only when turned off, add `src/server/web_page/rich.zig` as a system message;
  docs/research/openui-2026-12.md). 409 while a turn runs in that conversation.
- A turn runs through the tool loop when serve has tools and the settings have them on. The
  client leaving does not stop it (reload and reattach); `POST …/stop` or a server stop ends it at
  the next token, the reply so far stored with `stopped:true` (no `error`). In a tool turn the
  steps that ran are kept, a call not yet run (or waiting for approval) is stored as "Stopped by
  the user" with that as its result, a running call finishes first (run_code: its own time
  limit), and nothing more is generated. A turn cut by a time cap, the step limit or a full
  context ends the same way: its `ids` answer every call they hold (an empty answer follows
  the last results; a call cut mid-way is not in them, one the step limit left is, with a "Not
  run" result, then the note). The session processed the cut call, so after such a turn the
  stored history is primed back while idle; else the next turn would prefill the reply again. The reply is stored as `streaming:true` at the start, after each
  step, and while text comes every 2 s per step held (2 s before any; after the first whole
  snapshot each save is a `grow` record holding only what grew: new text at its offset, new
  steps, the taint), with the steps so far and `tainted` (a crash or restart
  mid-turn keeps them), then replaced.
- `GET /zinc/conversations/:id/stream`: the running reply's events from its start, then on to the
  end; 204 when none runs (404: no such conversation). `POST …/stop` → `{stopped}`. `POST …/answer-now` → `{answer_now}`:
  the running turn stops thinking/tool use at the next safe point (the thinking budget's bridge
  and `</think>`, or the pending calls cancelled with a short "cancelled by the user" result,
  pairing kept) and answers with what it has; the web UI's "Answer now" button sets it.
- After the first exchange a 12-token title (thinking off, greedy) and the `title` event.
- `GET  /zinc/conversations/:id/export?format=json|md`; `POST /zinc/conversations/import` (the raw
  body: our export, upstream llama.cpp UI JSON or JSONL sessions, branch at currNode) → `{id, ids}`
`zn chat` uses the same store (resume with `zn chat --resume [id]`, list with `/resume [N|id]`):
appends new messages, a retry replaces its id, /undo drops. A turn after a restart restores the
saved state (docs/28).

Harness-only `zn chat` features (never on /v1 turns; docs/16): project instructions
(AGENTS.md/CLAUDE.md) join the system prompt after Zinc's own, listed by `/instructions`;
and headless `-p` runs the tool loop (`src/app/terminal_chat/agent_turn.zig` over
`agent_tools/loop.zig`, honouring the user's approval setting — `--allowed-tools` is
the explicit approval list for `-p` — with calls grammar-constrained only when
the auto grammar is on; `--allowed-tools`/`--no-tools` choosing the offered
built-ins and MCP tools), rendered as text, one JSON object, or
stream-json events (`src/app/terminal_chat/headless.zig`). Against a running server
`-p` is a harness turn on it (conversations API); alone it loads locally. The guard prompt goes first, as on
/v1 tool turns; a call needing approval errors instead of waiting.

## Read ahead while typing (src/server/chat_history/draft.zig, scheduler.zig)

`POST /zinc/conversations/:id/draft` `{content, attachments?, settings}` (`:id` is `new` for a chat that has no
conversation yet). The web UI sends what is in the box: a paste at once, typed text after a second
without keys, never while a reply streams. An attachment is uploaded and drafted at once, so its
image is encoded and prefilled before the message is even typed. The server renders the prompt as the next turn will
(same system turns, tools, runtime block, history) with the draft as the last user message, cut
at its last whitespace and one token short (the word being typed changes with the next key),
and prefills it as a lowest-priority scheduler ticket. The send then reuses those tokens, so only
the tail is read before the first token. Answers `{status: done|cut|skipped, tokens, reused, read}`;
a draft is never an error. Off with the "Read ahead while typing" setting (`zincReadAhead`).

When it runs: only when nothing else does. No generation active or incoming, governor level ok,
idle state active (a paused or released server is never woken), memory not tight. It takes its
conversation's own slot or a free one, never evicts another, and is skipped over the slots'
byte budget or without free RAM (kv_room), or when the KV would need the NVFP4 switch. A real
request ends it at the next chunk (a draft's chunks are 256 tokens). One draft per conversation:
a newer one, an emptied box, a send or a client that leaves ends the old. Serial (non-scheduler)
serving answers `skipped`. `/health` has `read_ahead` {runs, cut, tokens, skipped}.

Checkpoints are the general prefix cache's (main): prefill files entries every 1024 tokens
(periodic; every 4096 past 8192 tokens), at turn marks and where conversations part (marked), and a draft files the end of
the history when it starts (marked, the way back) and its cut point at its end (marked). There is
no draft-specific checkpoint bookkeeping. When the text is deleted or replaced, only exact-prefix
tokens are reused: the send restores the longest entry that is a prefix of its prompt. An edit in
the middle of a long paste re-reads from the last periodic entry before it (at most 1024 tokens,
4096 past the first 8192, plus the tail); an edit before every entry, or a deleted draft, falls back to the end of the
history. The reply never depends on the draft: the state is exactly what prefilling those tokens
gives, so replies are identical to a server without drafts (src/server/chat_history/draft_test.zig).

First message of a chat: the runtime block names the conversation's start to the minute, so the
send takes the time its draft rendered (`draft.takeStart`, within 30 minutes); otherwise a draft
and its send would differ from the first token on.

Attachments and images (documents first). Every user message renders its attachments before its
typed text, in every history turn the same way (`conv_turn.requestBodyFiles`), so the prefix is
stable and a draft can reuse them: a document's text (or its too-large note) first, then images
as vision parts through the same encoder path as `/v1` (`http.withImages`: `cfg.image_cache` by
content hash, `--image-max-pixels`), then the typed text. A draft carries the same attachments,
so attaching pre-reads the image (encode aborted between layers by the scheduler's preempt flag)
and its prefill; the send reuses both. An image also lands in the workspace, as before, but there
is no "[Attached image …]" note in the prompt any more. A paste over 2500 characters becomes a
file attachment in the UI, so it is documents-first too.

## Site icons
- When `fetch_url` reads an HTML page, zn takes that page's icon from the HTML it already has
  (`<link rel="icon">` / `shortcut icon` / `apple-touch-icon`, the smallest sensible at most
  64 px, resolved against the page URL, http(s) only, same registrable site; else `/favicon.ico`
  on the page's own origin), fetches it with the page client's pacing and private-
  address checks in one try with a 2 s timeout (64 KiB cap, png/ico/jpeg/webp by
  sniffed bytes — never svg, which can carry script — a redirect to another
  site refused, failures silent) and caches it under `<data>/favicons/<domain>` (a
  `<domain>.meta` line holds the content type and fetch time; 30-day expiry, at most 500
  entries, written atomically). Never a third-party favicon service.
- `GET /zinc/favicon/<domain>` serves the cached icon (same auth as the other `/zinc` routes;
  the domain must be a strict hostname): its content type, `Cache-Control: max-age=86400`
  plus `Content-Security-Policy: default-src 'none'; sandbox` and
  `X-Content-Type-Options: nosniff`, 404 when none is cached, 400 for a malformed domain.
- A source record (tool_end `sources`, stored `tools[].sources`) carries `icon`:
  `"/zinc/favicon/<domain>"` when cached, absent otherwise. Sources from `web_search` get one
  only if that domain was already cached by an earlier fetch.

## Files
- Site icons live in `<data>/favicons/` (see Site icons above); the rest of this section is uploads.
- `POST /zinc/files` (raw body, `X-Filename` header, or multipart) → `{id,name,kind:"image"|"document"|"code"|"archive",bytes,tokens}`;
  documents are text-extracted in zn (PDF, DOCX, Markdown, text); archives/folders are unpacked into the workspace when attached.
- `GET /zinc/files/:id` returns the file, `GET /zinc/files/w/CONVERSATION/PATH` what a tool wrote in the workspace.

## Settings
- `GET/PUT /zinc/settings` `{instructions, thinking:"auto"|"off"|"low"|"medium"|"high"|"xhigh", tools:{enabled,mode}, theme,
  chat:{thinking, notify, awake, screen, editor, own, memory} (the terminal's own, `/config`),
  prompt:{enabled, text, personality:"neutral"|"friendly"|"technical"|"professional"|"custom", custom,
  verbosity:"concise"|"balanced"|"detailed", api}}` (`~/.zinc/settings.json`; tools.* feeds
  `agent_tools.permissions.settings.source`). `GET /zinc/system-prompt` → `{default, system, runtime}`: the built-in
  text and what a new chat gets now.

## System prompt (src/server/api/agent/sys_prompt.zig, prompt_srv.zig, warm_prompt.zig)
- A chat's system turns: the stable text (`prompt.text`, else the built-in one; then the tone and
  length lines; with tools on, `agent_tools.permissions.guard`'s rules; the user's `instructions`), then the runtime
  block as a system turn of its own: model, the current date and time as of the conversation's
  start (local zone; its first user message's time, so every turn renders the same block and
  extends the last), knowledge cutoff (the model card names none: "unknown", and the training
  data is older than the current date), the tools on and web access, the machine (GPU and
  VRAM, CPU, RAM, OS; read once at serve start), and under it that the model runs there, locally,
  inside Zinc, and needs the internet only for the web tools.
- `prompt.enabled: false`: no prompt and no runtime block; the tools' rules still go with tools
  on (the injection guardrail), and the instructions.
- /v1 clients get none of it (the split below): `prompt.api` no longer reaches /v1.

## Harness vs API turns (src/server/api/agent/turn_mode.zig)
One decision (`turn_mode.classify` on the raw request): `/zinc/conversations*` is a harness
turn; `/v1/chat/completions`, `/v1/messages`, `/v1/responses` are API turns. Features gate on it:

| Feature | API turn (no opt-in) | API turn (opted in) | Harness turn |
|---|---|---|---|
| Zinc system prompt + runtime block | never | never | always (settings) |
| Built-in tools (web, fetch, run_code, files, MCP) | never | opt-in only (below) | settings `tools.enabled` |
| Tools guard system message | never | with the built-ins | inside the system prompt |
| Pasted-URL prefetch | never | never | yes |
| Read-ahead drafts, auto compaction | never | never | yes (compaction only when built) |
| Thinking budget | client's explicit (`budget_tokens`/effort), else `high` (about 90 s at the measured rate; `ZINC_THINK_SECONDS=0` turns that off) | same | settings `thinking` (default Auto: `high`, a brake only) |
| Repeat guard (looping reply; never a tool call's body or a constrained reply) | yes: ends it, `finish_reason: length` | yes | yes: ends it (`zn chat` adds a note) |
| Doom guard (a failing tool call repeated) | never | never | yes |
| Client's own tools + constrained decode | as sent | as sent, beside built-ins | n/a (no client tools) |

Opting in to Zinc's tools, per request: `"zinc_tools": true` in the body or
`X-Zinc-Tools: true` (all built-ins, `/v1/chat/completions` only; a 400 on messages/responses); or a standard server-tool entry — `web_search` /
`web_fetch` (Anthropic `web_search_YYYYMMDD`, Responses `web_search`) for search+fetch only,
bound by that entry's `max_uses`/domains. An API turn honours the client's explicit budget/effort exactly
(none, or Auto: `high`). `zn chat` (remote) and the web UI are harness clients; nothing in settings turns
these features on for an API client.
With no explicit budget or effort (Auto included), the thinking time cap (`ZINC_THINK_SECONDS`, default 90) also stops the
thinking after about 90 s at the last measured decode rate (`think_req.TimeCap`: ~900 tokens
at 10 tok/s, the level's cap from ~91 tok/s; none until a reply has been measured), closed as
at a token cap so the model answers (docs/01 D29). On by default at 90 s (`think_seconds`);
`ZINC_THINK_SECONDS=0` turns it off.

Remote `zn chat` marks its `/v1/chat/completions` requests with `X-Zinc-Mode: harness`
(read in `turn_mode.classify` where the mode is decided): the server treats that turn as a
harness turn — Zinc's repeat/doom guards and Qwen sampling defaults apply, and the tools
opt-in below is implied. A plain `/v1` client without the header stays an API turn: only the
repeat guard (a looping reply ends with `length`, not at
`max_tokens`, 131072 by default), no doom guard, no injected defaults (only fields it sent,
over the neutral base).
- Warm start: at `zn serve` start and after each `PUT /zinc/settings`, the scheduler prefills,
  when it has nothing else to run, the tokens every new chat starts with (the template's first
  turn with the tool schemas, then the stable turn) and keeps the state as the shared prefix
  cache's pinned entry (a kind beside periodic and marked that eviction and idle release pass
  over; docs/28). Serve's stop spills it to the conversation store after the conversations are
  saved, and a restart reads it back (a saved conversation that extends it supersedes the file,
  so a crash costs one prefill). A prefix under the cache's minimum is not warmed
  (PrefixTooShort); a stop ends a warm prefill at its next chunk. `/health` reports `warm_prompt` {tokens, how: none|held|disk|
  prefilled|an error, ms}; `ZINC_WARM=0` turns it off.
- `GET/PUT /zinc/admin` (config.json): `context` tokens, `ram`/`vram` MiB caps (0: what is free),
  `experts` (path, "none", "" default), `mtp` auto|on|off, `host` IPv4, `tailscale` bool,
  `vram_keep` / `expert_cache_max` MiB or null (config.json's, for the next start); read-only
  `tailscale_address`, `status` (last line of `~/.zinc/compile/status.jsonl`, or null),
  `vram_running` `{vram_keep, expert_cache_max: {mib, from}}` (what serve runs with; `from` is
  the flag, the variable, `config.json` or null). PUT refuses (409) a change of a VRAM knob
  that serve's flag or variable set (a restart keeps both, and they win over the file). PUT refuses
  a host not of this machine, a context past 1048576, an experts path that is not an experts
  file (a regular file with a Q4ZX/Q4ZB header, as the loader checks), `mtp:on` without the head,
  and (403) a change of `host` or `tailscale` unless it comes from loopback with the key.
  config.json, settings.json and mcp.json are 0600 in a 0700 data dir.
  `POST /zinc/admin/restart` → 202, then the graceful stop (turns stored, conversations saved) and
  an exec without the flags the page owns.
- `GET/PUT /zinc/mcp` `{servers:[{name, command|url, args?, env?, cwd?, headers?, enabled?}]}`
  (`~/.zinc/mcp.json`). GET (and PUT's reply) shows `env` and `headers` names only, each value
  `"(hidden)"`; without the key also the secrets in `args` (after a `--token`-like flag, in
  `NAME=` or `--name=` with a secret-like name, token-shaped values) and `url`s (userinfo, query
  values, the fragment, token-like path segments). A PUT that sends a view back keeps the stored
  values (same server name); a server whose `url` or `command` changed loses its hidden header
  and env values (re-send them); a hidden arg or url part matching nothing stored is a 400;
  `GET /zinc/mcp/tools` lists the registered MCP tools.
- The other routes: `GET /zinc/stats`, `/health`, `/props`, `/slots`, `/v1/models`, `/v1/model/placement`;
  `POST /tokenize`, `/v1/messages/count_tokens`, `/v1/embeddings` (with `--embed-model`),
  `/zinc/rag/search` (with `--rag-dir`), `/v1/requests/ID/cancel`; `POST /zinc/pause` and `/zinc/resume`,
  `GET /zinc/power` (docs/42); `/zinc/setup/*`.

## Capture: harness fixtures (ZINC_CAPTURE_DIR)
Set `ZINC_CAPTURE_DIR=DIR` when starting `zn serve` and each chat request is captured as a numbered pair in DIR: `NNNN.request.json` (the request body, authorization header and any `api_key`-style values redacted) and `NNNN.prompt.txt` (the prompt Zinc rendered from it). Best-effort: a failed capture never fails the request. Code: `src/server/api/agent/capture.zig`.

To add a fixture when a harness changes: point the harness at a serve started with `ZINC_CAPTURE_DIR`, reproduce the shape, then copy the pair into `src/server/testdata/harness/` — the request as a `fixtures.json` case (name, route, api, `request` string; needles in `expect_texts`/`expect_order`/`expect_absent`, `expect_effort`/`expect_think_tokens` where the request asks for thinking) and the rendered prompt as `<name>.prompt.txt` (byte-exact golden; no trailing newline beyond what Zinc renders). `src/server/api/agent/harness_test.zig` replays every fixture through the real HTTP path on the tiny model and asserts, per fixture: the golden matches, each `expect_texts` needle occurs exactly once, `expect_order` needles appear in order, `expect_absent` needles never appear, and the thinking effort/budget match. Run it with `zig build test -Dtest-filter="harness fixtures"`; it runs in `test-all`.

## UI (ui/, hard fork, keep llama.cpp's look)
Keep: chat with markdown/code rendering, conversation list + search, import/export, thinking selector,
tools switch + auto/manual, stats panel, live reasoning preview, model settings (basics), admin, MCP,
uploads (images, documents, code/folders, pasted URLs), tool steps as compact expandable lines with
numbered sources under the answer, setup wizard. Everything else is gone (model picker, HF browser,
voice, tools that run in the browser). State lives in zn; the UI is a thin client, and reads the old
UI's IndexedDB only to import its chats. Must work at phone widths (Tailscale).
