//! What a chat knows about its server, its project and its user.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const config = @import("../../../config.zig");
const engine = @import("../../../engine/models/qwen4/model.zig");
const bpe = @import("../../../engine/tokenizer/bpe.zig");
const turn = @import("../../terminal_chat/turn.zig");
const repl = @import("../../terminal_chat/repl.zig");
const term = @import("../../terminal_chat/screen/term.zig");
const loop = @import("../../terminal_chat/loop.zig");
const cmds = @import("../../terminal_chat/slash_commands/commands.zig");
pub const Remote = @import("../../terminal_chat/who_answers/remote.zig").Remote;
pub const Who = @import("../../terminal_chat/who_answers/who.zig").Who;
const running = @import("../server/running.zig");
const other_pc = @import("../../terminal_chat/who_answers/other_pc.zig");
pub const Store = @import("../../../server/chat_history/conv_store.zig").Store;
const instructions_zig = @import("../../terminal_chat/extensions/instructions.zig");
const skills_zig = @import("../../terminal_chat/extensions/skills.zig");
const headless_zig = @import("../../terminal_chat/headless.zig");
const tools_mod = @import("../../../agent_tools/tools.zig");
const coder_zig = @import("../../terminal_chat/coding/coder.zig");
const chat_zig = @import("chat.zig");
const start_options = @import("start_options.zig");
const one_answer = @import("one_answer.zig");
pub const Project = chat_zig.Project;
pub const Opts = start_options.Opts;
const noTools = chat_zig.noTools;
pub const remote = chat_zig.remote;
const modelLabel = chat_zig.modelLabel;
pub const projectHeadless = one_answer.projectHeadless;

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
    own_start: @import("../../terminal_chat/who_answers/begin.zig").How = .no,
    grounds: bool = true, // tools also in a folder that is no project (chat/ground.zig); never for another program
    input: ?std.Io.File = null, // instead of stdin (tests)

    /// -p's task; `-p -`: all of the input.
    pub fn task(x: Ctx) ![]const u8 {
        if (!std.mem.eql(u8, x.message, "-")) return std.mem.trim(u8, x.message, " \t\r\n");
        var buf: [4096]u8 = undefined;
        var r = (x.input orelse std.Io.File.stdin()).reader(x.io, &buf);
        return std.mem.trim(u8, try r.interface.allocRemaining(x.arena, .limited(64 << 20)), " \t\r\n");
    }

    pub const no_task = "zinc: no task: the input is empty\n";

    /// A provider's model answers (and Zinc's server, when it runs, is there to change to).
    pub fn elsewhere(x: Ctx, t: running.Target, server_up: bool, name: []const u8) !u8 {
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
    pub fn link(x: Ctx, t: running.Target, server_up: bool, root: []const u8) !Remote {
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
        c.learn_text = x.o.learn_text orelse "";
        c.first = x.o.first orelse "";
        c.then = x.o.then orelse "";
        c.first_ours = x.o.first_ours;
        c.then_ours = x.o.then_ours;
        c.asks = x.asks;
        c.own_start = x.own_start;
        if (@import("../../terminal_chat/restart.zig").handed) |h| {
            // a restart exec'd over this chat (restart.zig): it stands as it was
            c.seamless = true;
            c.go_on_at_start = h.resume_work;
            if (h.refill.len > 0) c.refill = x.gpa.dupe(u8, h.refill) catch null;
            if (h.remote_off) c.remote_want = .off;
        }
        if (x.o.via_dash_p) c.by = .script;
        c.pasted.note(x.gpa, &.{x.piped}) catch {};
        c.disp.show_thinking = x.o.show_thinking;
        c.disp.width = if (x.out_tty) term.width(1) else 80;
        c.disp.tty = x.out_tty;
        const s = @import("../../../server/api/settings/settings_api.zig").load(x.arena, x.io, x.home);
        if (!x.one_shot) if (@import("../../../engine/text_generation/thinking/think_level.zig").parse(s.thinking)) |l| {
            c.convo.think = l;
        };
        c.notify = s.chat.notify;
        c.awake.wanted = s.chat.awake;
        c.opens_in = .of(s.chat.editor);
        c.own_screen = !std.mem.eql(u8, s.chat.screen, "terminal");
        c.own_always = std.mem.eql(u8, s.chat.own, "always");
        c.home = x.home;
        c.host_child = x.o.host_child;
        c.remote_want = if (x.o.learn) .off else repl.RemoteMode.of(s.chat.remote); // a learn chat starts no remote control; /remote typed still works
        c.aside_note = s.chat.note;
        c.memory = .{ .gpa = x.gpa, .io = x.io, .on = s.chat.memory, .base = std.fmt.allocPrint(x.arena, "{s}/{s}/memory", .{ x.home, config.dataDirName(x.io, x.home) }) catch return c };
        if (!x.one_shot and std.mem.eql(u8, s.chat.thinking, "all")) c.disp.show_thinking = true;
        if (std.mem.eql(u8, s.chat.thinking, "line")) c.disp.rows_shown = 0;
        c.audit.model = s.superverify.model;
        c.skills = skills_zig.find(x.arena, x.io, config.userHome(x.home), x.o.cwd orelse ".") catch .{};
        c.agents = @import("../../terminal_chat/extensions/claude_agents.zig").find(x.arena, x.io, config.userHome(x.home)) catch .{};
        // saved with the server's conversations (not plain one-shot replies)
        if (!x.one_shot or x.o.resume_id != null or x.o.go_on or (x.o.via_dash_p and b == .remote)) if (x.arena.create(Store)) |st| {
            st.* = .{ .io = x.io, .dir = Store.defaultDir(x.arena, x.io, x.home) catch return c, .sync = false };
            c.store = st;
            if (x.arena.create(@import("../../../operating_systems/pen.zig").Pen)) |p| {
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
        // learn: the folder in Zinc's data folder is the project, not shut ground, though
        // near.zig would call any folder in there a place of Zinc's own things. Nothing
        // else changes: the folder is the learner's project, as a folder they were given.
        const stand = if (x.o.learn) @import("../../terminal_chat/permissions/near.zig").Stand{ .ground = false } else if (x.grounds and !x.o.whole_machine) try @import("../../terminal_chat/permissions/near.zig").look(x.arena, x.io, k.project.root, k.home) else @import("../../terminal_chat/permissions/near.zig").Stand{ .ground = false };
        if (stand.ground) {
            k.ground = try x.arena.create(@import("../../terminal_chat/permissions/ground.zig").Ground);
            k.ground.?.* = .init(x.gpa, k.project.root, stand);
        }
        if (stand.ground or x.o.whole_machine or coder_zig.isProject(k.project.root, config.userHome(x.home))) {
            if (!stand.ground and !x.o.whole_machine) @import("../../../agent_tools/shell/on_path.zig").guard(k.project.root);
            if (!stand.ground) k.held = @import("../../../agent_tools/files/held.zig").Held.from(x.io, k.project.dir, k.project.root); // a chat in a folder above can put a link in its place
            const undo = &k.project.undo;
            undo.base = try std.fmt.allocPrint(x.arena, "{s}/{s}/undo", .{ x.home, config.dataDirName(x.io, x.home) });
            undo.home = config.userHome(x.home);
            @import("../../../agent_tools/undo/undo.zig").sweep(x.gpa, x.io, undo.base, Store.defaultDir(x.arena, x.io, x.home) catch "", std.Io.Clock.real.now(x.io).nanoseconds) catch {};
            k.allow_file = try std.fmt.allocPrint(x.arena, "{s}/{s}/allowed.json", .{ x.home, config.dataDirName(x.io, x.home) });
            // commands only in the sandbox; their HOME (build caches) is kept beside zn's own data
            k.whole = x.o.whole_machine and @import("builtin").os.tag != .windows;
            if (k.whole) k.mode = .auto;
            // in a container none of the user's own logins stand, and a file that a task is about can look like one
            if (k.whole and coder_zig.contained(x.io)) @import("../../other_ai_providers/keep_private/hold.zig").off = true;
            const why = if (k.whole) null else @import("../../../agent_tools/shell/shell.zig").check(x.gpa, x.io);
            if (why) |w| k.no_run = if (@import("builtin").os.tag != .linux) w else try std.fmt.allocPrint(x.arena, "Commands are off: they cannot be kept to the project here ({s}). `zn doctor` says what to do", .{w});
            if (why == null) {
                const dir = try std.fmt.allocPrint(x.arena, "{s}/{s}/cache", .{ x.home, config.dataDirName(x.io, x.home) });
                k.cache = try std.fmt.allocPrint(x.arena, "{s}/run-home", .{dir});
                k.own_dirs = try x.arena.dupe([]const u8, &.{ try std.fmt.allocPrint(x.arena, "{s}/run-tmp", .{dir}), k.cache.? });
                k.lsp = @import("../../../server/api/settings/settings_api.zig").load(x.arena, x.io, x.home).chat.lsp;
                k.tmp = try coder_zig.ownTmp(x.arena, x.io, try std.fmt.allocPrint(x.arena, "{s}/run-tmp", .{dir}));
                const jobs = try x.arena.create(@import("../../../agent_tools/shell/jobs.zig").Jobs);
                jobs.* = .{ .gpa = x.gpa, .io = x.io };
                k.jobs = jobs;
                const own = try std.fmt.allocPrint(x.arena, "{s}/{s}/plugins", .{ x.home, config.dataDirName(x.io, x.home) });
                k.plugins = @import("../../terminal_chat/extensions/plugins.zig").find(x.arena, x.io, own, k.project.root, k.allow_file, &coder_zig.taken) catch .{};
            }
            return true;
        }
        k.project.free();
        return false;
    }

    /// The chat works in this folder, and its models are told how (prompt.zig).
    pub fn tellRules(x: Ctx, c: *repl.Chat, k: *coder_zig.Coder) !void {
        const prompt = @import("../../terminal_chat/prompt.zig");
        const pc = @import("../../../operating_systems/pc.zig");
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
    pub fn findHooks(x: Ctx, c: *repl.Chat, k: *coder_zig.Coder) !void {
        c.hooks = @import("../../terminal_chat/extensions/hooks.zig").find(x.arena, x.io, config.userHome(x.home), k.project.root, k.allow_file, try std.fmt.allocPrint(x.arena, "{s}/{s}/cache", .{ x.home, config.dataDirName(x.io, x.home) })) catch .{};
        k.hooks = &c.hooks;
    }

    pub fn startHooks(x: Ctx, c: *repl.Chat) !void {
        const how: []const u8 = if (c.convo.msgs.items.len > 0) "resume" else "startup";
        c.hook_start = (try c.hook(x.arena, .SessionStart, "source", .{ .string = how })).context;
    }

    pub fn endHooks(x: Ctx, c: *repl.Chat, why: []const u8) void {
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
        if (c.coder) |k| try claudeNotes(x, c, k);
        // the project's .claude/commands and agents, where the user said yes (before what is tainted by them)
        if (c.coder) |k| {
            try @import("../../terminal_chat/extensions/claude_project.zig").load(c, x.arena, x.io, config.userHome(x.home), cwd, k.allow_file, k.project.root);
            if (c.skills.rules.len > 0 or c.agents.all.len > 0) c.setTools();
        }
        // a server cannot tell repo files from the user's own system text: say so
        const from_project = instructions_zig.fromProject(got.labels) or c.skills.fromProject() or c.agents.fromProject();
        if (c.eng == .remote) c.eng.remote.project_instructions = from_project;
        c.memory.rules = from_project;
        // the terminal's own gates read the coder's flags, not the server's: untrusted
        // repo text is in this chat from the start, like web text (questions.zig, Gate)
        if (from_project) {
            if (c.coder) |k| {
                k.web = true;
            }
        }
        try c.setSystemText(c.system_user);
        try c.remember();
    }

    /// Claude Code's notes for this project: in the prompt after a yes (/config), else offered there.
    fn claudeNotes(x: Ctx, c: *repl.Chat, k: *coder_zig.Coder) !void {
        const notes = @import("../../terminal_chat/extensions/claude_memory.zig");
        const got = (notes.look(x.arena, x.io, config.userHome(x.home), k.project.root) catch null) orelse return;
        if (!notes.yes(x.arena, x.io, k.allow_file, k.project.root, got.dir)) {
            c.claude_notes = got.dir;
            return;
        }
        const t = try notes.text(x.arena, got);
        c.instructions.text = if (c.instructions.text.len == 0) t else try std.mem.concat(x.arena, u8, &.{ c.instructions.text, "\n\n", t });
        try notes.readable(x.arena, &c.skills, got);
    }

    /// Headless (harness-only): one task on the local engine with zn's tools, in the
    /// --output-format shape. Exit 0 on a final answer, non-zero on error/timeout.
    pub fn driveHeadless(x: Ctx, c: *repl.Chat, eng: *turn.Engine, tok: *bpe.Tokenizer, model: *engine.Model) !u8 {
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
    pub fn applyFlagSettings(x: Ctx, c: *repl.Chat) !?u8 {
        if (try x.flags(c, true)) |code| return code;
        if (x.o.think == null) if (x.who) |w| @import("../../terminal_chat/who_answers/thinks.zig").follow(w, &c.convo);
        c.leave.on = !x.one_shot;
        const id: ?[]const u8 = x.o.resume_id orelse if (x.o.go_on) try x.lastHere(c) else null;
        if (id) |i| {
            @import("../../terminal_chat/saved_chats/saved.zig").resumeFrom(c, i) catch |e| {
                if (e == error.NoConversation and x.o.resume_id == null) return null; // it was deleted: said already
                if (e == error.NoConversation) return @backingInt(config.ExitCode.usage); // not a fresh chat under another name
                return e;
            };
            const code = try x.flags(c, false); // the chat came with its own settings: what was asked for now counts
            x.restartMode(c);
            x.handedMode(c);
            return code;
        }
        x.restartMode(c);
        x.handedMode(c);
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
        if (try @import("../../terminal_chat/saved_chats/last.zig").of(x.arena, x.io, c.last_file, k.project.root)) |id| return id;
        try c.note("No earlier chat here. This is a new one.", .{});
        return null;
    }

    /// A restart's settings (restart.zig), over the stored chat's and the flags':
    /// thinking, the sampling knobs, the seed and budget, and the user's system text.
    fn handedMode(x: Ctx, c: *repl.Chat) void {
        const h = @import("../../terminal_chat/restart.zig").handed orelse return;
        if (@import("../../../engine/text_generation/thinking/think_level.zig").parse(h.think)) |l| c.convo.think = l;
        c.disp.show_thinking = h.show_thinking;
        const k = c.eng.knobs();
        k.params.* = h.params;
        k.seed.* = h.seed;
        k.max.* = h.max_tokens;
        if (h.system_user.len > 0) c.system_user = x.gpa.dupe(u8, h.system_user) catch c.system_user;
    }

    /// Flags, instructions and hooks of a chat with a screen of its own. What they have to say would
    /// be gone with the screen before that one: the chat says it once it stands. (No chat: at once.)
    pub fn quietly(x: Ctx, c: *repl.Chat) !?u8 {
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
            if (x.unwell.len > 0) try c.note("{s} {s} answers here until then; /model qwen force starts it again.", .{ x.unwell, if (x.who) |w| w.label() else "Another model" });
            if (@import("../../../server/api/settings/settings_api.zig").damaged(x.arena, x.io, x.home)) try c.fail("{s}", .{@import("../../../server/api/settings/settings_api.zig").damaged_text});
            var cmb: [1024]u8 = undefined; // a damaged config.json: defaults hold, and it is said which file
            if (@import("../../setup/wizard.zig").startupProblem(x.io, x.home, &cmb)) |m| try c.fail("{s}", .{m});
            if (x.who) |w| if (w.s.damaged) try c.fail("{s}", .{@import("../../other_ai_providers/models/store.zig").Store.damaged_text});
            try @import("../../terminal_chat/permissions/new_dirs.zig").atStart(c);
            const allowed = @import("../../terminal_chat/permissions/allowed.zig");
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

    /// /restart kept this chat's mode: the new program starts in it, after the resumed
    /// chat's own clearing (coder forget) has had its say.
    fn restartMode(x: Ctx, c: *repl.Chat) void {
        const m = x.o.restart_mode orelse return;
        const k = c.coder orelse return;
        if (std.mem.eql(u8, m, "yolo")) {
            k.yolo = true;
            k.planning = false;
        } else if (std.mem.eql(u8, m, "plan")) {
            k.yolo = false;
            k.planning = true;
        } else if (std.mem.eql(u8, m, "manual")) {
            k.yolo = false;
            k.planning = false;
            k.mode = .manual;
        } else if (std.mem.eql(u8, m, "auto")) {
            k.yolo = false;
            k.planning = false;
            k.mode = .auto;
        }
    }

    /// Flags' settings, then one reply or the interactive session.
    pub fn drive(x: Ctx, c: *repl.Chat) !u8 {
        if (x.one_shot) {
            var cmb: [1024]u8 = undefined; // (as in quietly: a damaged config.json is defaults, said out loud)
            if (@import("../../setup/wizard.zig").startupProblem(x.io, x.home, &cmb)) |m| try c.fail("{s}", .{m});
            if (try x.applyFlagSettings(c)) |code| return code;
            try x.loadInstructions(c);
            try @import("../../terminal_chat/permissions/new_dirs.zig").atStart(c);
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
