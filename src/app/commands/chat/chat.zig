//! `zn chat`: an interactive chat REPL on one engine session (each turn prefills only what
//! is new), or one reply with --prompt or piped stdin.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const config = @import("../../../config.zig");
const engine = @import("../../../engine/models/qwen4/model.zig");
const bpe = @import("../../../engine/tokenizer/bpe.zig");
const wizard = @import("../../setup/wizard.zig");
const gpu_opt = @import("../checks/gpu_opt.zig");
pub const load = @import("../server/load.zig");
const ui = @import("../../terminal_chat/screen/ui.zig");
const startup_ui = @import("../../setup/startup_ui.zig");
const serve = @import("../server/serve.zig");
const Mtp = @import("gen.zig").Mtp;
const turn = @import("../../terminal_chat/turn.zig");
const repl = @import("../../terminal_chat/repl.zig");
const term = @import("../../terminal_chat/screen/term.zig");
const loop = @import("../../terminal_chat/loop.zig");
const cmds = @import("../../terminal_chat/slash_commands/commands.zig");
pub const Remote = @import("../../terminal_chat/who_answers/remote.zig").Remote;
pub const Who = @import("../../terminal_chat/who_answers/who.zig").Who;
const running = @import("../server/running.zig");
const autostart = @import("../server/autostart.zig");
const other_pc = @import("../../terminal_chat/who_answers/other_pc.zig");
const friendly = @import("../../setup/friendly.zig");
const conv_setup = @import("../server/conv_setup.zig");
pub const Store = @import("../../../server/chat_history/conv_store.zig").Store;
const instructions_zig = @import("../../terminal_chat/extensions/instructions.zig");
const skills_zig = @import("../../terminal_chat/extensions/skills.zig");
const headless_zig = @import("../../terminal_chat/headless.zig");
const hc = @import("../server/hclient.zig");
const tools_mod = @import("../../../agent_tools/tools.zig");
pub const Project = tools_mod.project.Project;
const coder_zig = @import("../../terminal_chat/coding/coder.zig");
const text_mod = @import("../../terminal_chat/screen/text.zig");
const start_options = @import("start_options.zig");
const chat_context = @import("chat_context.zig");
const one_answer = @import("one_answer.zig");
pub const usage_text = start_options.usage_text;
pub const Opts = start_options.Opts;
pub const parseArgs = start_options.parseArgs;
const pipedIn = start_options.pipedIn;
pub const Start = start_options.Start;
pub const starts = start_options.starts;
pub const Route = start_options.Route;
pub const route = start_options.route;
pub const Ctx = chat_context.Ctx;
const remoteHeadless = one_answer.remoteHeadless;
pub const projectHeadless = one_answer.projectHeadless;
pub const printAnswer = one_answer.printAnswer;
pub const RemoteAcc = one_answer.RemoteAcc;

/// `zn chat` was typed: with Zinc's own model, whichever another chat had last. `zinc` goes on with that one.
pub var own_first: bool = false;

/// `zinc learn` (commands/learn/learn.zig): teaching instructions for this chat only.
pub var learn_on: bool = false;
pub var learn_text: []const u8 = "";

/// Token savings being compared (Zinc-Bench), off unless the variable is set.
fn onTrial() void {
    const kb = struct {
        fn of(name: [*:0]const u8) ?usize {
            const v = libc.getenv(name) orelse return null;
            const n = std.fmt.parseInt(usize, std.mem.span(v), 10) catch return null;
            return std.math.clamp(n, 1, 48) << 10;
        }
    };
    if (libc.getenv("ZINC_TRY_REPEATS") != null) @import("../../terminal_chat/convo.zig").Convo.skip_repeats = true;
    if (kb.of("ZINC_TRY_SEARCH_KB")) |n| @import("../../../agent_tools/code_lookup/search_out.zig").most = n;
    if (kb.of("ZINC_TRY_READ_KB")) |n| @import("../../../agent_tools/files/project.zig").read_bytes = n;
}

