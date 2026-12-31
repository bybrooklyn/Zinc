//! `zn chat`: an interactive chat REPL on one engine session (each turn prefills only what
//! is new), or one reply with --prompt or piped stdin.
const std = @import("std");
const libc = @import("../sys/pc.zig").c;
const config = @import("../config.zig");
const engine = @import("../engine/model.zig");
const bpe = @import("../tok/bpe.zig");
const wizard = @import("wizard.zig");
const gpu_opt = @import("gpu_opt.zig");
const load = @import("load.zig");
const ui = @import("../sys/ui.zig");
const startup_ui = @import("startup_ui.zig");
const serve = @import("serve.zig");
const Mtp = @import("gen.zig").Mtp;
const turn = @import("chat/turn.zig");
const repl = @import("chat/repl.zig");
const term = @import("chat/term.zig");
const loop = @import("chat/loop.zig");
const cmds = @import("chat/commands.zig");
const Remote = @import("chat/remote.zig").Remote;
const Who = @import("chat/who.zig").Who;
const running = @import("running.zig");
const autostart = @import("autostart.zig");
const other_pc = @import("chat/other_pc.zig");
const friendly = @import("friendly.zig");
const conv_setup = @import("conv_setup.zig");
const Store = @import("../server/conv_store.zig").Store;
const instructions_zig = @import("chat/instructions.zig");
const skills_zig = @import("chat/skills.zig");
const headless_zig = @import("chat/headless.zig");
const hc = @import("hclient.zig");
const tools_mod = @import("../tools/tools.zig");
const Project = tools_mod.project.Project;
const coder_zig = @import("chat/coder.zig");
const text_mod = @import("chat/text.zig");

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
};

/// The flag parseArgs stopped at, and its value.
var fault: struct { flag: []const u8 = "", v: ?[]const u8 = null } = .{};

