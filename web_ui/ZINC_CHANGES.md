# ZInC changes to the llama.cpp UI

Upstream: see NOTICE. Code we added or changed carries a `ZInC` comment (`git grep -n ZInC web_ui/`).

Removed: the model picker, switching and manager, Hugging Face, voice, browser-side MCP, tools
and the agentic harness, conversation tabs, groups, pins, archive, branching and edits,
compaction, the CodeMirror input, PWA, Storybook, tests, the demo and CLI packages, IndexedDB
storage, and every file, primitive and dependency nothing reached after that.

State lives in zn (docs/29); the stores are thin clients:

- `stores/conversations`: `/zinc/conversations` (list, search, rename, delete, export). Without
  that API (an older zn) there is one unsaved chat over `/v1/chat/completions` and the old UI's
  chats read-only. Once, it offers to import the old IndexedDB chats (`utils/old-chats.ts`,
  `POST /zinc/conversations/import`).
- `stores/chat`: a turn is one POST; the SSE carries deltas and `event: zinc` tool steps,
  approvals and the title; a reply still running is replayed from `…/stream`.
- `stores/settings`: instructions, thinking, tools, theme and the system prompt (`prompt`, its
  built-in text from `/zinc/system-prompt`) from `/zinc/settings`; the rest stays in the browser.

Added, in upstream's components and style (`components/app/zinc/` unless named):

- `ZincControls` in the composer, where the model picker was: one button (it names what differs
  from normal) over a panel, a sheet on a phone: how long Zinc thinks, what it may use (web,
  code, files, connected apps; sent as `settings.groups`) and "Ask before each step".
  `ZincContextGauge`, upstream's context dial fed by the last reply and `/props`.
- `zinc/steps/`: a reply's notes and tool steps in the order they happened, previews of written
  files, diffs and command output (text only, never HTML), searches in one line, a working line,
  errors beside the message, Continue after a cut reply. `zinc/panel/`: the chat's files beside it.
- Under an answer only the pages it cites (`ChatMessageSources`); figures in one line.
- Three looks (Settings, "Look": Notebook, Workbench, Midnight): tokens in `styles/looks.css`.
- The API key lives in sessionStorage unless "Remember on this device" is on (#177).
- A desktop's folded sidebar is a bar of icons. A device zn refuses to store for (403) keeps its
  chats in this browser (`stores/conversations/local.ts`).
- Settings sections Admin (`/zinc/admin`, restart) and MCP servers (`/zinc/mcp`); in General,
  "System prompt" (on/off, personality, verbosity, reasoning, the editable text, instructions,
  for API clients) in upstream's field styles.
- `ZincStatsPanel` (`/zinc/stats`), `ZincSetupWizard` (`zn setup --web`), `ZincNotifySetting`
  (opt-in "Notify when a reply is ready", key `zincNotify`).
- `zinc/rich/`: "Rich answers" (key `zincRich`, on by default in the main settings list, off only
  when turned off; a turn then sends no `settings.rich`): valid ```` ```zinc-ui ```` JSON blocks
  in an answer render as a table, chart, card, steps or follow-up buttons; anything else stays
  markdown (docs/research/openui-2026-12.md). `bun run test` runs its tests. A horizontal mermaid
  xychart pele will not draw sideways is drawn with its axes swapped (`mermaid-horizontal.ts`).
- `mock/server.ts`: a dev mock of docs/29; `scripts/dead-files.ts`: the reachability check.
- `utils/safe-url.ts`: links from model output keep only http(s), mailto, `#` and relative
  hrefs (Markdown links, the image fallback, which also escapes its URL); `bun test`.
- Live headlines: the closed reasoning block shows one line while it streams, a headline read off the thinking (`utils/headline.ts`, the rules of `src/engine/text_generation/thinking/headline.zig`) and a timer, in place of the last raw lines; click opens the whole.
- `static/preview.html`: the frame of the HTML preview, in place of `srcdoc`: the page itself allows no inline script that it did not come with, and `srcdoc` would inherit that.
- `styles/tokens/primitives.css` holds the neutral greys of `@ggml-org/llama-brand` (MIT); the package, and the Llama fonts nothing used, are gone.
- Microphone dictation (replacing upstream's removed voice): `zinc/DictateButton.svelte` and
  `zinc/dictate.ts` in the main and `/remote` composers record in the browser and put Zn's
  words in the box, never sent by themselves; `POST /zinc/transcribe` on `zn serve` and
  `POST /remote/transcribe` on the `/remote` and host-child servers (`src/server/asr.zig`)
  run the owner's `sherpa-onnx-offline` (NVIDIA Parakeet on the CPU; ffmpeg first to
  16 kHz WAV) with the model folder `ZINC_ASR_MODEL` names (docs/29). `bun run test` runs
  `tests/dictate.test.ts`.