/// A signal ends the wait for a provider's list.
pub const asked_stop: @import("../../other_ai_providers/connection/wire.zig").Stop = .{ .ctx = @constCast(@as(*const anyopaque, "")), .f = struct {
    fn f(_: *anyopaque) bool {
        return @import("../../../operating_systems/shutdown.zig").requested();
    }
}.f };

/// --use: `main` becomes the model called `want`, for this run alone. What is wrong with it, or null.
pub fn useThis(a: std.mem.Allocator, w: *Who, want: []const u8, main: *?[]const u8) !?[]const u8 {
    const sub_model = @import("../../terminal_chat/subagents/sub_model.zig");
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

pub fn run(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !u8 {
    // a chat of another folder was picked at the start: on to it, once all of this one is put away
    defer if (@import("../../terminal_chat/saved_chats/start.zig").then) |*t| {
        stdout.flush() catch {};
        t.go(gpa, args);
        stderr.print("zinc: it could not start in {s}\n", .{std.mem.sliceTo(&t.folder, 0)}) catch {};
        stderr.flush() catch {};
    };
    // Ctrl+C during load/generation: clean stop (exit 130), no stack trace; a second
    // Ctrl+C exits at once (operating_systems/shutdown.zig's watchdog). Installed early so the
    // model load below is covered too; the REPL's raw-mode editor handles its own.
    @import("../../../operating_systems/shutdown.zig").install() catch {};
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home = @import("../../../config.zig").homeDir();
    onTrial();
    var o = parseArgs(io, home, args) orelse {
        const cli_io = @import("../cli_io.zig");
        for (args) |a| if (cli_io.wantsHelp(a)) return cli_io.badFlag(stdout, "chat", a, usage_text);
        for ([_][]const u8{ "--show-thinking", "--no-color", "--ascii-only", "--local", "--no-tools", "--whole-machine", "--verbose", "--no-ascii-only", "--resume", "-p", "--output-format", "--max-turns", "--use", "--helper", "--helper-calls", "--allowed-tools", "--cwd", "--timeout", "--model", "--experts", "--mtp", "--prompt", "--image", "--system", "--think", "--temp", "--top-p", "--top-k", "--presence", "--frequency", "--repetition", "--seed", "--max-tokens", "--gpu", "--threads", "--ctx", "--kv-nvfp4-after", "--kv", "--spec" }) |k| if (std.mem.eql(u8, start_options.fault.flag, k)) return cli_io.badValue(stderr, "chat", k, start_options.fault.v);
        if (std.mem.startsWith(u8, start_options.fault.flag, "-")) return cli_io.badFlag(stderr, "chat", start_options.fault.flag, "`zinc --help` lists them\n");
        try stderr.print("zinc: put a first message in quotes: zinc \"{s} ...\"\n", .{start_options.fault.flag});
        try stderr.flush();
        return @backingInt(config.ExitCode.usage);
    };
    @import("../../terminal_chat/saved_chats/start.zig").my_args = args;
    if (o.restart_handover) {
        // exec'd over a running chat (restart.zig): the state was read and probed
        // by the program that handed it over; here it is taken in, once.
        const h = @import("../../terminal_chat/restart.zig").loadHanded(arena) catch {
            try stderr.writeAll("zinc: the chat handed over to this program could not be read; it was not taken over\n");
            try stderr.flush();
            return @backingInt(config.ExitCode.usage);
        };
        @import("../../terminal_chat/restart.zig").handed = h;
        o.first = null; // (the chat as it stands is resumed, nothing sent again)
        o.then = null;
    }
    if (learn_on) {
        o.learn = true;
        o.learn_text = learn_text;
        o.first_ours = true; // learn's opening message is ours, not the learner's
    } else if (o.restart_learn) {
        // /restart of a learn chat: the new program is in the learning folder (restart.zig),
        // and the teaching note is made again from its progress.txt, as `zinc learn` made it.
        o.learn = true;
        o.learn_text = @import("../learn/learn.zig").note(arena, io, o.cwd orelse ".") catch @import("../learn/learn.zig").teaching;
    }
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
    var one_shot = o.prompt != null or !in_tty;
    if (o.host_child) one_shot = false; // a lasting chat for `zn host`, terminal or none
    // one task with a model named loads it in this process, as ever; a chat has its server
    if (o.named and one_shot) o.local = true;
    if (o.named and !o.local) try absolute(io, arena, &o);
    if (!one_shot and !out_tty and !o.host_child) {
        try stderr.writeAll("zinc: stdout is not a terminal; give --prompt or pipe the message in\n");
        try stderr.flush();
        return @backingInt(config.ExitCode.usage);
    }
    // an interactive chat start: swap in a staged update, and maybe start the daily check in the background
    if (!one_shot) @import("../update.zig").startup(io, arena, home, stderr);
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
    if (!o.local) @import("../../terminal_chat/permissions/here.zig").at(io, target.port);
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
        if (try @import("../../terminal_chat/who_answers/own_model.zig").asked(arena, io, &st, try std.fmt.allocPrint(arena, "{s}/last.json", .{data}), o.resume_id, o.cwd orelse ".")) |by| {
            if (by.len == 0) main = null else if (@import("../../terminal_chat/subagents/sub_model.zig").learn(&who, arena, by, asked_stop) catch false) main = by else if (one_shot) {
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
                @import("../../terminal_chat/permissions/here.zig").at(io, target.port);
                target.key = null;
                server_up = true;
            },
            else => |e| {
                if (@import("../../../operating_systems/shutdown.zig").requested()) return 130;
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
        @import("../../terminal_chat/who_answers/begin.zig").serve_args = try serveArgs(arena, o);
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
                if (o.dir == null and !one_shot and !o.host_child) switch (try @import("../../setup/first_start.zig").run(io, arena, home, ctx.who, stdout)) {
                    .ready => {},
                    .code => |code| return code,
                    .models => {
                        ctx.o.then = o.first;
                        ctx.o.then_ours = o.first_ours;
                        ctx.o.first = "/providers";
                        ctx.o.first_ours = false;
                        return remote(ctx, target, false);
                    },
                };
                if (!one_shot) { // the chat stands at once, and the model comes up behind it
                    ctx.own_start = if (o.host_child) .now else if (own_first and !o.named) .ask else .now;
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
                        who.why = try @import("../../terminal_chat/who_answers/own_start.zig").sentence(arena, who.ownName(), why);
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
    filt.facts.cpu = @import("../../../tests/speed/whole_model/perf_env.zig").cpuName(arena, io);
    defer model.deinit();
    defer @import("../../../engine/experts/loading/small_ram/xtier.zig").stop(); // its driver ends before the unmap (after warm.stop)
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
    @import("../../../server/api/status/friendly_err.zig").ctx_from_ram = fit != null and !o.ctx_given and ctx_cap == fit.?;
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

/// What a chat without tools says of itself at its start.
pub fn noTools(local: bool, flag: bool) []const u8 {
    if (flag) return "No tools in this chat (--no-tools): nothing is run or read here.";
    if (local) return "No tools in this chat: the model runs in this process, so nothing is run or read here. A plain zn chat has them.";
    return "No tools in this chat (they are off in the settings): nothing is run or read here.";
}

/// Whether two names are one model's folder.
pub fn sameDir(io: std.Io, a: std.mem.Allocator, x: []const u8, y: []const u8) bool {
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
pub fn serveArgs(a: std.mem.Allocator, o: Opts) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (o.dir) |v| try out.appendSlice(a, &.{ "--model", v });
    if (o.experts) |v| try out.appendSlice(a, &.{ "--experts", v });
    if (o.mtp) |v| try out.appendSlice(a, &.{ "--mtp", v });
    return out.items;
}

pub fn whyNot(e: anyerror) []const u8 {
    return switch (e) {
        error.Unauthorized => "wants its key: set ZINC_API_KEY",
        error.ConnectionRefused => "is not there any more",
        error.BadReply => "does not answer as a Zinc server does",
        else => @errorName(e),
    };
}

/// A client of the running server: its model, slots and prefix cache.
pub fn remote(x: Ctx, t: running.Target, server_up: bool) !u8 {
    @import("../../../operating_systems/linux/heap.zig").start(2, 256 << 10); // half the memory of a long chat was freed and kept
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
        k.user = @import("../../terminal_chat/screen/term.zig").editable(0) and @import("../../terminal_chat/screen/term.zig").editable(1);
        try x.tellRules(&c, &k);
        if (x.who == null or !other_pc.on(x.who.?)) c.mcp = @import("../../terminal_chat/extensions/mcp.zig").look(x.arena, x.io, x.home, k.project.root) catch .{};
        try x.findHooks(&c, &k);
        if (@import("../../terminal_chat/restart.zig").handed) |h| if (h.jobs.len > 0) if (k.jobs) |s| {
            // background jobs kept running through the exec (restart.zig): tracked again
            const jobs_mod = @import("../../../agent_tools/shell/jobs.zig");
            var list: std.ArrayList(jobs_mod.Jobs.Adopt) = .empty;
            defer list.deinit(x.arena);
            for (h.jobs) |j| try list.append(x.arena, .{
                .id = j.id,
                .name = j.name,
                .command = j.command,
                .tmp = j.tmp,
                .log_name = j.log_name,
                .pid = j.pid,
                .fd = j.fd,
                .from_ms = j.from_ms,
                .told = j.told,
                .said = j.said,
                .heard = j.heard,
                .late = j.late,
                .halted = j.halted,
                .got_text = j.got_text,
                .got_code = j.got_code,
                .got_end = std.meta.stringToEnum(@import("../../../agent_tools/shell/shell.zig").End, j.got_end) orelse .exited,
                .got_ms = j.got_ms,
                .root = j.root,
            });
            s.adopt(list.items, h.jobs_last, h.jobs_before) catch |e| try c.note("/restart: background jobs could not be taken over ({s}).", .{@errorName(e)});
        };
    }
    return x.drive(&c);
}

/// The model's name for people: the server's id, else its folder's name.
pub fn modelLabel(a: std.mem.Allocator, port: u16, path: []const u8) ![]const u8 {
    if (running.probe(a, port)) |h| if (h.get("model")) |v| if (v == .string and v.string.len > 0)
        return @import("../../terminal_chat/who_answers/remote_info.zig").modelName(try a.alloc(u8, v.string.len), v.string);
    return if (path.len > 0) std.fs.path.basename(path) else "a server";
}

/// -p restrictions a running server cannot honour: dropping them would run with more
/// freedom than the user asked for, so they refuse (use --local).
pub fn remoteRefused(o: Opts) ?[]const u8 {
    if (o.allowed_tools != null) return "--allowed-tools";
    if (o.max_turns != 0) return "--max-turns";
    return null;
}

/// The harmless -p flags a running server ignores for a remote turn (named, not dropped silently).
pub fn remoteIgnored(o: Opts, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    const names = .{ .{ "image", "--image" }, .{ "resume_id", "--resume" }, .{ "temp", "--temp" }, .{ "top_p", "--top-p" }, .{ "top_k", "--top-k" }, .{ "presence", "--presence" }, .{ "frequency", "--frequency" }, .{ "repetition", "--repetition" }, .{ "seed", "--seed" }, .{ "max", "--max-tokens" } };
    inline for (names) |n| {
        if (@field(o, n[0]) != null) w.print("{s}{s}", .{ if (w.end == 0) "" else ", ", n[1] }) catch {};
    }
    return w.buffered();
}

test {
    _ = @import("chat_test.zig");
}