fn parseArgs(io: std.Io, home: []const u8, args: []const []const u8) ?Opts {
    const saved = wizard.loadDeviceConfig(io, home);
    var o: Opts = .{ .threads = @import("../sys/os.zig").defaultThreads(), .ascii_only = saved.ascii_only };
    if (saved.ctx > 0) o.ctx = saved.ctx;
    o.gpu = @import("gpu_saved.zig").spec(&saved);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        fault = .{ .flag = a, .v = if (i + 1 < args.len) args[i + 1] else null };
        const flags = .{ .{ "--show-thinking", "show_thinking" }, .{ "--no-color", "no_color" }, .{ "--ascii-only", "ascii_only" }, .{ "--local", "local" }, .{ "--no-tools", "no_tools" }, .{ "--whole-machine", "whole_machine" } };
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
            const has_id = i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-") and !@import("names.zig").sentence(args[i + 1]);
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
        if (o.first == null and @import("names.zig").sentence(a)) {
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
            .{ "--model", "dir" },             .{ "--experts", "experts" }, .{ "--mtp", "mtp" },           .{ "--prompt", "prompt" },
            .{ "--image", "image" },           .{ "--system", "system" },   .{ "--think", "think" },       .{ "--temp", "temp" },
            .{ "--top-p", "top_p" },           .{ "--top-k", "top_k" },     .{ "--presence", "presence" }, .{ "--frequency", "frequency" },
            .{ "--repetition", "repetition" }, .{ "--seed", "seed" },       .{ "--max-tokens", "max" },    .{ "--use", "use" },
            .{ "--helper", "helper" },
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
    return o;
}

/// Whether to read stdin to its end. With a task given (`told`), a program that started us may
/// have left its own socket open there, and never close it: that one is not waited for. A pipe
/// is, since `make | zinc -p "..."` can be quiet for long, but the user hears about it.
fn pipedIn(io: std.Io, told: bool, stderr: *std.Io.Writer) !bool {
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
/// `zn chat` was typed: with Zinc's own model, whichever another chat had last. `zinc` goes on with that one.
pub var own_first: bool = false;

pub fn starts(chosen: bool, connected: bool, server_up: bool, model: bool) Start {
    if (chosen) return .provider;
    if (server_up) return .server;
    return if (connected and !model) .step_in else .start;
}

test "who a chat begins with" {
    try std.testing.expectEqual(Start.provider, starts(true, true, true, true));
    try std.testing.expectEqual(Start.server, starts(false, true, true, true));
    try std.testing.expectEqual(Start.start, starts(false, true, false, true)); // Zinc's own comes first
    try std.testing.expectEqual(Start.step_in, starts(false, true, false, false));
    try std.testing.expectEqual(Start.start, starts(false, false, false, false)); // setup is offered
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

test "remote -p: ignored flags are named; a bad --timeout is a usage error" {
    var o: Opts = .{ .threads = 1 };
    var buf: [160]u8 = undefined;
    try std.testing.expectEqualStrings("", remoteIgnored(o, &buf));
    o.seed = "1";
    o.image = "a.png";
    try std.testing.expectEqualStrings("--image, --seed", remoteIgnored(o, &buf));
    try std.testing.expect(remoteRefused(o) == null);
    o.max_turns = 3;
    try std.testing.expectEqualStrings("--max-turns", remoteRefused(o).?);
    o.allowed_tools = "x";
    try std.testing.expectEqualStrings("--allowed-tools", remoteRefused(o).?);
    for ([_][]const u8{ "-5", "nan", "inf" }) |bad| try std.testing.expect(parseArgs(std.testing.io, "/nonexistent", &.{ "--timeout", bad }) == null);
    try std.testing.expectEqual(@as(f64, 2.5), parseArgs(std.testing.io, "/nonexistent", &.{ "--timeout", "2.5" }).?.timeout_s);
}

test "audit2: -p uses a running server as a harness turn, else starts one; the project is only there with a server" {
    var o: Opts = .{};
    try std.testing.expectEqual(Route.interactive, route(o, true, false));
    try std.testing.expectEqual(Route.one_shot_remote_or_local, route(o, false, true));
    o.prompt = "hi";
    try std.testing.expectEqual(Route.one_shot_remote_or_local, route(o, true, true)); // --prompt: server OK, plain
    try std.testing.expectEqual(Route.one_shot_remote_or_local, route(o, true, false));
    o.via_dash_p = true;
    try std.testing.expectEqual(Route.headless_remote, route(o, true, true)); // -p with a server: harness turn on it
    try std.testing.expectEqual(Route.headless_start, route(o, false, false)); // -p alone
    try std.testing.expectEqual(Route.headless_remote, route(o, false, true));
    o.prompt = "-";
    try std.testing.expectEqual(Route.headless_remote, route(o, false, true));
    o.local = true;
    try std.testing.expectEqual(Route.headless_local, route(o, false, true)); // --local wins over the server
}

/// Token savings being compared (Zinc-Bench), off unless the variable is set.
fn onTrial() void {
    const kb = struct {
        fn of(name: [*:0]const u8) ?usize {
            const v = libc.getenv(name) orelse return null;
            const n = std.fmt.parseInt(usize, std.mem.span(v), 10) catch return null;
            return std.math.clamp(n, 1, 48) << 10;
        }
    };
    if (libc.getenv("ZINC_TRY_REPEATS") != null) @import("chat/convo.zig").Convo.skip_repeats = true;
    if (kb.of("ZINC_TRY_SEARCH_KB")) |n| @import("../tools/search_out.zig").most = n;
    if (kb.of("ZINC_TRY_READ_KB")) |n| @import("../tools/project.zig").read_bytes = n;
}

pub fn run(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !u8 {
    // a chat of another folder was picked at the start: on to it, once all of this one is put away
    defer if (@import("chat/start.zig").then) |*t| {
        stdout.flush() catch {};
        t.go(gpa, args);
        stderr.print("zinc: it could not start in {s}\n", .{std.mem.sliceTo(&t.folder, 0)}) catch {};
        stderr.flush() catch {};
    };
    // Ctrl+C during load/generation: clean stop (exit 130), no stack trace; a second
    // Ctrl+C exits at once (sys/shutdown.zig's watchdog). Installed early so the
    // model load below is covered too; the REPL's raw-mode editor handles its own.
    @import("../sys/shutdown.zig").install() catch {};
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home = @import("../config.zig").homeDir();
    onTrial();
    var o = parseArgs(io, home, args) orelse {
        const cli_io = @import("cli_io.zig");
        for (args) |a| if (cli_io.wantsHelp(a)) return cli_io.badFlag(stdout, "chat", a, usage_text);
        for ([_][]const u8{ "--show-thinking", "--no-color", "--ascii-only", "--local", "--no-tools", "--whole-machine", "--verbose", "--no-ascii-only", "--resume", "-p", "--output-format", "--max-turns", "--use", "--helper", "--helper-calls", "--allowed-tools", "--cwd", "--timeout", "--model", "--experts", "--mtp", "--prompt", "--image", "--system", "--think", "--temp", "--top-p", "--top-k", "--presence", "--frequency", "--repetition", "--seed", "--max-tokens", "--gpu", "--threads", "--ctx", "--kv-nvfp4-after", "--kv", "--spec" }) |k| if (std.mem.eql(u8, fault.flag, k)) return cli_io.badValue(stderr, "chat", k, fault.v);
        if (std.mem.startsWith(u8, fault.flag, "-")) return cli_io.badFlag(stderr, "chat", fault.flag, "`zinc --help` lists them\n");
        try stderr.print("zinc: put a first message in quotes: zinc \"{s} ...\"\n", .{fault.flag});
        try stderr.flush();
        return @backingInt(config.ExitCode.usage);
    };
    if (o.cwd) |d| { // (without it -p would work with no project, and say nothing)
        if (std.Io.Dir.cwd().openDir(io, d, .{})) |dir| dir.close(io) else |_| {
            try stderr.print("zinc: no folder {s}\n", .{d});
            try stderr.flush();
            return @backingInt(config.ExitCode.usage);
        }
    }
    const in_tty = term.isTty(0);
    const out_tty = term.isTty(1);
    const headless = o.via_dash_p; // -p only: --prompt stays a plain one-shot
    const one_shot = o.prompt != null or !in_tty;
    // one task with a model named loads it in this process, as ever; a chat has its server
    if (o.named and one_shot) o.local = true;
    if (o.named and !o.local) try absolute(io, arena, &o);
    if (!one_shot and !out_tty) {
        try stderr.writeAll("zinc: stdout is not a terminal; give --prompt or pipe the message in\n");
        try stderr.flush();
        return @backingInt(config.ExitCode.usage);
    }
    // one-shot: only the reply on stdout; loading chatter and the status line on stderr
    ui.force_ascii = o.ascii_only;
    ui.no_color = o.no_color;
    var filt: startup_ui.Filter = undefined;
    var filt_buf: [1024]u8 = undefined;
    filt.init(if (one_shot) stderr else stdout, if (one_shot) 2 else 1, &filt_buf);
    const log = filt.writer();
    var message: []const u8 = o.prompt orelse o.first orelse "";
    var piped_in: []const u8 = "";
    if (!in_tty and !std.mem.eql(u8, message, "-") and try pipedIn(io, message.len > 0, stderr)) { // -p -: stdin is the prompt (headless reads it)
        var buf: [4096]u8 = undefined;
        var r = std.Io.File.stdin().reader(io, &buf);
        const piped = try r.interface.allocRemaining(arena, .limited(64 << 20));
        const p = std.mem.trim(u8, piped, " \t\r\n");
        if (p.len > 0 and message.len > 0) {
            message = try std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ message, p });
            piped_in = p;
        } else if (p.len > 0) message = p;
    }
    if (one_shot and std.mem.trim(u8, message, " \t\r\n").len == 0 and !std.mem.eql(u8, message, "-")) {
        try stderr.writeAll(if (headless) "zinc: -p needs a task: zinc -p \"fix the tests\"\n" else "zinc needs a terminal. For one task without it: zinc -p \"fix the tests\"\n");
        try stderr.flush();
        return @backingInt(config.ExitCode.usage);
    }
    var ctx: Ctx = .{ .io = io, .gpa = gpa, .arena = arena, .home = home, .o = o, .one_shot = one_shot, .out_tty = out_tty, .message = message, .piped = piped_in, .stdout = stdout, .stderr = stderr };
    var target = running.target(io, arena, home);
    var server_up = !o.local and running.probe(arena, target.port) != null;
    if (!o.local) @import("chat/here.zig").at(io, target.port);
    // the models of others that the user connected (/providers)
    var who: Who = undefined;
    if (!o.local) {
        try who.init(gpa, io, try std.fmt.allocPrint(arena, "{s}/{s}", .{ home, config.dataDirName(io, home) }));
        ctx.who = &who;
    }
    const asked = !o.local;
    defer if (asked) who.deinit();
    const have_model = o.dir != null or friendly.modelPresent(io, load.defaultModelDir(io, arena, home) catch "");
    if (!o.local) {
        who.installed = have_model;
        who.local = have_model;
        who.small = engine.ram_budget.picked;
    }
    // a chat that goes on has a model of its own
    var main: ?[]const u8 = if (o.local or o.named or (own_first and (have_model or server_up))) null else who.s.d.main;
    if (!o.local and !o.named and o.use == null and (o.go_on or o.resume_id != null)) {
        const data = try std.fmt.allocPrint(arena, "{s}/{s}", .{ home, config.dataDirName(io, home) });
        var st: Store = .{ .io = io, .dir = try Store.defaultDir(arena, io, home) };
        if (try @import("chat/own_model.zig").asked(arena, io, &st, try std.fmt.allocPrint(arena, "{s}/last.json", .{data}), o.resume_id, o.cwd orelse ".")) |by| {
            if (by.len == 0) main = null else if (@import("chat/sub_model.zig").learn(&who, arena, by, asked_stop) catch false) main = by else if (one_shot) {
                // (nobody is here to see that another one goes on with it, at another price)
                try stderr.print("zinc: {s} answered in this chat, and cannot be reached now. --use NAME goes on with another model.\n", .{by});
                try stderr.flush();
                return @backingInt(config.ExitCode.usage);
            }
        }
    }
    if (o.use) |want| {
        const no = if (o.local or o.named) "--use is for a chat on the server or with a provider's model, not with --local, --model, --experts or --mtp" else try useThis(arena, &who, want, &main);
        if (no) |s| {
            try stderr.print("zinc: {s}\n", .{s});
            try stderr.flush();
            return @backingInt(config.ExitCode.usage);
        }
        who.fixed = o.go_on or o.resume_id != null;
    }
    if (o.helper) |want| {
        var by: ?[]const u8 = null;
        if (try useThis(arena, &who, want, &by) != null or by == null) {
            try stderr.print("zinc: --helper: no connected model is called \"{s}\". /model lists them.\n", .{want});
            try stderr.flush();
            return @backingInt(config.ExitCode.usage);
        }
        who.run_helper = by;
        who.helper_left = o.helper_calls;
    }
    if (!o.local and !o.named and other_pc.on(&who)) {
        // Zinc's own model is on another computer: that way is opened when it is the one that answers
        who.installed = true;
        server_up = false;
        if (main == null) switch (try other_pc.begin(&who, if (term.isTty(2)) stderr else null, one_shot)) {
            .up => {
                target.port = who.tunnel.?.here;
                @import("chat/here.zig").at(io, target.port);
                target.key = null;
                server_up = true;
            },
            else => |e| {
                if (@import("../sys/shutdown.zig").requested()) return 130;
                if (one_shot) {
                    try stderr.print("zinc: {s}{s}\n", .{ who.why, if (e == .stopped) " Start it there with zn serve." else "" });
                    try stderr.flush();
                    return @backingInt(config.ExitCode.refused_resource);
                }
                ctx.asks = e == .stopped;
                return remote(ctx, target, false);
            },
        };
    }
    if (!o.local) switch (starts(main != null, who.fallback() != null, server_up, have_model)) {
        .provider => return ctx.elsewhere(target, server_up, main.?),
        .step_in => {
            who.steps_in = true;
            return ctx.elsewhere(target, false, who.fallback().?);
        },
        .server, .start => {},
    };
    if (o.named and !o.local) {
        if (server_up) {
            const theirs = if (Remote.init(gpa, arena, target.port, target.key)) |r| r.model_path else |_| "";
            if (o.dir) |d| if (theirs.len > 0 and !sameDir(io, arena, d, theirs)) {
                try stderr.print("zinc: a server with another model runs ({s}). zn stop, then run this again, or add --local for a chat without tools.\n", .{load.modelName(theirs)});
                try stderr.flush();
                return @backingInt(config.ExitCode.usage);
            };
            if (o.experts != null or o.mtp != null) {
                try stderr.writeAll("zinc: a server already runs and keeps its experts and draft head; zn stop, then run this again to use yours.\n");
                try stderr.flush();
            }
        }
        @import("chat/begin.zig").serve_args = try serveArgs(arena, o);
    }
    // (with little RAM the server takes a small budget by itself: main.zig, autoLite)
    switch (route(o, in_tty, server_up)) {
        .headless_remote => {
            if (ui.verbose_flag) try log.writeAll("zinc: -p runs on the running server\n");
            try log.flush();
            return remoteHeadless(ctx, target);
        },
        .headless_local => {
            try log.writeAll("zinc: --local: the model is loaded for this task\n");
            try log.flush();
        },
        .headless_start, .one_shot_remote_or_local, .interactive => {
            if (!o.local) {
                if (server_up) return remote(ctx, target, true);
                if (o.dir == null and !one_shot) switch (try @import("first_start.zig").run(io, arena, home, ctx.who, stdout)) {
                    .ready => {},
                    .code => |code| return code,
                    .models => {
                        ctx.o.then = o.first;
                        ctx.o.first = "/providers";
                        return remote(ctx, target, false);
                    },
                };
                if (!one_shot) { // the chat stands at once, and the model comes up behind it
                    ctx.own_start = if (own_first and !o.named) .ask else .now;
                    return remote(ctx, target, false);
                }
                const model_dir_auto = o.dir orelse (load.defaultModelDir(io, arena, home) catch null);
                if (model_dir_auto) |md| {
                    if (have_model) {
                        try stderr.writeAll("zinc: starting Zinc's server. It stays for the next task and ends when unused.\n");
                        try stderr.flush();
                    }
                    var why: []const u8 = "";
                    var b: [256]u8 = undefined;
                    var none: std.Io.Writer.Discarding = .init(&b); // (the reason is said, not the end of a log)
                    if (try autostart.ensureServer(io, arena, home, target, md, if (ui.verbose_flag) log else &none.writer, stderr, .{ .why = &why })) {
                        if (running.probe(arena, target.port) != null) return if (headless) remoteHeadless(ctx, target) else remote(ctx, target, true);
                    } else {
                        who.why = try @import("chat/own_start.zig").sentence(arena, who.ownName(), why);
                        if (who.fallback()) |n| { // somebody else can answer
                            who.steps_in = true;
                            ctx.unwell = who.why;
                            return ctx.elsewhere(target, false, n);
                        }
                        return @backingInt(config.ExitCode.refused_resource);
                    }
                }
                try log.writeAll("zinc: no server running; loading the model in this process\n");
                try log.flush();
            }
        },
    }

    const model_dir = o.dir orelse try load.defaultModelDir(io, arena, home);
    engine.placement.want.ctx = o.ctx;
    engine.kv_room.pickStart(o.gpu.mode != .off);
    engine.placement_shared.look(o.gpu.mode != .off, o.gpu.wanted());
    if (engine.kv_room.start_codec) |sc| engine.placement.want.kv = switch (sc) {
        .bf16 => .bf16,
        .nvfp4 => .nvfp4,
        .int8 => .int8,
    };
    engine.startup.begin();
    var ckpt: engine.Checkpoint = undefined;
    var model = load.model(io, gpa, arena, model_dir, &ckpt, log) catch |e| {
        try log.flush();
        if (e != error.FileNotFound) { // (that is told already)
            _ = friendly.explain(stderr, e, engine.diag.last, model_dir) catch {};
            try stderr.writeAll("zinc: run `zn doctor` to see what to fix\n");
        }
        try stderr.flush();
        return @backingInt(config.ExitCode.pack_invalid);
    };
    defer ckpt.deinit();
    filt.facts.model = load.modelName(model_dir);
    filt.facts.model_bytes = ckpt.file_bytes;
    filt.facts.cpu = @import("perf_env.zig").cpuName(arena, io);
    defer model.deinit();
    defer @import("../engine/xtier.zig").stop(); // its driver ends before the unmap (after warm.stop)
    defer engine.warm.stop(); // before the mappings go
    engine.startup.mark("model");
    load.background = true;
    engine.warm.quiet = true; // a line would land in the middle of the display
    const xbytes = load.useExperts(io, arena, &ckpt, &model, o.experts, log) catch |e| {
        try log.flush();
        _ = friendly.explain(stderr, e, engine.diag.last, model_dir) catch {};
        try stderr.writeAll("zinc: run `zn doctor` to see what to fix\n");
        try stderr.flush();
        return @backingInt(config.ExitCode.pack_invalid);
    };
    engine.startup.mark("experts");
    // under a RAM budget (zn chat runs local then) the context is what its KV share holds
    const fit = engine.kv_room.budgetFit(&model);
    const ctx_cap = engine.kv_room.contextCap(o.ctx, o.ctx_given, fit);
    engine.placement.want.ctx = ctx_cap; // before the GPU plan
    @import("../server/friendly_err.zig").ctx_from_ram = fit != null and !o.ctx_given and ctx_cap == fit.?;
    const pool = try engine.Pool.create(gpa, io, o.threads);
    defer pool.destroy();
    var session = try engine.Session.init(gpa, &model, pool);
    defer session.deinit();
    session.max_context = ctx_cap;
    defer session.saveConv();
    var seed_bytes: [8]u8 = undefined;
    io.random(&seed_bytes);
    session.prng = .init(@bitCast(seed_bytes));
    const gpu = gpu_opt.setup(gpa, &model, o.gpu, log) catch return @backingInt(config.ExitCode.usage);
    defer if (gpu) |g| g.deinit();
    // a /load-ed or repeated long conversation comes back from disk; this one goes there at exit
    // (keyed after the GPU setup: the trunk's precision is part of the key)
    session.conv = try conv_setup.store(io, arena, gpa, home, try conv_setup.variant(&ckpt, &model, xbytes orelse &.{}), null);
    if (!o.ctx_given) if (engine.kv_room.budgetFit(&model)) |f2| {
        session.max_context = engine.kv_room.contextCap(o.ctx, false, f2);
    };
    engine.warm.start();
    session.st.gpu = gpu;
    model.preload(gpu);
    const dev = gpu_opt.devstep(gpa, gpu, &model, log);
    defer if (dev) |d| d.deinit();
    filt.finish();
    session.st.dev = dev;
    session.st.trunk = dev;
    const tok_json = load.modelFile(io, arena, model_dir, &ckpt, &.{ "tokenizer.json", "tokenizer-compat/tokenizer.json" }) orelse {
        try log.print("zinc: no tokenizer.json in '{s}': the checkpoint is incomplete; re-download it with `zn pull --run` (or `zn setup`), then `zn doctor`\n", .{model_dir});
        try log.flush();
        _ = friendly.explain(stderr, error.FileNotFound, engine.diag.last, model_dir) catch {};
        try stderr.flush();
        return @backingInt(config.ExitCode.pack_invalid);
    };
    var tok = try bpe.Tokenizer.loadHuggingFaceJson(arena, tok_json);
    var mtp: Mtp = .{};
    defer mtp.deinit(gpa);
    if (o.mtp) |path| {
        session.speculative = mtp.load(io, gpa, &model, pool, gpu, path, o.spec, &tok) catch |e| {
            try log.print("zinc: cannot load MTP head '{s}': {s} ({s})\n", .{ path, @errorName(e), engine.diag.last });
            try log.flush();
            _ = friendly.explain(stderr, e, engine.diag.last, path) catch {};
            try stderr.writeAll("zinc: run `zn doctor` to see what to fix\n");
            try stderr.flush();
            return @backingInt(config.ExitCode.pack_invalid);
        };
    } else if (o.spec > 0) session.lookup = try engine.spec.Lookup.init(gpa, o.spec, .{});
    engine.startup.mark("mtp");

    var vis: ?engine.vision.Vision = null;
    const cfg_json = load.modelFile(io, arena, model_dir, &ckpt, &.{"config.json"}) orelse "{}";
    if (std.json.parseFromSliceLeaky(std.json.Value, arena, cfg_json, .{}) catch null) |root| {
        if (engine.vision.VConfig.parse(root)) |vc| vis = engine.vision.Vision.init(arena, &ckpt, vc) catch null;
    }
    engine.startup.mark("vision");
    engine.startup.report(log);

    var eng: turn.Engine = .{
        .gpa = gpa,
        .session = &session,
        .tok = &tok,
        .vision = if (vis) |*v| v else null,
        .pool = pool,
        .params = serve.sampleDefaults(arena, load.modelFile(io, arena, model_dir, &ckpt, &.{"generation_config.json"})),
        .ascii_only = o.ascii_only,
    };
    if (libc.getenv("ZINC_CHAT_MARKS")) |v| eng.keep = std.fmt.parseInt(usize, std.mem.span(v), 10) catch 3;
    defer eng.deinit();
    var c = ctx.chat(.{ .local = &eng });
    defer c.deinit();
    c.info = .{
        .model = if (one_shot) model_dir else load.modelName(std.Io.Dir.cwd().realPathFileAlloc(io, model_dir, arena) catch model_dir),
        .experts = if (load.isPackage(&ckpt)) "from the package" else if (xbytes != null) load.expertsPath(io, arena, o.experts) orelse "?" else "none (BF16)",
        .trunk = if (gpu == null) "CPU" else if (dev != null) "GPU (resident decode)" else "GPU (per-matvec)",
        .mtp = o.mtp != null,
    };
    if (headless) {
        // -p with no server: one task on the local engine with zn's tools
        // (agent_turn.zig); --output-format honored. With a server, run()
        // routed to remoteHeadless above and never loads a model here.
        return ctx.driveHeadless(&c, &eng, &tok, &model);
    }
    return ctx.drive(&c);
}

/// What the local and the remote chat share.
pub const Ctx = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    home: []const u8,
    o: Opts,
    one_shot: bool,
    out_tty: bool,
    message: []const u8,
    piped: []const u8 = "", // what of it came from a pipe beside the task: a program's words
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    who: ?*Who = null,
    unwell: []const u8 = "", // why Zinc's own model did not start, and somebody else answers
    asks: bool = false, // whether Zinc's server is started on the user's other computer, first of all
    own_start: @import("chat/begin.zig").How = .no,
    grounds: bool = true, // tools also in a folder that is no project (chat/ground.zig); never for another program
    input: ?std.Io.File = null, // instead of stdin (tests)

    /// -p's task; `-p -`: all of the input.
    fn task(x: Ctx) ![]const u8 {
        if (!std.mem.eql(u8, x.message, "-")) return std.mem.trim(u8, x.message, " \t\r\n");
        var buf: [4096]u8 = undefined;
        var r = (x.input orelse std.Io.File.stdin()).reader(x.io, &buf);
        return std.mem.trim(u8, try r.interface.allocRemaining(x.arena, .limited(64 << 20)), " \t\r\n");
    }

    const no_task = "zinc: no task: the input is empty\n";

    /// A provider's model answers (and Zinc's server, when it runs, is there to change to).
    fn elsewhere(x: Ctx, t: running.Target, server_up: bool, name: []const u8) !u8 {
        defer x.stderr.flush() catch {}; // (what it says before it gives up)
        x.who.?.begin = name;
        if (!x.o.via_dash_p) return remote(x, t, server_up);
        var k: coder_zig.Coder = undefined;
        if (!try x.openProject(&k)) {
            try x.stderr.writeAll("zinc: -p with a provider's model needs Zinc's tools. They are switched off in the settings, or the folder cannot be opened.\n");
            return @backingInt(config.ExitCode.usage);
        }
        defer k.deinit();
        return projectHeadless(x, t, &k, server_up);
    }

    /// The server's Remote, or an empty one for a chat without it; who else can answer stands in it.
    fn link(x: Ctx, t: running.Target, server_up: bool, root: []const u8) !Remote {
        const pc = if (x.who) |w| !x.o.named and other_pc.on(w) else false;
        var r: Remote = if (server_up and !pc) try .init(x.gpa, x.arena, t.port, t.key) else .{ .gpa = x.gpa, .port = 0 };
        r.patience_ms = 90_000;
        const w = x.who orelse return r;
        w.root = root;
        if (server_up and !pc) w.found(&r, try modelLabel(x.arena, t.port, r.model_path));
        r.who = w;
        other_pc.suit(w, &r);
        if (pc) _ = try other_pc.adopt(w, &r);
        if (w.begin) |n| w.answers(&r, try w.conn(n));
        return r;
    }

    pub fn chat(x: Ctx, b: repl.Backend) repl.Chat {
        var c = repl.Chat.init(x.gpa, x.io, b, x.stdout, !x.o.no_color and term.fancy(1));
        if (x.one_shot) { // only the reply on stdout
            c.log = x.stderr;
            c.log_color = false;
        }
        c.first = x.o.first orelse "";
        c.then = x.o.then orelse "";
        c.asks = x.asks;
        c.own_start = x.own_start;
        if (x.o.via_dash_p) c.by = .script;
        c.pasted.note(x.gpa, &.{x.piped}) catch {};
        c.disp.show_thinking = x.o.show_thinking;
        c.disp.width = if (x.out_tty) term.width(1) else 80;
        c.disp.tty = x.out_tty;
        const s = @import("../server/settings_api.zig").load(x.arena, x.io, x.home);
        if (!x.one_shot) if (@import("../tok/think_level.zig").parse(s.thinking)) |l| {
            c.convo.think = l;
        };
        c.notify = s.chat.notify;
        c.awake.wanted = s.chat.awake;
        c.opens_in = .of(s.chat.editor);
        c.own_screen = !std.mem.eql(u8, s.chat.screen, "terminal");
        c.own_always = std.mem.eql(u8, s.chat.own, "always");
        c.home = x.home;
        c.remote_want = repl.RemoteMode.of(s.chat.remote);
        c.aside_note = s.chat.note;
        c.memory = .{ .gpa = x.gpa, .io = x.io, .on = s.chat.memory, .base = std.fmt.allocPrint(x.arena, "{s}/{s}/memory", .{ x.home, config.dataDirName(x.io, x.home) }) catch return c };
        if (!x.one_shot and std.mem.eql(u8, s.chat.thinking, "all")) c.disp.show_thinking = true;
        if (std.mem.eql(u8, s.chat.thinking, "line")) c.disp.rows_shown = 0;
        c.audit.model = s.superverify.model;
        c.skills = skills_zig.find(x.arena, x.io, config.userHome(x.home), x.o.cwd orelse ".") catch .{};
        // saved with the server's conversations (not plain one-shot replies)
        if (!x.one_shot or x.o.resume_id != null or x.o.go_on or (x.o.via_dash_p and b == .remote)) if (x.arena.create(Store)) |st| {
            st.* = .{ .io = x.io, .dir = Store.defaultDir(x.arena, x.io, x.home) catch return c, .sync = false };
            c.store = st;
            if (x.arena.create(@import("../sys/pen.zig").Pen)) |p| {
                p.* = .{ .gpa = x.gpa, .io = x.io };
                st.pen = p;
                if (x.who) |w| w.pen = p;
            } else |_| {}
            c.last_file = std.fmt.allocPrint(x.arena, "{s}/{s}/last.json", .{ x.home, config.dataDirName(x.io, x.home) }) catch "";
        } else |_| {};
        return c;
    }

    /// The folder to work in (--cwd, else where zn was started) as a project, or false: HOME
    /// and what is above it are not one, and the saved switch for tools counts here too.
    pub fn openProject(x: Ctx, k: *coder_zig.Coder) !bool {
        if (!headless_zig.useSavedTools(x.io, x.home) and !(x.o.via_dash_p and x.o.allowed_tools != null)) return false;
        k.* = .{ .project = Project.onHeap(x.gpa, x.io, x.o.cwd orelse ".") catch return false, .mode = tools_mod.settings.get().mode };
        k.home = std.Io.Dir.cwd().realPathFileAlloc(x.io, config.userHome(x.home), x.arena) catch config.userHome(x.home);
        const stand = if (x.grounds and !x.o.whole_machine) try @import("chat/near.zig").look(x.arena, x.io, k.project.root, k.home) else @import("chat/near.zig").Stand{ .ground = false };
        if (stand.ground) {
            k.ground = try x.arena.create(@import("chat/ground.zig").Ground);
            k.ground.?.* = .init(x.gpa, k.project.root, stand);
        }
        if (stand.ground or x.o.whole_machine or coder_zig.isProject(k.project.root, config.userHome(x.home))) {
            if (!stand.ground and !x.o.whole_machine) @import("../tools/on_path.zig").guard(k.project.root);
            if (!stand.ground) k.held = @import("../tools/held.zig").Held.from(x.io, k.project.dir, k.project.root); // a chat in a folder above can put a link in its place
            const undo = &k.project.undo;
            undo.base = try std.fmt.allocPrint(x.arena, "{s}/{s}/undo", .{ x.home, config.dataDirName(x.io, x.home) });
            undo.home = config.userHome(x.home);
            @import("../tools/undo.zig").sweep(x.gpa, x.io, undo.base, Store.defaultDir(x.arena, x.io, x.home) catch "", std.Io.Clock.real.now(x.io).nanoseconds) catch {};
            k.allow_file = try std.fmt.allocPrint(x.arena, "{s}/{s}/allowed.json", .{ x.home, config.dataDirName(x.io, x.home) });
            // commands only in the sandbox; their HOME (build caches) is kept beside zn's own data
            k.whole = x.o.whole_machine and @import("builtin").os.tag != .windows;
            if (k.whole) k.mode = .auto;
            // in a container none of the user's own logins stand, and a file that a task is about can look like one
            if (k.whole and coder_zig.contained(x.io)) @import("providers/hold.zig").off = true;
            const why = if (k.whole) null else @import("../tools/shell.zig").check(x.gpa, x.io);
            if (why) |w| k.no_run = if (@import("builtin").os.tag != .linux) w else try std.fmt.allocPrint(x.arena, "Commands are off: they cannot be kept to the project here ({s}). `zn doctor` says what to do", .{w});
            if (why == null) {
                const dir = try std.fmt.allocPrint(x.arena, "{s}/{s}/cache", .{ x.home, config.dataDirName(x.io, x.home) });
                k.cache = try std.fmt.allocPrint(x.arena, "{s}/run-home", .{dir});
                k.own_dirs = try x.arena.dupe([]const u8, &.{ try std.fmt.allocPrint(x.arena, "{s}/run-tmp", .{dir}), k.cache.? });
                k.lsp = @import("../server/settings_api.zig").load(x.arena, x.io, x.home).chat.lsp;
                k.tmp = try coder_zig.ownTmp(x.arena, x.io, try std.fmt.allocPrint(x.arena, "{s}/run-tmp", .{dir}));
                const jobs = try x.arena.create(@import("../tools/jobs.zig").Jobs);
                jobs.* = .{ .gpa = x.gpa, .io = x.io };
                k.jobs = jobs;
                const own = try std.fmt.allocPrint(x.arena, "{s}/{s}/plugins", .{ x.home, config.dataDirName(x.io, x.home) });
                k.plugins = @import("chat/plugins.zig").find(x.arena, x.io, own, k.project.root, k.allow_file, &coder_zig.taken) catch .{};
            }
            return true;
        }
        k.project.free();
        return false;
    }

    /// The chat works in this folder, and its models are told how (prompt.zig).
    pub fn tellRules(x: Ctx, c: *repl.Chat, k: *coder_zig.Coder) !void {
        const prompt = @import("chat/prompt.zig");
        const pc = @import("../sys/pc.zig");
        const now: i64 = @intCast(@divFloor(std.Io.Clock.real.now(x.io).nanoseconds, std.time.ns_per_s));
        var tm = std.mem.zeroes(pc.Tm);
        const known = pc.localtime_r(&now, &tm) != null;
        var w: prompt.With = .{ .whole = k.whole and k.runs(), .run = k.runs(), .why = if (k.cache != null) "This run was started with --allowed-tools, and run_command is not among them" else k.no_run, .place = if (k.ground) |g| try g.about(x.arena, k.home, k.runs()) else null, .user = k.user, .far = true, .day = if (known) .{ .weekday = @intCast(tm.wday), .day = @intCast(tm.mday), .month = @intCast(tm.mon), .year = @intCast(tm.year + 1900) } else null };
        c.coder_far = try prompt.system(x.arena, w);
        w.far = false;
        c.coder_here = try prompt.place(x.arena, w);
        c.useProject(k, try prompt.system(x.arena, w));
    }

    /// The user's hooks, and the project's they allowed, for a chat in this folder.
    fn findHooks(x: Ctx, c: *repl.Chat, k: *coder_zig.Coder) !void {
        c.hooks = @import("chat/hooks.zig").find(x.arena, x.io, config.userHome(x.home), k.project.root, k.allow_file, try std.fmt.allocPrint(x.arena, "{s}/{s}/cache", .{ x.home, config.dataDirName(x.io, x.home) })) catch .{};
        k.hooks = &c.hooks;
    }

    fn startHooks(x: Ctx, c: *repl.Chat) !void {
        const how: []const u8 = if (c.convo.msgs.items.len > 0) "resume" else "startup";
        c.hook_start = (try c.hook(x.arena, .SessionStart, "source", .{ .string = how })).context;
    }

    fn endHooks(x: Ctx, c: *repl.Chat, why: []const u8) void {
        _ = c.hook(x.arena, .SessionEnd, "reason", .{ .string = why }) catch {};
    }

    /// Load the project instructions (AGENTS.md/CLAUDE.md, instructions.zig) for this
    /// session: --cwd or the process cwd, from the git root to it, plus the user's own.
    pub fn loadInstructions(x: Ctx, c: *repl.Chat) !void {
        const cwd = x.o.cwd orelse blk: {
            var buf: [4096]u8 = undefined;
            _ = libc.getcwd(&buf, buf.len) orelse return;
            break :blk try x.arena.dupe(u8, std.mem.sliceTo(&buf, 0));
        };
        const got = try instructions_zig.load(x.arena, x.io, config.userHome(x.home), cwd);
        c.instructions = .{ .labels = got.labels, .text = got.text };
        // a server cannot tell repo files from the user's own system text: say so
        if (c.eng == .remote) c.eng.remote.project_instructions = instructions_zig.fromProject(got.labels) or c.skills.fromProject();
        c.memory.rules = instructions_zig.fromProject(got.labels) or c.skills.fromProject();
        try c.setSystemText(c.system_user);
        try c.remember();
    }

    /// Headless (harness-only): one task on the local engine with zn's tools, in the
    /// --output-format shape. Exit 0 on a final answer, non-zero on error/timeout.
    fn driveHeadless(x: Ctx, c: *repl.Chat, eng: *turn.Engine, tok: *bpe.Tokenizer, model: *engine.Model) !u8 {
        _ = model;
        _ = tok;
        // flags' settings (and a --resume), then the instructions on top
        if (try x.applyFlagSettings(c)) |code| return code;
        try x.loadInstructions(c);
        if (x.o.image) |path| {
            if (!try c.attach(path)) return @backingInt(config.ExitCode.usage);
        }
        return headless_zig.run(x, c, eng);
    }

    /// The --system/--think/... settings, as drive does (shared by both paths).
    fn applyFlagSettings(x: Ctx, c: *repl.Chat) !?u8 {
        if (try x.flags(c, true)) |code| return code;
        if (x.o.think == null) if (x.who) |w| @import("chat/thinks.zig").follow(w, &c.convo);
        c.leave.on = !x.one_shot;
        const id: ?[]const u8 = x.o.resume_id orelse if (x.o.go_on) try x.lastHere(c) else null;
        if (id) |i| {
            @import("chat/saved.zig").resumeFrom(c, i) catch |e| {
                if (e == error.NoConversation and x.o.resume_id == null) return null; // it was deleted: said already
                if (e == error.NoConversation) return @backingInt(config.ExitCode.usage); // not a fresh chat under another name
                return e;
            };
            return x.flags(c, false); // the chat came with its own settings: what was asked for now counts
        }
        return null;
    }

    fn flags(x: Ctx, c: *repl.Chat, system: bool) !?u8 {
        // settings from flags go through the same parser as the slash commands
        const pairs = .{ .{ "system", x.o.system }, .{ "think", x.o.think }, .{ "temp", x.o.temp }, .{ "top_p", x.o.top_p }, .{ "top_k", x.o.top_k }, .{ "presence", x.o.presence }, .{ "frequency", x.o.frequency }, .{ "repetition", x.o.repetition }, .{ "seed", x.o.seed }, .{ "max", x.o.max } };
        c.quiet = true;
        inline for (pairs) |p| if (p[1]) |v| if (system or comptime !std.mem.eql(u8, p[0], "system")) {
            const cmd = cmds.parse(try std.fmt.allocPrint(x.arena, "/{s} {s}", .{ p[0], v })).?;
            if (cmd == .bad) {
                try x.stderr.print("zinc: --{s} does not take '{s}'; `zinc --help` says what it takes\n", .{ switch (p[0][0]) {
                    'm' => "max-tokens",
                    else => p[0],
                }, v });
                try x.stderr.flush();
                return @backingInt(config.ExitCode.usage);
            }
            _ = try c.run(cmd);
        };
        c.quiet = false;
        return null;
    }

    /// This folder's last conversation; without one, a new chat says so.
    fn lastHere(x: Ctx, c: *repl.Chat) !?[]const u8 {
        const k = c.coder orelse {
            try c.note("-c needs a project. This is a new chat.", .{});
            return null;
        };
        if (try @import("chat/last.zig").of(x.arena, x.io, c.last_file, k.project.root)) |id| return id;
        try c.note("No earlier chat here. This is a new one.", .{});
        return null;
    }

    /// Flags, instructions and hooks of a chat with a screen of its own. What they have to say would
    /// be gone with the screen before that one: the chat says it once it stands. (No chat: at once.)
    fn quietly(x: Ctx, c: *repl.Chat) !?u8 {
        var said: std.Io.Writer.Allocating = .init(x.arena);
        const log, const color = .{ c.log, c.log_color };
        c.log = &said.writer;
        c.log_color = false;
        c.aloud = log;
        defer {
            c.aloud = null;
            c.log = log;
            c.log_color = color;
        }
        errdefer log.writeAll(said.written()) catch {};
        const code = blk: {
            if (x.unwell.len > 0) try c.note("{s} {s} answers here until then; /model starts it again.", .{ x.unwell, if (x.who) |w| w.label() else "Another model" });
            if (@import("../server/settings_api.zig").damaged(x.arena, x.io, x.home)) try c.fail("{s}", .{@import("../server/settings_api.zig").damaged_text});
            if (x.who) |w| if (w.s.damaged) try c.fail("{s}", .{@import("providers/store.zig").Store.damaged_text});
            try @import("chat/new_dirs.zig").atStart(c);
            const allowed = @import("chat/allowed.zig");
            if (c.coder) |k| if (allowed.damaged(x.arena, x.io, k.allow_file)) try c.fail("{s}", .{allowed.damaged_text});
            if (try x.applyFlagSettings(c)) |code| break :blk code;
            // no tools: a project's files speak of commands, and the model would act them out
            c.bare = c.coder == null and (c.eng == .local or x.o.no_tools or !headless_zig.useSavedTools(x.io, x.home));
            if (c.bare) {
                try c.setSystemText(c.system_user);
                try c.note("{s}", .{noTools(c.eng == .local, x.o.no_tools)});
            } else try x.loadInstructions(c);
            try x.startHooks(c);
            c.before = said.written();
            return null;
        };
        try log.writeAll(said.written());
        try log.flush();
        return code;
    }

    /// Flags' settings, then one reply or the interactive session.
    fn drive(x: Ctx, c: *repl.Chat) !u8 {
        if (x.one_shot) {
            if (try x.applyFlagSettings(c)) |code| return code;
            try x.loadInstructions(c);
            try @import("chat/new_dirs.zig").atStart(c);
            if (x.o.image) |path| {
                if (!try c.attach(path)) return @backingInt(config.ExitCode.usage);
            }
            return loop.oneShot(c, x.message);
        }
        const hist_path = try std.fmt.allocPrint(x.arena, "{s}/{s}/chat_history", .{ x.home, config.dataDirName(x.io, x.home) });
        if (try x.quietly(c)) |code| return code;
        try loop.interactive(c, hist_path);
        try c.leave.bye(x.stdout, c.coder != null and c.conv_id != null and c.convo.msgs.items.len > 0);
        x.endHooks(c, "prompt_input_exit");
        return 0;
    }
};

/// What a chat without tools says of itself at its start.
fn noTools(local: bool, flag: bool) []const u8 {
    if (flag) return "No tools in this chat (--no-tools): nothing is run or read here.";
    if (local) return "No tools in this chat: the model runs in this process, so nothing is run or read here. A plain zn chat has them.";
    return "No tools in this chat (they are off in the settings): nothing is run or read here.";
}

/// Whether two names are one model's folder.
fn sameDir(io: std.Io, a: std.mem.Allocator, x: []const u8, y: []const u8) bool {
    const rx = std.Io.Dir.cwd().realPathFileAlloc(io, x, a) catch x;
    const ry = std.Io.Dir.cwd().realPathFileAlloc(io, y, a) catch y;
    return std.mem.eql(u8, std.mem.trimEnd(u8, rx, "/"), std.mem.trimEnd(u8, ry, "/"));
}

/// The named files as full paths: the server outlives this folder. One that is not there is an error
/// of the server's, which says it.
fn absolute(io: std.Io, a: std.mem.Allocator, o: *Opts) !void {
    for ([_]*?[]const u8{ &o.dir, &o.experts, &o.mtp }) |p| if (p.*) |v| {
        if (std.mem.eql(u8, v, "none")) continue;
        p.* = std.Io.Dir.cwd().realPathFileAlloc(io, v, a) catch v;
    };
}

/// What `zn serve` is started with for a named model.
fn serveArgs(a: std.mem.Allocator, o: Opts) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (o.dir) |v| try out.appendSlice(a, &.{ "--model", v });
    if (o.experts) |v| try out.appendSlice(a, &.{ "--experts", v });
    if (o.mtp) |v| try out.appendSlice(a, &.{ "--mtp", v });
    return out.items;
}

