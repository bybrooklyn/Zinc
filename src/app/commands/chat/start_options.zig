//! What was typed after `zinc chat`, read.
const std = @import("std");
const engine = @import("../../../engine/models/qwen4/model.zig");
const wizard = @import("../../setup/wizard.zig");
const gpu_opt = @import("../checks/gpu_opt.zig");
const ui = @import("../../terminal_chat/screen/ui.zig");
const term = @import("../../terminal_chat/screen/term.zig");
const headless_zig = @import("../../terminal_chat/headless.zig");

pub const usage_text =
    \\usage: zinc [options] ["first message"]
    \\
    \\  zinc                      work on the project in this folder
    \\  zinc "fix the tests"      the same, with a first message
    \\  zinc -c                   go on with the last chat here (--continue)
    \\  zinc --resume [ID]        go on with the latest chat anywhere, or with ID
    \\  zinc -p "TEXT"            do one task and print the answer (-p -: the task comes from the input)
    \\  zinc --use NAME           this once with that model: PROVIDER/MODEL, a word of its name, or zinc for its own
    \\  zinc --helper NAME        a stronger model it may ask when stuck; --helper-calls N (3)
    \\
    \\  In the chat, /help has the commands and keys, and /model connects other models (Claude, ChatGPT,
    \\  OpenRouter, Ollama, any compatible server). Zinc's own model answers when none was chosen; its
    \\  server is started when it is needed, and stays for the next chat (zn stop). Chats are kept in ~/.zinc/conversations.
    \\
    \\with -p
    \\  --output-format text|json|stream-json   the answer, one JSON object, or an event a line
    \\  --allowed-tools a,b                     only these tools, without a question; commands stay in the project
    \\  --no-tools   --cwd DIR                  without any; in another folder
    \\  --whole-machine                         commands run as you, anywhere on this computer, without a question
    \\                                          and without /undo: for a container or a machine to throw away
    \\  --timeout SEC   --max-turns N           an end after so long, or so many steps
    \\  The exit code is 0 when it answered. What nobody could allow is named at the end.
    \\
    \\the answer
    \\  --think auto|off|low|medium|high|xhigh|N   --system TEXT   --max-tokens N
    \\  --temp T   --top-p P   --top-k K   --presence P   --frequency P   --repetition R   --seed N
    \\  --prompt TEXT [--image FILE]   one plain answer, without tools; piped text is added to it
    \\
    \\what shows
    \\  --show-thinking   --no-color   --ascii-only | --no-ascii-only   --verbose
    \\
    \\without a server (any of these loads Zinc's own model in this program)
    \\  --local   --model DIR   --experts FILE|none   --mtp FILE   --spec N   --gpu auto|off|N
    \\  --threads N   --ctx N   --kv-nvfp4-after N|never   --ram N | --lite
    \\
;

pub const Opts = struct {
    dir: ?[]const u8 = null,
    experts: ?[]const u8 = null,
    gpu: gpu_opt.Spec = .{},
    threads: usize = 1,
    ctx: usize = 1 << 20, // a cap: KV grows as used
    ctx_given: bool = false, // --ctx: kept as given, even past what a RAM budget holds
    mtp: ?[]const u8 = null,
    spec: usize = 0,
    prompt: ?[]const u8 = null,
    first: ?[]const u8 = null, // a sentence alone: the first message
    then: ?[]const u8 = null, // the user's own, behind a first one that is ours
    first_ours: bool = false, // first is Zinc's own opening (learn), not typed
    then_ours: bool = false, // then likewise
    image: ?[]const u8 = null,
    system: ?[]const u8 = null,
    think: ?[]const u8 = null,
    temp: ?[]const u8 = null,
    top_p: ?[]const u8 = null,
    top_k: ?[]const u8 = null,
    presence: ?[]const u8 = null,
    frequency: ?[]const u8 = null,
    repetition: ?[]const u8 = null,
    seed: ?[]const u8 = null,
    max: ?[]const u8 = null,
    show_thinking: bool = false,
    whole_machine: bool = false, // commands run as the user, anywhere, without a question
    no_color: bool = false,
    ascii_only: bool = false,
    /// --local or an engine flag: load the model in this process
    local: bool = false,
    /// --model, --experts or --mtp: which model; the server is started with it
    named: bool = false,
    /// --resume [ID]: continue a saved conversation ("": the latest)
    resume_id: ?[]const u8 = null,
    go_on: bool = false, // -c: this folder's last conversation
    use: ?[]const u8 = null, // --use NAME: who answers this time; what the user chose stays
    restart_mode: ?[]const u8 = null, // --restart-mode: the mode /restart kept, for this program
    restart_learn: bool = false, // --restart-learn: /restart kept a `zinc learn` chat, for this program
    restart_handover: bool = false, // --restart-handover: this program was exec'd over a chat (restart.zig)
    helper: ?[]const u8 = null, // --helper NAME: a stronger one to ask when stuck
    helper_calls: usize = 3,
    /// Headless (harness-only): --output-format text|json|stream-json.
    out_format: headless_zig.Format = .text,
    /// --max-turns N (0: the loop default, 8 steps)
    max_turns: usize = 0,
    /// --allowed-tools a,b (null: every registered tool; "" the empty list: none)
    allowed_tools: ?[]const u8 = null,
    /// --cwd DIR: the directory instructions load from (absolute path); null: the cwd
    cwd: ?[]const u8 = null,
    /// --timeout SEC (fraction allowed; 0: no timeout)
    timeout_s: f64 = 0,
    /// --no-tools: offer no built-ins (headless only)
    no_tools: bool = false,
    /// `-p` (not `--prompt`): the headless tool-loop task; `--prompt` stays a
    /// plain one-shot.
    via_dash_p: bool = false,
    /// `zn host`'s child: a lasting chat with no terminal, driven through the
    /// loopback remote server (`zn host` passes requests through to it).
    host_child: bool = false,
    /// `zinc learn` (commands/learn): teaching instructions in the system prompt,
    /// and the folder it works in counts as its project (chat_context.openProject).
    learn: bool = false,
    learn_text: ?[]const u8 = null,
};

/// The flag parseArgs stopped at, and its value.
pub var fault: struct { flag: []const u8 = "", v: ?[]const u8 = null } = .{};

pub fn parseArgs(io: std.Io, home: []const u8, args: []const []const u8) ?Opts {
    const saved = wizard.loadDeviceConfig(io, home);
    var o: Opts = .{ .threads = @import("../../../operating_systems/os.zig").defaultThreads(), .ascii_only = saved.ascii_only };
    if (saved.ctx > 0) o.ctx = saved.ctx;
    o.gpu = @import("../../setup/gpu_saved.zig").spec(&saved);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        fault = .{ .flag = a, .v = if (i + 1 < args.len) args[i + 1] else null };
        const flags = .{ .{ "--show-thinking", "show_thinking" }, .{ "--no-color", "no_color" }, .{ "--ascii-only", "ascii_only" }, .{ "--local", "local" }, .{ "--no-tools", "no_tools" }, .{ "--whole-machine", "whole_machine" }, .{ "--host-child", "host_child" }, .{ "--restart-learn", "restart_learn" }, .{ "--restart-handover", "restart_handover" } };
        var hit = false;
        inline for (flags) |f| if (std.mem.eql(u8, a, f[0])) {
            @field(o, f[1]) = true;
            hit = true;
        };
        if (std.mem.eql(u8, a, "--verbose")) {
            ui.verbose_flag = true;
            hit = true;
        }
        if (std.mem.eql(u8, a, "--no-ascii-only")) {
            o.ascii_only = false;
            hit = true;
        }
        if (hit) continue;
        if (std.mem.eql(u8, a, "-c") or std.mem.eql(u8, a, "--continue")) {
            o.go_on = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--resume")) { // its ID is optional
            const has_id = i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-") and !@import("../names.zig").sentence(args[i + 1]);
            o.resume_id = if (has_id) args[i + 1] else "";
            i += @intFromBool(has_id);
            continue;
        }
        if (std.mem.eql(u8, a, "-p")) { // -p TEXT: one task and exit; -p - reads stdin
            if (i + 1 >= args.len) return null;
            i += 1;
            o.prompt = args[i];
            o.via_dash_p = true;
            continue;
        }
        if (o.first == null and @import("../names.zig").sentence(a)) {
            o.first = a;
            continue;
        }
        if (i + 1 >= args.len) return null;
        i += 1;
        const v = args[i];
        if (std.mem.eql(u8, a, "--output-format")) {
            o.out_format = headless_zig.parseFormat(v) orelse return null;
            continue;
        }
        if (std.mem.eql(u8, a, "--max-turns")) {
            o.max_turns = std.fmt.parseInt(usize, v, 10) catch return null;
            continue;
        }
        if (std.mem.eql(u8, a, "--helper-calls")) {
            o.helper_calls = std.fmt.parseInt(usize, v, 10) catch return null;
            continue;
        }
        if (std.mem.eql(u8, a, "--allowed-tools")) {
            o.allowed_tools = v;
            continue;
        }
        if (std.mem.eql(u8, a, "--cwd")) {
            o.cwd = v;
            continue;
        }
        if (std.mem.eql(u8, a, "--timeout")) {
            o.timeout_s = std.fmt.parseFloat(f64, v) catch return null;
            if (!std.math.isFinite(o.timeout_s) or o.timeout_s < 0) return null; // would mean no deadline
            continue;
        }
        const strs = .{
            .{ "--model", "dir" },             .{ "--experts", "experts" },           .{ "--mtp", "mtp" },           .{ "--prompt", "prompt" },
            .{ "--image", "image" },           .{ "--system", "system" },             .{ "--think", "think" },       .{ "--temp", "temp" },
            .{ "--top-p", "top_p" },           .{ "--top-k", "top_k" },               .{ "--presence", "presence" }, .{ "--frequency", "frequency" },
            .{ "--repetition", "repetition" }, .{ "--seed", "seed" },                 .{ "--max-tokens", "max" },    .{ "--use", "use" },
            .{ "--helper", "helper" },         .{ "--restart-mode", "restart_mode" },
        };
        inline for (strs) |f| if (std.mem.eql(u8, a, f[0])) {
            @field(o, f[1]) = v;
            hit = true;
        };
        if (hit) {
            if (std.mem.eql(u8, a, "--model") or std.mem.eql(u8, a, "--experts") or std.mem.eql(u8, a, "--mtp")) o.named = true;
            continue;
        }
        o.local = true; // the rest configure the engine
        if (std.mem.eql(u8, a, "--gpu")) o.gpu = gpu_opt.Spec.parse(v) orelse return null else if (std.mem.eql(u8, a, "--threads")) o.threads = @max(1, std.fmt.parseInt(usize, v, 10) catch return null) else if (std.mem.eql(u8, a, "--ctx")) {
            o.ctx = std.fmt.parseInt(usize, v, 10) catch return null;
            o.ctx_given = true;
        } else if (std.mem.eql(u8, a, "--kv-nvfp4-after")) engine.kv_room.nvfp4_after = engine.kv_room.parseAfter(v) orelse return null else if (std.mem.eql(u8, a, "--kv")) engine.kv_room.start_codec = engine.kv_room.codecOf(v) orelse return null else if (std.mem.eql(u8, a, "--spec")) o.spec = std.fmt.parseInt(usize, v, 10) catch return null else return null;
    }
    if (o.via_dash_p and o.first != null) return null; // two messages: one is likely a mistyped ID
    if (o.restart_mode) |m| { // /restart's: the mode this chat had, for the new program
        var known = false;
        for ([_][]const u8{ "auto", "manual", "plan", "yolo" }) |k| known = known or std.mem.eql(u8, m, k);
        if (!known) return null;
    }
    if (o.restart_learn) o.learn = true; // /restart's: this program goes on as the learn chat it was
    return o;
}