fn whyNot(e: anyerror) []const u8 {
    return switch (e) {
        error.Unauthorized => "wants its key: set ZINC_API_KEY",
        error.ConnectionRefused => "is not there any more",
        error.BadReply => "does not answer as a Zinc server does",
        else => @errorName(e),
    };
}

/// A client of the running server: its model, slots and prefix cache.
fn remote(x: Ctx, t: running.Target, server_up: bool) !u8 {
    @import("../sys/heap.zig").start(2, 256 << 10); // half the memory of a long chat was freed and kept
    var k: coder_zig.Coder = undefined;
    const on = !x.one_shot and !x.o.no_tools and try x.openProject(&k);
    defer if (on) k.deinit();
    var r = x.link(t, server_up, if (on) k.project.root else "") catch |e| {
        try x.stderr.print("zinc: the server at port {d} {s}; `zn doctor` says what to fix\n", .{ t.port, whyNot(e) });
        try x.stderr.flush();
        return 1;
    };
    var c = x.chat(.{ .remote = &r });
    defer c.deinit(); // before the project's: it still uses that
    c.info = .{ .model = if (x.who) |w| w.label() else try modelLabel(x.arena, t.port, r.model_path) };
    if (on) {
        k.user = @import("chat/term.zig").editable(0) and @import("chat/term.zig").editable(1);
        try x.tellRules(&c, &k);
        if (x.who == null or !other_pc.on(x.who.?)) c.mcp = @import("chat/mcp.zig").look(x.arena, x.io, x.home, k.project.root) catch .{};
        try x.findHooks(&c, &k);
    }
    return x.drive(&c);
}

/// The model's name for people: the server's id, else its folder's name.
pub fn modelLabel(a: std.mem.Allocator, port: u16, path: []const u8) ![]const u8 {
    if (running.probe(a, port)) |h| if (h.get("model")) |v| if (v == .string and v.string.len > 0)
        return @import("chat/remote_info.zig").modelName(try a.alloc(u8, v.string.len), v.string);
    return if (path.len > 0) std.fs.path.basename(path) else "a server";
}

/// -p restrictions a running server cannot honour: dropping them would run with more
/// freedom than the user asked for, so they refuse (use --local).
fn remoteRefused(o: Opts) ?[]const u8 {
    if (o.allowed_tools != null) return "--allowed-tools";
    if (o.max_turns != 0) return "--max-turns";
    return null;
}

/// The harmless -p flags a running server ignores for a remote turn (named, not dropped silently).
fn remoteIgnored(o: Opts, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    const names = .{ .{ "image", "--image" }, .{ "resume_id", "--resume" }, .{ "temp", "--temp" }, .{ "top_p", "--top-p" }, .{ "top_k", "--top-k" }, .{ "presence", "--presence" }, .{ "frequency", "--frequency" }, .{ "repetition", "--repetition" }, .{ "seed", "--seed" }, .{ "max", "--max-tokens" } };
    inline for (names) |n| {
        if (@field(o, n[0]) != null) w.print("{s}{s}", .{ if (w.end == 0) "" else ", ", n[1] }) catch {};
    }
    return w.buffered();
}