/// Whether to read stdin to its end. With a task given (`told`), a program that started us may
/// have left its own socket open there, and never close it: that one is not waited for. A pipe
/// is, since `make | zinc -p "..."` can be quiet for long, but the user hears about it.
pub fn pipedIn(io: std.Io, told: bool, stderr: *std.Io.Writer) !bool {
    if (!told) return true;
    const kind = if (std.Io.File.stdin().stat(io)) |st| st.kind else |_| return true;
    if (kind == .unix_domain_socket) return term.arrives(0, 1000);
    if (term.arrives(0, 3000)) return true;
    try stderr.writeAll("zinc: waiting for the piped input to end (nothing to pipe? add </dev/null)\n");
    try stderr.flush();
    return true;
}

/// Who a chat begins with: the model the user chose last; Zinc's own, on its server; and with
/// neither the model nor a server on this computer, one of a provider that is connected.
pub const Start = enum { provider, server, start, step_in };

pub fn starts(chosen: bool, connected: bool, server_up: bool, model: bool) Start {
    if (chosen) return .provider;
    if (server_up) return .server;
    return if (connected and !model) .step_in else .start;
}

/// Where a `zn chat` invocation goes. `-p` is the headless task: a harness turn on the running
/// server (one model in RAM, not two; the terminal's tools in the project), or on one that is started
/// for it. `--local` and the engine's flags load the model in this process, without the project's
/// tools. `--prompt` and piped stdin are plain one-shots the server may answer; anything else is
/// interactive. run() acts on this: no dead decision function.
pub const Route = enum { headless_remote, headless_start, headless_local, one_shot_remote_or_local, interactive };

pub fn route(o: Opts, in_tty: bool, server_running: bool) Route {
    if (o.via_dash_p) return if (o.local) .headless_local else if (server_running) .headless_remote else .headless_start;
    if (o.prompt != null or !in_tty) return .one_shot_remote_or_local;
    return .interactive;
}