/// `zn chat -p` against a running server: one harness turn (the conversations
/// API classifies as harness in server/turn_mode.zig, so the server adds its
/// prompt, tools and guard exactly as for a local -p) in the chosen
/// --output-format. The local project instructions fold into the turn's
/// settings.instructions (same harness-only place the web UI puts them). The
/// server's own tool approval mode decides; --allowed-tools and --max-turns are
/// refused for a remote turn.
fn remoteHeadless(x: Ctx, t: running.Target) !u8 {
    defer x.stderr.flush() catch {};
    var k: coder_zig.Coder = undefined;
    if (!x.o.no_tools and try x.openProject(&k)) {
        defer k.deinit();
        return projectHeadless(x, t, &k, true);
    }
    const a = x.arena;
    const io = x.io;
    const deadline = headless_zig.Deadline.init(io, x.o.timeout_s);
    // the local instructions, loaded exactly as a local -p loads them;
    // --system prepends to them below
    var instructions: []const u8 = "";
    var from_project = false; // the repo's files (not only the user's own): the turn starts tainted
    {
        const cwd = x.o.cwd orelse blk: {
            var buf: [4096]u8 = undefined;
            _ = libc.getcwd(&buf, buf.len) orelse break :blk x.home;
            break :blk try a.dupe(u8, std.mem.sliceTo(&buf, 0));
        };
        const got = try instructions_zig.load(a, io, config.userHome(x.home), cwd);
        instructions = got.text;
        from_project = instructions_zig.fromProject(got.labels);
    }
    const msg = try x.task();
    if (msg.len == 0) {
        try x.stderr.writeAll(Ctx.no_task);
        return @backingInt(config.ExitCode.usage);
    }
    if (remoteRefused(x.o)) |flag| {
        try x.stderr.print("zinc: the running server cannot apply {s} to a -p turn (it would offer every tool); add --local to run it in this process\n", .{flag});
        try x.stderr.flush();
        return @backingInt(config.ExitCode.usage);
    }
    var ign_buf: [160]u8 = undefined;
    const ign = remoteIgnored(x.o, &ign_buf);
    if (ign.len > 0) try x.stderr.print("zinc: the running server ignores {s} for -p; add --local to run them in this process\n", .{ign});
    // a fresh conversation just for this task (stored server-side, as chat does)
    const created = hc.fetch(a, "POST", t.port, "/zinc/conversations", t.key, "{}", 10) catch |e| {
        try x.stderr.print("zinc: the server refused a new chat: {s}\n", .{@errorName(e)});
        return 1;
    };
    if (created.status == 401) {
        try x.stderr.writeAll("zinc: the server refused: Unauthorized (set ZINC_API_KEY)\n");
        return 1;
    }
    if (created.status != 200) {
        try x.stderr.print("zinc: the server refused a new chat (status {d})\n", .{created.status});
        return 1;
    }
    const cid = blk: {
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, created.body, .{}) catch break :blk null;
        if (v != .object) break :blk null;
        const idv = v.object.get("id") orelse break :blk null;
        break :blk if (idv == .string) idv.string else null;
    } orelse {
        try x.stderr.writeAll("zinc: the server's answer named no chat\n");
        return 1;
    };
    // the turn's settings: the user's flags, the local instructions folded in,
    // tools gated by --no-tools (the server's saved settings still apply)
    var settings: std.json.ObjectMap = .empty;
    if (instructions.len > 0) try settings.put(a, "instructions", .{ .string = instructions });
    if (from_project) try settings.put(a, "project_instructions", .{ .bool = true });
    if (x.o.no_tools) try settings.put(a, "tools", .{ .bool = false });
    if (x.o.system) |s| try settings.put(a, "instructions", .{ .string = try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ s, instructions }) });
    if (x.o.think) |th| {
        // --think maps to the server's thinking names (auto/off/low/medium/high/xhigh)
        const levels = @import("../tok/think_level.zig");
        const lv = levels.parse(th) orelse {
            try x.stderr.print("zinc: --think: {s}\n", .{th});
            return @backingInt(config.ExitCode.usage);
        };
        try settings.put(a, "thinking", .{ .string = levels.setting(lv) });
    }
    // stream the turn, rendering in the chosen format; the deadline stops the
    // request by hanging up (the server ends the turn, keeps the partial reply)
    var hl: headless_zig.Headless = .{ .fmt = x.o.out_format, .out = x.stdout, .gpa = x.gpa };
    defer hl.refused.deinit(x.gpa);
    var acc: RemoteAcc = .{ .hl = &hl, .deadline = deadline, .io = io, .port = t.port, .key = t.key };
    defer acc.deinit();
    acc.a = acc.arena_state.allocator();
    const body = blk: {
        var outer: std.json.ObjectMap = .empty;
        try outer.put(a, "content", .{ .string = msg });
        try outer.put(a, "settings", .{ .object = settings });
        break :blk try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = outer }, .{});
    };
    const path = try std.fmt.allocPrint(a, "/zinc/conversations/{s}/messages", .{cid});
    const fd = hc.connect(t.port, 600) orelse {
        try x.stderr.writeAll("zinc: the server stopped answering\n");
        return 1;
    };
    defer _ = libc.close(fd);
    try hc.send(a, fd, "POST", t.port, path, t.key, body);
    acc.run(fd) catch |e| {
        if (deadline.expired(io)) {
            const usage = headless_zig.Usage{ .prompt = acc.prompt, .reused = acc.reused, .tokens = acc.tokens };
            if (hl.refused.items.len > 0) try hl.noteRefused(x.stderr);
            if (x.o.out_format != .text) try hl.finish(acc.text.items, acc.reasoning.items, usage, .timeout) else try printAnswer(x.stdout, acc.text.items);
            try x.stderr.writeAll("zinc: stopped at --timeout\n");
            return 1;
        }
        try x.stderr.print("zinc: {s}\n", .{if (acc.err_msg.len > 0) acc.err_msg else @errorName(e)});
        // json / stream-json callers still get their final object
        if (x.o.out_format != .text) try hl.finish(acc.text.items, acc.reasoning.items, .{ .prompt = acc.prompt, .reused = acc.reused, .tokens = acc.tokens }, .error_reply) else try printAnswer(x.stdout, acc.text.items);
        return 1;
    };
    const oc: headless_zig.Outcome = if (deadline.expired(io)) .timeout else if (acc.truncated) .truncated else if (acc.failed) .error_reply else .ok;
    const usage = headless_zig.Usage{ .prompt = acc.prompt, .reused = acc.reused, .tokens = acc.tokens, .prefill_ns = acc.prefill_ns, .decode_ns = acc.decode_ns, .truncated = oc == .truncated };
    if (hl.refused.items.len > 0) try hl.noteRefused(x.stderr);
    if (acc.err_msg.len > 0) try x.stderr.print("zinc: {s}\n", .{acc.err_msg});
    if (x.o.out_format != .text) try hl.finish(acc.text.items, acc.reasoning.items, usage, oc) else try printAnswer(x.stdout, acc.text.items);
    return if (oc == .ok) 0 else 1;
}

/// -p in a project: the chat's own loop with the terminal's tools (coder.zig) on the
/// running server, in -p's output formats. Nobody can be asked, so Manual changes nothing.
fn projectHeadless(x: Ctx, t: running.Target, k: *coder_zig.Coder, server_up: bool) !u8 {
    defer x.stderr.flush() catch {};
    const msg = try x.task();
    if (msg.len == 0) {
        try x.stderr.writeAll(Ctx.no_task);
        return @backingInt(config.ExitCode.usage);
    }
    if (try headless_zig.allowedList(x.arena, x.o.allowed_tools)) |l| {
        if (@import("chat/only.zig").unknown(k, l)) |n| {
            try x.stderr.print("zinc: --allowed-tools: no tool {s}. There are:", .{n});
            for (coder_zig.taken) |t_| try x.stderr.print(" {s}", .{t_});
            try x.stderr.writeAll(", and mcp__SERVER__NAME\n");
            return @backingInt(config.ExitCode.usage);
        }
        k.only = if (x.o.helper == null) l else try std.mem.concat(x.arena, []const u8, &.{ l, &.{"advice"} });
        k.mode = .auto; // who names a tool there allows it
    }
    if (x.o.no_tools) k.only = &.{};
    var r = x.link(t, server_up, k.project.root) catch |e| {
        try x.stderr.print("zinc: the server at port {d} {s}\n", .{ t.port, whyNot(e) });
        return 1;
    };
    if (r.far()) |f| try x.stderr.print("zinc: {s} from {s} answers\n", .{ f.model.label(), f.entry.name });
    if (k.whole) try x.stderr.print("zinc: {s}\n", .{coder_zig.whole_text});
    if (k.mode == .manual) try x.stderr.writeAll("zinc: Manual mode, and nobody is here to ask: it only reads. --allowed-tools a,b allows tools.\n");
    var c = x.chat(.{ .remote = &r });
    defer c.deinit();
    try x.tellRules(&c, k);
    var hl: headless_zig.Headless = .{ .fmt = x.o.out_format, .out = x.stdout, .gpa = x.gpa, .names = x.arena };
    defer hl.refused.deinit(x.gpa);
    defer hl.whys.deinit(x.gpa);
    var stop: headless_zig.ChatStop = .{ .h = &hl, .d = .init(x.io, x.o.timeout_s), .io = x.io };
    k.time = .of(stop.d.end_ns, x.o.timeout_s);
    stop.time = &k.time;
    c.to = headless_zig.Headless.chatSink(&stop);
    c.max_replies = x.o.max_turns;
    c.notify = false;
    if (try x.applyFlagSettings(&c)) |code| return code;
    try x.loadInstructions(&c);
    if (x.o.image) |path| {
        if (!try c.attach(path)) return @backingInt(config.ExitCode.usage);
    }
    try x.findHooks(&c, k); // (a guard that says no in the chat says it here too)
    if (c.hooks.offered.len > 0) try x.stderr.writeAll("zinc: this project has hooks of its own that nobody allowed, so they do not run; /hooks add in the chat lets them\n");
    try x.startHooks(&c);
    defer x.endHooks(&c, "other");
    const before = if (x.who) |w| w.spent() else 0; // (a chat that goes on has cost something)
    var failed = false;
    c.sendSkill(msg) catch |e| if (e == error.ReplyFailed) {
        failed = true;
    } else return e;
    const last: @import("chat/convo.zig").Msg = c.convo.last() orelse .{ .role = .assistant, .content = "" };
    var text = if (last.role == .assistant) last.content else "";
    const oc: headless_zig.Outcome = if (stop.d.expired(x.io)) .timeout else if (failed) .error_reply else if (c.cut or last.role != .assistant) .truncated else .ok;
    if (oc == .timeout and std.mem.trim(u8, text, " \r\n\t").len == 0) text = try @import("chat/time_left.zig").noAnswer(x.arena, k, x.o.timeout_s);
    const s = r.last;
    if (r.far()) |f| {
        hl.model = f.by;
        hl.cost = if (f.model.price != null) x.who.?.spent() - before else null;
    }
    if (x.who) |w| hl.total = w.all.sum();
    hl.chat = c.conv_id;
    if (x.o.out_format == .text) try printAnswer(x.stdout, text) else try hl.finish(try text_mod.utf8Clean(x.arena, text), try text_mod.utf8Clean(x.arena, last.reasoning), .{ .prompt = s.prompt, .reused = s.reused, .tokens = s.tokens, .prefill_ns = s.prefill_ns, .decode_ns = s.decode_ns, .truncated = s.truncated }, oc);
    for (hl.refused.items, hl.whys.items) |what, why| try x.stderr.print("zinc: not done: {f}. {f}\n", .{ text_mod.safe(what), text_mod.safe(why) });
    if (oc == .timeout) try x.stderr.writeAll("zinc: stopped at --timeout\n");
    var b: [24]u8 = undefined;
    if (oc == .timeout or oc == .error_reply) if (x.who) |w| if (w.spent() > 0) try x.stderr.print("zinc: it cost {s}\n", .{w.bill(&b)}); // (else it stands after the answer)
    try x.stderr.flush();
    return if (oc == .ok) 0 else 1;
}

/// --output-format text: the answer on stdout (the sink only streams for stream-json).
fn printAnswer(out: *std.Io.Writer, text: []const u8) !void {
    if (text.len == 0) return;
    try out.writeAll(text);
    if (text[text.len - 1] != '\n') try out.writeAll("\n");
    try out.flush();
}

/// Reading a conversations turn's SSE reply for remoteHeadless: deltas to the
/// headless sink, timings/zinc events to the usage and outcome. Hanging up on
/// the deadline ends the turn server-side (its /stop semantics: the partial
/// reply is kept); the client just stops reading.
const RemoteAcc = struct {
    hl: *headless_zig.Headless,
    deadline: headless_zig.Deadline,
    io: std.Io,
    arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    a: std.mem.Allocator = undefined,
    text: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    prompt: usize = 0,
    reused: usize = 0,
    tokens: usize = 0,
    prefill_ns: u64 = 0,
    decode_ns: u64 = 0,
    truncated: bool = false,
    failed: bool = false,
    err_msg: []const u8 = "",
    /// The server, for answering a tool_approval (deny: nobody here can ask).
    port: u16 = 0,
    key: ?[]const u8 = null,
    deny: *const fn (r: *RemoteAcc, id: []const u8, conv: []const u8) void = postDeny,

    /// POST /zinc/tools/approve with "deny": the server refuses the call now (the
    /// model sees why) instead of waiting out its approval timeout (10 min). A 404
    /// is a wait not registered yet (the event goes out first): try again shortly.
    fn postDeny(r: *RemoteAcc, id: []const u8, conv: []const u8) void {
        const body = std.json.Stringify.valueAlloc(r.a, .{ .conversation = conv, .id = id, .decision = "deny" }, .{}) catch return;
        for (0..40) |_| {
            const resp = hc.fetch(r.a, "POST", r.port, "/zinc/tools/approve", r.key, body, 10) catch return;
            if (resp.status != 404) return;
            @import("../tools/approvals.zig").sleepMs(50);
        }
    }

    fn deinit(r: *RemoteAcc) void {
        r.text.deinit(r.a);
        r.reasoning.deinit(r.a);
        r.arena_state.deinit();
    }

    fn run(r: *RemoteAcc, fd: libc.fd_t) !void {
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(r.a);
        var buf: [8192]u8 = undefined;
        var head = false;
        var status: u16 = 0;
        while (true) {
            if (r.deadline.expired(r.io)) return error.Timeout;
            var pfd = [1]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
            if (libc.poll(&pfd, 1, 100) <= 0) continue;
            const n = hc.read(fd, &buf);
            if (n <= 0) break;
            try pending.appendSlice(r.a, buf[0..@intCast(n)]);
            if (!head) {
                const at = std.mem.indexOf(u8, pending.items, "\r\n\r\n") orelse continue;
                status = hc.status(pending.items);
                if (status == 401) return error.Unauthorized;
                if (status != 200) return error.ServerRefused;
                head = true;
                pending.replaceRangeAssumeCapacity(0, at + 4, &.{});
            }
            while (std.mem.indexOf(u8, pending.items, "\n\n")) |end| {
                const done = try r.event(pending.items[0..end]);
                pending.replaceRangeAssumeCapacity(0, end + 2, &.{});
                if (done) return;
            }
        }
        if (!head) return error.ServerRefused;
        return error.StreamEnded;
    }

    fn event(r: *RemoteAcc, ev: []const u8) !bool {
        var lines = std.mem.splitScalar(u8, ev, '\n');
        var is_zinc = false;
        while (lines.next()) |l| {
            if (std.mem.startsWith(u8, l, "event: zinc")) is_zinc = true;
            if (std.mem.startsWith(u8, l, "data: ")) {
                const d = l[6..];
                if (std.mem.eql(u8, d, "[DONE]")) return true;
                const v = std.json.parseFromSliceLeaky(std.json.Value, r.a, d, .{}) catch continue;
                if (v != .object) continue;
                if (is_zinc) {
                    // tool_start/tool_end ride as zinc events: forward them in
                    // stream-json (the headless sink writes the line). A
                    // tool_approval (the server's manual mode, or the injection
                    // gate in any mode) nobody here can answer: deny it at once,
                    // as a local headless run refuses such a call, and go on
                    const typ = v.object.get("type") orelse .null;
                    if (typ == .string and std.mem.eql(u8, typ.string, "tool_approval")) {
                        const id = v.object.get("id") orelse .null;
                        const conv = v.object.get("conversation") orelse .null;
                        if (id == .string) r.deny(r, id.string, if (conv == .string) conv.string else "");
                        // named in `refused` and the stderr note, as a local -p does (B6)
                        const name = v.object.get("name") orelse .null;
                        if (name == .string) try r.hl.refused.append(r.hl.gpa, try r.a.dupe(u8, name.string));
                        continue;
                    }
                    if (r.hl.fmt == .stream_json) try r.hl.sink().send(.{ .zinc = d });
                    continue;
                }
                if (v.object.get("error")) |e| {
                    r.failed = true;
                    if (e == .object) if (e.object.get("message")) |m| if (m == .string) {
                        r.err_msg = m.string;
                    };
                    continue;
                }
                if (v.object.get("timings")) |t| if (t == .object) r.timings(t.object);
                const ch = v.object.get("choices") orelse continue;
                if (ch != .array or ch.array.items.len == 0 or ch.array.items[0] != .object) continue;
                const c = ch.array.items[0].object;
                if (c.get("finish_reason")) |f| if (f == .string and std.mem.eql(u8, f.string, "length")) {
                    r.truncated = true;
                };
                const delta = c.get("delta") orelse continue;
                if (delta != .object) continue;
                if (delta.object.get("reasoning_content")) |t| if (t == .string) {
                    try r.reasoning.appendSlice(r.a, t.string);
                    try r.hl.sink().send(.{ .reasoning = t.string });
                };
                if (delta.object.get("content")) |t| if (t == .string) {
                    try r.text.appendSlice(r.a, t.string);
                    if (r.hl.fmt == .stream_json) try r.hl.sink().send(.{ .content = t.string });
                };
            }
        }
        return false;
    }

    fn timings(r: *RemoteAcc, t: std.json.ObjectMap) void {
        const num = struct {
            fn f(v: ?std.json.Value) ?f64 {
                const x = v orelse return null;
                return switch (x) {
                    .float => |fl| fl,
                    .integer => |iv| @floatFromInt(iv),
                    else => null,
                };
            }
            fn asUsize(v: ?std.json.Value) usize {
                const x = f(v) orelse return 0;
                return @intFromFloat(std.math.clamp(x, 0, 1e18));
            }
        };
        const new: usize = num.asUsize(t.get("prompt_n"));
        r.reused = num.asUsize(t.get("cache_n"));
        r.prompt = new + r.reused;
        r.tokens = num.asUsize(t.get("predicted_n"));
        const pms = num.f(t.get("prompt_ms")) orelse 0;
        const dms = num.f(t.get("predicted_ms")) orelse 0;
        r.prefill_ns = @intFromFloat(std.math.clamp(pms * 1e6, 0, 1e18));
        r.decode_ns = @intFromFloat(std.math.clamp(dms * 1e6, 0, 1e18));
    }
};

test "remote -p: text format prints the streamed answer on stdout" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var hl: headless_zig.Headless = .{ .fmt = .text, .out = &w, .gpa = std.testing.allocator };
    defer hl.refused.deinit(std.testing.allocator);
    var acc: RemoteAcc = .{ .hl = &hl, .deadline = .{}, .io = std.testing.io };
    acc.a = acc.arena_state.allocator();
    defer acc.deinit();
    _ = try acc.event("data: {\"choices\":[{\"delta\":{\"content\":\"4\"}}]}");
    try std.testing.expectEqualStrings("", w.buffered()); // the sink alone prints nothing in text format
    try printAnswer(&w, acc.text.items);
    try std.testing.expectEqualStrings("4\n", w.buffered());
    _ = try acc.event("data: {\"error\":{\"message\":\"boom\"}}");
    try std.testing.expect(acc.failed);
    try std.testing.expectEqualStrings("boom", acc.err_msg);
}

test "remote -p: a tool_approval is denied at once, not left to the server's timeout" {
    const Rec = struct {
        var calls: usize = 0;
        var id_ok = false;
        var conv_ok = false;
        fn deny(_: *RemoteAcc, id: []const u8, conv: []const u8) void {
            calls += 1;
            id_ok = std.mem.eql(u8, id, "t1");
            conv_ok = std.mem.eql(u8, conv, "c9");
        }
    };
    Rec.calls = 0;
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var hl: headless_zig.Headless = .{ .fmt = .text, .out = &w, .gpa = std.testing.allocator };
    defer hl.refused.deinit(std.testing.allocator);
    var acc: RemoteAcc = .{ .hl = &hl, .deadline = .{}, .io = std.testing.io, .deny = Rec.deny };
    acc.a = acc.arena_state.allocator();
    defer acc.deinit();
    // the conversations SSE carries zinc events as plain JSON
    try std.testing.expect(!try acc.event("event: zinc\ndata: {\"type\":\"tool_approval\",\"id\":\"t1\",\"name\":\"mcp__x__y\",\"args\":{},\"conversation\":\"c9\"}"));
    try std.testing.expectEqual(@as(usize, 1), Rec.calls);
    try std.testing.expect(Rec.id_ok and Rec.conv_ok);
    // and it is named, so the json `refused` and the stderr note are not empty (B6)
    try std.testing.expectEqual(@as(usize, 1), hl.refused.items.len);
    try std.testing.expectEqualStrings("mcp__x__y", hl.refused.items[0]);
    try std.testing.expect(!acc.failed); // the model sees the refusal; the run goes on
    _ = try acc.event("event: zinc\ndata: {\"type\":\"tool_start\",\"id\":\"t2\"}");
    try std.testing.expectEqual(@as(usize, 1), Rec.calls); // only approvals are answered
}

test {
    _ = @import("chat/text.zig");
    _ = @import("chat/keys.zig");
    _ = @import("chat/term.zig");
    _ = @import("chat/editor.zig");
    _ = @import("chat/history.zig");
    _ = @import("chat/dock.zig");
    _ = @import("chat/loop.zig");
    _ = @import("chat/theme.zig");
    _ = @import("chat/logo.zig");
    _ = @import("chat/status.zig");
    _ = @import("chat/own_status.zig");
    _ = @import("chat/arg_names.zig");
    _ = @import("chat/highlight.zig");
    _ = @import("chat/render.zig");
    _ = @import("chat/wrap.zig");
    _ = @import("chat/stats.zig");
    _ = @import("chat/live.zig");
    _ = @import("chat/diag.zig");
    _ = @import("chat/display.zig");
    _ = @import("chat/commands.zig");
    _ = @import("chat/convo.zig");
    _ = @import("chat/saved.zig");
    _ = @import("chat/chat_test.zig");
    _ = @import("chat/ctl_chat_test.zig");
    _ = @import("chat/live_test.zig");
    _ = @import("chat/remote.zig");
    _ = @import("running.zig");
    _ = @import("hclient.zig");
    _ = @import("chat/notify.zig");
    _ = @import("chat/awake.zig");
    _ = @import("chat/instructions.zig");
    _ = skills_zig;
    _ = @import("chat/mcp.zig");
    _ = @import("chat/headless.zig");
    _ = @import("chat/agent_turn.zig");
    _ = coder_zig;
    _ = @import("chat/tools.zig");
    _ = @import("chat/files.zig");
    _ = @import("chat/menu.zig");
    _ = @import("chat/panel.zig");
    _ = @import("chat/waiting.zig");
    _ = @import("chat/btw.zig");
    _ = @import("chat/beside.zig");
    _ = @import("chat/only.zig");
    _ = @import("chat/diff.zig");
    _ = @import("../tools/line_diff.zig");
    _ = @import("chat/setting.zig");
    _ = @import("chat/brings.zig");
    _ = @import("providers/takes.zig");
    _ = @import("chat/clip.zig");
    _ = @import("chat/ask.zig");
    _ = @import("chat/prefs.zig");
    _ = @import("chat/shorten.zig");
    _ = @import("chat/subagent.zig");
    _ = @import("chat/checks.zig");
    _ = @import("chat/meant.zig");
    _ = @import("chat/crew.zig");
    _ = @import("chat/under.zig");
    _ = @import("chat/start.zig");
    _ = @import("chat/stream.zig");
    _ = @import("chat/slide.zig");
    _ = @import("chat/pane.zig");
    _ = @import("chat/does.zig");
    _ = @import("chat/hooks.zig");
    _ = @import("chat/pty.zig");
    _ = @import("providers/conn.zig");
    _ = @import("chat/board.zig");
    _ = @import("chat/spend.zig");
    _ = @import("chat/lists.zig");
    _ = @import("chat/cached.zig");
    _ = @import("first_start.zig");
    _ = @import("chat/web_here.zig");
    _ = @import("chat/side_web.zig");
    _ = @import("chat/providers.zig");
}

test "chat parseArgs: -p, --resume and engine flags set the expected Opts" {
    const io = std.testing.io;
    const home = "/nonexistent-chat-home-tst003";
    // -p TEXT
    var o = parseArgs(io, home, &.{ "-p", "do it" }).?;
    try std.testing.expect(o.via_dash_p);
    try std.testing.expectEqualStrings("do it", o.prompt.?);
    // -p - : the dash is the prompt itself, read from stdin later
    o = parseArgs(io, home, &.{ "-p", "-" }).?;
    try std.testing.expect(o.via_dash_p and std.mem.eql(u8, o.prompt.?, "-"));
    // --resume with and without an ID; a following flag is not swallowed as the ID
    o = parseArgs(io, home, &.{"--resume"}).?;
    try std.testing.expectEqualStrings("", o.resume_id.?);
    o = parseArgs(io, home, &.{ "--resume", "abc123" }).?;
    try std.testing.expectEqualStrings("abc123", o.resume_id.?);
    o = parseArgs(io, home, &.{ "--resume", "--verbose", "--prompt", "hi" }).?;
    try std.testing.expectEqualStrings("", o.resume_id.?);
    try std.testing.expectEqualStrings("hi", o.prompt.?);
    // what follows is no ID when it is another flag, or a message
    o = parseArgs(io, home, &.{ "--resume", "-p", "go on" }).?;
    try std.testing.expect(o.resume_id.?.len == 0 and o.via_dash_p);
    try std.testing.expect(parseArgs(io, home, &.{ "--resume", "not an id", "-p", "go on" }) == null);
    o = parseArgs(io, home, &.{ "--resume", "go on" }).?;
    try std.testing.expectEqualStrings("", o.resume_id.?);
    try std.testing.expectEqualStrings("go on", o.first.?);
    // engine flags load the model locally; plain string flags do not
    o = parseArgs(io, home, &.{ "--model", "m", "--experts", "e.q4x", "--mtp", "h" }).?;
    try std.testing.expect(!o.local and o.named);
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const argv = try serveArgs(ar.allocator(), o);
    try std.testing.expectEqualStrings("--model m --experts e.q4x --mtp h", try std.mem.join(ar.allocator(), " ", argv));
    try std.testing.expect(sameDir(io, ar.allocator(), "src/", "./src") and !sameDir(io, ar.allocator(), "src", "docs"));
    try std.testing.expect(std.mem.indexOf(u8, noTools(true, false), "No tools") != null and std.mem.indexOf(u8, noTools(false, true), "--no-tools") != null);
    o = parseArgs(io, home, &.{ "--model", "m", "--local" }).?;
    try std.testing.expect(o.local);
    o = parseArgs(io, home, &.{ "--model", "m", "--ctx", "99" }).?;
    try std.testing.expect(o.local);
    o = parseArgs(io, home, &.{ "--prompt", "hi" }).?;
    try std.testing.expect(!o.local);
    // numbers: 0 threads clamps to 1; ctx is marked given
    o = parseArgs(io, home, &.{ "--threads", "0", "--ctx", "4096", "--max-tokens", "7" }).?;
    try std.testing.expectEqual(@as(usize, 1), o.threads);
    try std.testing.expectEqual(@as(usize, 4096), o.ctx);
    try std.testing.expect(o.ctx_given);
    try std.testing.expectEqualStrings("7", o.max.?);
    // headless knobs with a bad value are rejected
    try std.testing.expect(parseArgs(io, home, &.{ "-p", "x", "--output-format", "ndjson" }) == null);
    try std.testing.expect(parseArgs(io, home, &.{ "-p", "x", "--max-turns", "many" }) == null);
    try std.testing.expect(parseArgs(io, home, &.{ "-p", "x", "--timeout", "soon" }) == null);
    o = parseArgs(io, home, &.{ "-p", "x", "--output-format", "stream-json", "--max-turns", "3", "--timeout", "1.5", "--allowed-tools", "", "--cwd", "/tmp" }).?;
    try std.testing.expectEqual(headless_zig.Format.stream_json, o.out_format);
    try std.testing.expectEqual(@as(usize, 3), o.max_turns);
    try std.testing.expectEqual(@as(f64, 1.5), o.timeout_s);
    try std.testing.expectEqualStrings("", o.allowed_tools.?);
    try std.testing.expectEqualStrings("/tmp", o.cwd.?);
}

test "chat parseArgs: dangling values and bad numbers are rejected (null)" {
    const io = std.testing.io;
    const home = "/nonexistent-chat-home-tst003";
    try std.testing.expect(parseArgs(io, home, &.{"-p"}) == null);
    try std.testing.expect(parseArgs(io, home, &.{"--model"}) == null);
    try std.testing.expect(parseArgs(io, home, &.{ "--threads", "many" }) == null);
    try std.testing.expect(parseArgs(io, home, &.{ "--ctx", "-1" }) == null);
    try std.testing.expect(parseArgs(io, home, &.{ "--spec", "1.5" }) == null);
    try std.testing.expect(parseArgs(io, home, &.{ "--gpu", "sideways" }) == null);
    try std.testing.expect(parseArgs(io, home, &.{ "--bogus", "1" }) == null);
    try std.testing.expect(parseArgs(io, home, &.{"positional"}) == null);
}

test "remoteHeadless RemoteAcc: deltas, timings, finish and error events" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var hl: headless_zig.Headless = .{ .fmt = .text, .out = &w, .gpa = std.testing.allocator };
    defer hl.refused.deinit(std.testing.allocator);
    var acc: RemoteAcc = .{ .hl = &hl, .deadline = .{}, .io = std.testing.io };
    acc.a = acc.arena_state.allocator();
    defer acc.deinit();
    // a content delta plus a reasoning delta accumulate; text format writes nothing yet
    try std.testing.expect(!try acc.event("data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"why \",\"content\":\"Hel\"}}]}"));
    try std.testing.expect(!try acc.event("data: {\"choices\":[{\"delta\":{\"content\":\"lo\"},\"finish_reason\":\"length\"}]}"));
    try std.testing.expectEqualStrings("Hello", acc.text.items);
    try std.testing.expectEqualStrings("why ", acc.reasoning.items);
    try std.testing.expect(acc.truncated); // finish_reason length
    try std.testing.expect(!acc.failed);
    // timings: prompt_n + cache_n, predicted_n, ms to ns
    try std.testing.expect(!try acc.event("data: {\"timings\":{\"prompt_n\":10,\"cache_n\":5,\"predicted_n\":7,\"prompt_ms\":2.5,\"predicted_ms\":1.25}}"));
    try std.testing.expectEqual(@as(usize, 15), acc.prompt);
    try std.testing.expectEqual(@as(usize, 5), acc.reused);
    try std.testing.expectEqual(@as(usize, 7), acc.tokens);
    try std.testing.expectEqual(@as(u64, 2_500_000), acc.prefill_ns);
    try std.testing.expectEqual(@as(u64, 1_250_000), acc.decode_ns);
    // an integer-timings event at zero leaves the counters at zero, not garbage
    try std.testing.expect(!try acc.event("data: {\"timings\":{}}"));
    try std.testing.expectEqual(@as(usize, 0), acc.prompt);
    // an error object marks the reply failed and keeps its message
    try std.testing.expect(!try acc.event("data: {\"error\":{\"message\":\"boom\"}}"));
    try std.testing.expect(acc.failed);
    try std.testing.expectEqualStrings("boom", acc.err_msg);
    // [DONE] ends the stream
    try std.testing.expect(try acc.event("data: [DONE]"));
    // malformed JSON and non-object payloads are skipped, not fatal
    try std.testing.expect(!try acc.event("data: {not json"));
    try std.testing.expect(!try acc.event("data: [1,2]"));
}

test "chat: an unknown flag names the flag, shows usage, exits nonzero" {
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const code = try run(std.testing.io, std.testing.allocator, &.{"--bogus"}, &out.writer, &err.writer);
    try std.testing.expectEqual(@as(u8, 1), code);
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "zinc: unknown flag '--bogus'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "zinc --help") != null);
}

test "a flag without its value, and words without quotes, are told as what they are" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    for ([_][]const []const u8{ &.{"--temp"}, &.{ "--timeout", "soon" }, &.{"fix"} }, [_][]const u8{ "--temp needs a value", "--timeout does not take 'soon'", "in quotes: zinc \"fix ...\"" }) |args, want| {
        var out: std.Io.Writer.Allocating = .init(ar.allocator());
        var err: std.Io.Writer.Allocating = .init(ar.allocator());
        try std.testing.expectEqual(@as(u8, @backingInt(config.ExitCode.usage)), try run(std.testing.io, std.testing.allocator, args, &out.writer, &err.writer));
        try std.testing.expect(std.mem.indexOf(u8, err.written(), want) != null);
    }
    const o = parseArgs(std.testing.io, "/nowhere", &.{ "-c", "fix the tests" }).?;
    try std.testing.expect(o.go_on);
    try std.testing.expectEqualStrings("fix the tests", o.first.?);
}

test "-p runs the user's hooks: a guard that says no in the chat says it here too" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("chat/coder_test.zig");
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator); // (kept: the store's own thread may still read it)
    const a = ar.allocator();
    for ([_][]const u8{ "h/.claude", "p" }) |d| try t.dir.createDirPath(io, d);
    try t.dir.writeFile(io, .{ .sub_path = "h/.claude/settings.json", .data =
        \\{"hooks":{"PreToolUse":[{"matcher":"Write","hooks":[{"type":"command","command":"echo no new files >&2; exit 2"}]}]}}
    });
    const top = try t.dir.realPathFileAlloc(io, ".", a);
    var g: rig.Rig = undefined;
    try g.init(&.{ "HTTP/1.1 200 OK\r\n\r\n{}", comptime rig.calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a\\\",\\\"content\\\":\\\"1\\\"}" }}), rig.says("done") });
    defer g.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    var err: std.Io.Writer.Allocating = .init(a);
    const root = try std.fs.path.join(a, &.{ top, "p" });
    const x: Ctx = .{ .io = io, .gpa = std.testing.allocator, .arena = a, .home = try std.fs.path.join(a, &.{ top, "h" }), .o = .{ .via_dash_p = true, .cwd = root }, .one_shot = true, .out_tty = false, .message = "make a", .stdout = &out.writer, .stderr = &err.writer };
    var k: coder_zig.Coder = .{ .project = try Project.onHeap(std.testing.allocator, io, root), .mode = .auto };
    defer k.deinit();
    try std.testing.expectEqual(@as(u8, 0), try projectHeadless(x, .{ .port = g.s.port, .data = "", .unit = "" }, &k, true));
    try std.testing.expectError(error.FileNotFound, t.dir.access(io, "p/a", .{}));
    try std.testing.expect(std.mem.indexOf(u8, g.s.seen.items[2], "no new files") != null);
    try std.testing.expectEqualStrings("done\n", out.written());
}

test "what is said before the chat has its screen is said again on it; a mistake is said at once" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("chat/coder_test.zig");
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var g: rig.Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    const root = g.k.project.root;
    var err: std.Io.Writer.Allocating = .init(ar.allocator());
    var x: Ctx = .{ .io = std.testing.io, .gpa = std.testing.allocator, .arena = ar.allocator(), .home = root, .o = .{ .go_on = true, .cwd = root }, .one_shot = false, .out_tty = true, .message = "", .stdout = &err.writer, .stderr = &err.writer };
    try std.testing.expectEqual(@as(?u8, null), try x.quietly(&g.c));
    try std.testing.expectEqualStrings("", g.out.written());
    try std.testing.expect(std.mem.indexOf(u8, g.c.before, "No earlier chat here.") != null);
    x.o = .{ .resume_id = "nope", .cwd = root };
    try std.testing.expect(try x.quietly(&g.c) != null);
    try std.testing.expect(std.mem.indexOf(u8, g.out.written(), "error: ") != null);
}

test "a chat begins with what /config has set, and a settings file that cannot be read is said" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    // quietly() makes the saved tools switch the process's: a later test's PUT would then reach every server
    const tools_were = tools_mod.settings.source;
    defer tools_mod.settings.source = tools_were;
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const home = try t.dir.realPathFileAlloc(io, ".", a);
    try t.dir.createDirPath(io, ".zinc");
    var out: std.Io.Writer.Allocating = .init(a);
    var r: Remote = .{ .gpa = std.testing.allocator, .port = 0 };
    const x: Ctx = .{ .io = io, .gpa = std.testing.allocator, .arena = a, .home = home, .o = .{ .cwd = home, .first = "/providers", .then = "fix it" }, .one_shot = false, .out_tty = false, .message = "", .stdout = &out.writer, .stderr = &out.writer };
    for ([_][]const u8{ "{\"thinking\":\"off\"}", "{\"thinking\":\"off\",}" }, [_]bool{ false, true }) |s, broken| {
        try t.dir.writeFile(io, .{ .sub_path = ".zinc/settings.json", .data = s });
        var c = x.chat(.{ .remote = &r });
        defer c.deinit();
        try std.testing.expectEqual(!broken, c.convo.think == .off);
        try std.testing.expectEqualStrings("fix it", c.then);
        try std.testing.expectEqual(@as(?u8, null), try x.quietly(&c));
        try std.testing.expectEqual(broken, std.mem.indexOf(u8, c.before, "settings.json cannot be read") != null);
    }
}

/// A signal ends the wait for a provider's list.
const asked_stop: @import("providers/wire.zig").Stop = .{ .ctx = @constCast(@as(*const anyopaque, "")), .f = struct {
    fn f(_: *anyopaque) bool {
        return @import("../sys/shutdown.zig").requested();
    }
}.f };

/// --use: `main` becomes the model called `want`, for this run alone. What is wrong with it, or null.
fn useThis(a: std.mem.Allocator, w: *Who, want: []const u8, main: *?[]const u8) !?[]const u8 {
    const sub_model = @import("chat/sub_model.zig");
    if (try sub_model.isOwn(a, w, want)) {
        main.* = null;
        return if (w.installed or w.fallback() == null) null else "Zinc's own model is not on this computer (zn setup brings it)";
    }
    if (w.s.d.pick(want) != null) {
        main.* = want;
        return null;
    }
    if (try sub_model.find(w, a, want, asked_stop)) |x| {
        try w.s.know(x.provider, x.model); // (not saved: the user did not choose it)
        main.* = try std.fmt.allocPrint(a, "{s}/{s}", .{ x.provider, x.model.id });
        return null;
    }
    var l: std.ArrayList(u8) = .empty;
    for (w.s.d.providers) |*p| try l.print(a, "{s}{s}", .{ if (l.items.len > 0) ", " else "", p.id });
    return try std.fmt.allocPrint(a, "no connected model is called \"{s}\". Connected: {s}. /providers in the chat adds one, /model lists the models.", .{ want, if (l.items.len > 0) l.items else "nobody" });
}

test "--use: a model for this run alone; Zinc's own by name; what is not there is said" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const o = parseArgs(std.testing.io, "/nonexistent", &.{ "-p", "x", "--use", "at-x/big" }).?;
    try std.testing.expectEqualStrings("at-x/big", o.use.?);
    try std.testing.expect(!o.local and !o.named);
    const h = parseArgs(std.testing.io, "/nonexistent", &.{ "-p", "x", "--helper", "at-x/big", "--helper-calls", "2" }).?;
    try std.testing.expectEqualStrings("at-x/big", h.helper.?);
    try std.testing.expectEqual(@as(usize, 2), h.helper_calls);
    var x: @import("chat/who_test.zig").Two = undefined;
    try x.init(&.{}, &.{});
    defer x.deinit();
    try x.connect();
    const a = x.g.ar.allocator();
    const w = &x.w;
    w.installed = true;
    try w.s.connect(.{ .id = "at-y", .name = "Other", .url = "http://127.0.0.1:1/v1", .key = .none });
    _ = try w.s.use("at-y", .{ .id = "team/Small-2", .name = "" });
    try w.s.save();
    const was = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, w.s.file, a, .unlimited);
    var main: ?[]const u8 = w.s.d.main;
    for ([_][2][]const u8{ .{ "at-x/big", "at-x/big" }, .{ "Big One", "at-x/big" }, .{ "at-y/team/Small-2", "at-y/team/Small-2" }, .{ "small", "at-y/team/Small-2" } }) |c| {
        try std.testing.expectEqual(@as(?[]const u8, null), try useThis(a, w, c[0], &main));
        try std.testing.expectEqualStrings(c[1], main.?);
        try std.testing.expect(try w.conn(main.?) != null);
    }
    for ([_][]const u8{ "zinc", "qwen4" }) |n| {
        main = "at-x/big";
        try std.testing.expectEqual(@as(?[]const u8, null), try useThis(a, w, n, &main));
        try std.testing.expect(main == null);
    }
    const no = (try useThis(a, w, "nobody-9", &main)).?;
    try std.testing.expect(std.mem.indexOf(u8, no, "\"nobody-9\". Connected: at-x, at-y.") != null);
    try std.testing.expectEqualStrings(was, try std.Io.Dir.cwd().readFileAlloc(std.testing.io, w.s.file, a, .unlimited));
    // a chat that goes on with a model that was only named once: its provider is asked; another like it is none
    const learn = @import("chat/sub_model.zig").learn;
    try std.testing.expect(try learn(w, a, "at-x/big", asked_stop));
    for ([_][]const u8{ "at-y/Small-2", "at-y/team/none", "gone/big", "at-x" }) |n| try std.testing.expect(!try learn(w, a, n, asked_stop));
}

/// projectHeadless in a folder of its own, for the tests of -p.
fn projectRun(g: *@import("chat/coder_test.zig").Rig, a: std.mem.Allocator, o: Opts, msg: []const u8, input: ?std.Io.File, mode: tools_mod.settings.Mode) !struct { code: u8, out: []const u8, err: []const u8 } {
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const root = try t.dir.realPathFileAlloc(io, ".", a);
    var out: std.Io.Writer.Allocating = .init(a);
    var buf: [4096]u8 = undefined; // as main's: what nobody flushes is lost
    const f = try t.dir.createFile(io, "err", .{ .read = true });
    defer f.close(io);
    var err = f.writer(io, &buf);
    var o_ = o;
    o_.via_dash_p = true;
    o_.cwd = root;
    const x: Ctx = .{ .io = io, .gpa = std.testing.allocator, .arena = a, .home = root, .o = o_, .one_shot = true, .out_tty = false, .message = msg, .input = input, .stdout = &out.writer, .stderr = &err.interface };
    var k: coder_zig.Coder = .{ .project = try Project.onHeap(std.testing.allocator, io, root), .mode = mode };
    defer k.deinit();
    const code = try projectHeadless(x, .{ .port = g.s.port, .data = "", .unit = "" }, &k, true);
    return .{ .code = code, .out = out.written(), .err = try t.dir.readFileAlloc(io, "err", a, .unlimited) };
}

test "-p -: the task is what comes in, and none is a mistake that is said" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("chat/coder_test.zig");
    const io = std.testing.io;
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const a = ar.allocator();
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    try t.dir.writeFile(io, .{ .sub_path = "in", .data = "fix the parser\n" });
    try t.dir.writeFile(io, .{ .sub_path = "none", .data = " \n" });
    var g: rig.Rig = undefined;
    try g.init(&.{ "HTTP/1.1 200 OK\r\n\r\n{}", rig.says("done") });
    defer g.deinit();
    const none = try t.dir.openFile(io, "none", .{});
    defer none.close(io);
    const no = try projectRun(&g, a, .{}, "-", none, .auto);
    try std.testing.expect(no.code != 0);
    try std.testing.expectEqualStrings("zinc: no task: the input is empty\n", no.err);
    const in = try t.dir.openFile(io, "in", .{});
    defer in.close(io);
    const got = try projectRun(&g, a, .{}, "-", in, .auto);
    try std.testing.expectEqualStrings("done\n", got.out);
    try std.testing.expect(std.mem.indexOf(u8, g.s.seen.items[1], "fix the parser") != null);
}

test "-p names what nobody could allow, for people and in its JSON" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("chat/coder_test.zig");
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const a = ar.allocator();
    var g: rig.Rig = undefined;
    try g.init(&.{ "HTTP/1.1 200 OK\r\n\r\n{}", comptime rig.calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a\\\",\\\"content\\\":\\\"1\\\"}" }}), rig.says("I could not.") });
    defer g.deinit();
    const got = try projectRun(&g, a, .{ .out_format = .json }, "make a", null, .manual);
    try std.testing.expectEqual(@as(u8, 0), got.code);
    try std.testing.expect(std.mem.indexOf(u8, got.out, "\"refused\":[\"create a\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, got.err, "zinc: not done: create a. Zinc is set to Manual: it asks before each change.\n") != null);
}

test "-p --allowed-tools: only these are offered and run, and they need no yes" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("chat/coder_test.zig");
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const a = ar.allocator();
    var g: rig.Rig = undefined;
    const w = "{\\\"path\\\":\\\"a\\\",\\\"content\\\":\\\"1\\\"}";
    try g.init(&.{ "HTTP/1.1 200 OK\r\n\r\n{}", comptime rig.calls(&.{ .{ "write_file", w }, .{ "search", "{\\\"pattern\\\":\\\"x\\\"}" } }), rig.says("done") });
    defer g.deinit();
    const bad = try projectRun(&g, a, .{ .allowed_tools = "write_file,grep" }, "make a", null, .manual);
    try std.testing.expect(bad.code != 0 and std.mem.indexOf(u8, bad.err, "no tool grep. There are: read_file") != null);
    const got = try projectRun(&g, a, .{ .allowed_tools = "write_file" }, "make a", null, .manual); // Manual asks: here it was allowed
    try std.testing.expectEqual(@as(u8, 0), got.code);
    const asked = g.s.seen.items;
    const first = asked[asked.len - 2];
    try std.testing.expect(std.mem.indexOf(u8, first, "\"name\":\"write_file\"") != null and std.mem.indexOf(u8, first, "\"name\":\"search\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"zinc_tools_only\":[]") != null);
    try rig.has(asked[asked.len - 1], "Created a, 1 line");
    try rig.has(asked[asked.len - 1], "This tool is not allowed in this run");
    try std.testing.expect(std.mem.indexOf(u8, got.err, "zinc: not done: search. It is not among --allowed-tools.\n") != null);
}

test "-p --no-tools: none is offered and none runs, whoever answers" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const rig = @import("chat/coder_test.zig");
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const a = ar.allocator();
    var g: rig.Rig = undefined;
    try g.init(&.{ "HTTP/1.1 200 OK\r\n\r\n{}", comptime rig.calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a\\\",\\\"content\\\":\\\"1\\\"}" }}), rig.says("done") });
    defer g.deinit();
    _ = try projectRun(&g, a, .{ .no_tools = true }, "make a", null, .auto);
    const asked = g.s.seen.items;
    try std.testing.expect(std.mem.indexOf(u8, asked[asked.len - 2], "\"tools\":") == null);
    try rig.has(asked[asked.len - 1], "This tool is not allowed in this run");
}

test "-p in a folder that is not there says so" {
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const code = try run(std.testing.io, std.testing.allocator, &.{ "-p", "x", "--cwd", "/nonexistent/zinc" }, &out.writer, &err.writer);
    try std.testing.expect(code != 0);
    try std.testing.expectEqualStrings("zinc: no folder /nonexistent/zinc\n", err.written());
}
