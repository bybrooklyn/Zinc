//! One call from another program, from its folder to the report: the chat's own agent
//! (app/terminal_chat/coding/coder.zig) with nobody there to ask, as `zinc -p` runs it. What `zinc` would ask
//! the user about is refused, and nothing in a call can change that: `approve` is never set. The
//! request is marked as another program's (convo.from_program), so the judge finds no yes in it,
//! and the chat counts as one with foreign text from its first word on.
const std = @import("std");
const config = @import("../../config.zig");
const chat = @import("../commands/chat/chat.zig");
const convo = @import("../terminal_chat/convo.zig");
const coder = @import("../terminal_chat/coding/coder.zig");
const saved = @import("../terminal_chat/saved_chats/saved.zig");
const leaving = @import("../terminal_chat/saved_chats/leaving.zig");
const places = @import("../terminal_chat/permissions/places.zig");
const text = @import("../terminal_chat/screen/text.zig");
const Sink = @import("../terminal_chat/turn.zig").Sink;
const Remote = @import("../terminal_chat/who_answers/remote.zig").Remote;
const Store = @import("../../server/chat_history/conv_store.zig").Store;
const cs = @import("../../server/chat_history/conv_store.zig");
const running = @import("../commands/server/running.zig");
const report = @import("report.zig");
const Place = @import("queue.zig").Place;
const Held = @import("../../agent_tools/files/held.zig").Held;
const open = @import("open.zig");
const instructions = @import("../terminal_chat/extensions/instructions.zig");
const Ask = @import("tools.zig").Ask;
const Report = report.Report;
const Allocator = std.mem.Allocator;

pub const Env = struct {
    gpa: Allocator, // for threads
    io: std.Io,
    home: []const u8,
    limit_s: u32 = 45 * 60, // the longest a task may work, and the longest it may wait for its folder
    server: ?struct { port: u16, key: ?[]const u8 = null } = null, // tests: there, and it runs
    net: ?Net = null, // the request came over the network
};

/// What holds for a request from the network besides.
pub const Net = struct {
    who: []const u8, // the key's name
    folders: []const u8, // the file with those the user opened (open.zig), read anew each time
};

/// How a call is told what goes on, and learns that nobody wants it any more.
pub const Turn = struct {
    ctx: *anyopaque,
    gone: *const fn (*anyopaque) bool, // cancelled
    says: *const fn (*anyopaque, []const u8) void, // what it does now; "": still the same

    fn tell(t: Turn, s: []const u8) void {
        t.says(t.ctx, s);
    }
};

/// A call that cannot begin: why, for the model that made it.
pub const Result = union(enum) { report: Report, no: []const u8 };

pub fn run(a: Allocator, env: *const Env, ask: Ask, turn: Turn) !Result {
    var w: Work = .{ .a = a, .env = env, .ask = ask, .turn = turn, .seen = .{ .a = a, .io = env.io } };
    return w.go() catch |e| switch (e) {
        error.No => .{ .no = w.why },
        error.Over => if (w.shut.load(.acquire)) .{ .no = not_open } else .{ .report = .{ .status = if (turn.gone(turn.ctx)) .cancelled else .out_of_time, .why = "Another task was at work in this folder the whole time.", .folder = w.root } },
        else => e,
    };
}

const not_open = "This folder is not open to the network any more.";

const Work = struct {
    a: Allocator,
    env: *const Env,
    ask: Ask,
    turn: Turn,
    seen: report.Seen,
    root: []const u8 = "",
    why: []const u8 = "",
    end: i64 = std.math.maxInt(i64), // on the awake clock, ns
    timed: std.atomic.Value(bool) = .init(false),
    shut: std.atomic.Value(bool) = .init(false), // the user closed the folder to the network
    looked: std.atomic.Value(i64) = .init(0), // when that was last looked up

    fn no(w: *Work, comptime fmt: []const u8, args: anytype) error{ No, OutOfMemory } {
        w.why = try std.fmt.allocPrint(w.a, fmt, args);
        return error.No;
    }

    fn now(w: *const Work) i64 {
        return @intCast(std.Io.Clock.awake.now(w.env.io).nanoseconds);
    }

    fn go(w: *Work) !Result {
        const a = w.a;
        const io = w.env.io;
        const data = try std.fmt.allocPrint(a, "{s}/{s}", .{ w.env.home, config.dataDirName(io, w.env.home) });
        var look = w.ask.kind == .look;
        if (w.ask.kind == .reply) {
            const m = try w.session(data);
            w.root = try w.project(m.folder);
            if (!std.mem.eql(u8, w.root, m.folder)) return w.no("The folder of this session, {s}, leads elsewhere now. Begin a new one with task or look.", .{m.folder});
            look = m.look and !w.ask.change;
        } else w.root = try w.project(w.ask.folder);

        w.end = w.now() + @as(i64, w.env.limit_s) * std.time.ns_per_s;
        var place = try Place.enter(a, io, try std.fmt.allocPrint(a, "{s}/mcp", .{data}), w.root, w.ask.session, !look, .{ .ctx = w, .over = over, .waits = waits });
        defer place.leave();
        w.turn.tell("Starting");
        const t = try w.server();
        const h = try w.hold();
        defer h.close(io);
        w.end = w.now() + @as(i64, w.env.limit_s) * std.time.ns_per_s;
        return .{ .report = try w.chats(t, look, h) };
    }

    /// The folder, looked at anew after the wait and held open from here on. Who can write in the
    /// folder over it, as a task before this one could, may have put a link in its place.
    fn hold(w: *Work) !Held {
        const now_ = try w.project(w.root);
        if (!std.mem.eql(u8, now_, w.root)) return w.moved();
        return Held.of(w.env.io, w.root) catch w.moved();
    }

    fn moved(w: *Work) error{ No, OutOfMemory } {
        return w.no("{s} was moved or replaced meanwhile, so nothing is done there.", .{w.root});
    }

    /// The folder as a project, its links followed.
    fn project(w: *Work, folder: []const u8) ![]const u8 {
        const io = w.env.io;
        if (!std.fs.path.isAbsolute(folder)) return w.no("folder has to be a full path, such as /home/me/project.", .{});
        const root = std.Io.Dir.realPathFileAbsoluteAlloc(io, folder, w.a) catch return w.no("There is no folder {s} on this computer.", .{try report.short(w.a, folder, 300)});
        if ((std.Io.Dir.cwd().statFile(io, root, .{}) catch return w.no("{s} cannot be opened.", .{root})).kind != .directory) return w.no("{s} is a file. Give the folder it is in.", .{root});
        const home = std.Io.Dir.cwd().realPathFileAlloc(io, w.env.home, w.a) catch w.env.home;
        if (!coder.isProject(root, w.env.home) or !coder.isProject(root, home)) return w.no("{s} is no project: it is the user's home folder, or one above it. Give the project's own folder.", .{root});
        // in a terminal the user stands in the folder; here a program names it
        const at: places.Places = .{ .io = io, .root = "/dev/null/none", .home = home };
        switch (try at.of(w.a, "/", root)) {
            .plain, .inside => {},
            else => return w.no("{s} is a place where programs keep settings or logins. Zinc does not work there for another program.", .{root}),
        }
        // (by its name: the list has real paths, and one that became a link since opens nothing else)
        if (w.env.net) |n| for (try open.list(w.a, io, n.folders)) |f| {
            if (places.within(root, f)) break;
        } else return w.no("This folder is not open to the network. On Zinc's computer the user can open it: zinc mcp-server folder add {s}", .{root});
        return root;
    }

    /// What was noted with a conversation that began over MCP. Others are the user's own.
    const Mark = struct { t: []const u8 = "", folder: []const u8 = "", look: bool = false, by: []const u8 = "" };

    fn session(w: *Work, data: []const u8) !Mark {
        const id = w.ask.session;
        const none = "There is no such session. task and look give one with their answer.";
        if (!cs.validId(id)) return w.no(none, .{});
        const s = std.Io.Dir.cwd().readFileAlloc(w.env.io, try std.fmt.allocPrint(w.a, "{s}/conversations/{s}.jsonl", .{ data, id }), w.a, .limited(1 << 30)) catch return w.no(none, .{});
        var last: ?Mark = null;
        var it = std.mem.splitScalar(u8, s, '\n');
        while (it.next()) |l| if (std.mem.startsWith(u8, l, "{\"t\":\"mcp\",")) {
            last = std.json.parseFromSliceLeaky(Mark, w.a, l, .{ .ignore_unknown_fields = true }) catch continue;
        };
        const m = last orelse return w.no(none, .{});
        if (w.env.net) |n| if (!std.mem.eql(u8, n.who, m.by)) return w.no(none, .{});
        return m;
    }

    /// The server with the model, started when there is none.
    fn server(w: *Work) !running.Target {
        const a = w.a;
        const io = w.env.io;
        if (w.env.server) |s| return .{ .port = s.port, .key = s.key, .data = "", .unit = "" };
        const t = running.target(io, a, w.env.home);
        if (running.probe(a, t.port) != null) return t;
        w.turn.tell("Starting Zinc's server and loading the model");
        const dir = @import("../commands/server/load.zig").defaultModelDir(io, a, w.env.home) catch return w.no("Zinc has no model on this computer yet. The user can run: zn setup", .{});
        var tick: Tick = .init(w);
        var err: std.Io.Writer.Allocating = .init(a);
        if (!try @import("../commands/server/autostart.zig").ensureServer(io, a, w.env.home, t, dir, &tick.w, &err.writer, .{})) return w.no("Zinc's server did not start.\n{s}", .{try text.utf8Clean(a, err.written())});
        return t;
    }

    /// The launcher writes how long it waits already: a sign of life for the other side.
    const Tick = struct {
        w: std.Io.Writer,
        of: *Work,
        buf: [256]u8 = undefined,

        fn init(w: *Work) Tick {
            return .{ .of = w, .w = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} } };
        }
        fn drain(x: *std.Io.Writer, d: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const t: *Tick = @fieldParentPtr("w", x);
            t.of.turn.tell("");
            var n: usize = 0;
            for (d[0 .. d.len - 1]) |s| n += s.len;
            return n + d[d.len - 1].len * splat;
        }
    };

    fn chats(w: *Work, t: running.Target, look: bool, held: Held) !Report {
        const a = w.a;
        const io = w.env.io;
        const gpa = w.env.gpa;
        var r = Remote.init(gpa, a, t.port, t.key) catch |e| return w.no("Zinc's server at port {d} does not answer ({s}).", .{ t.port, @errorName(e) });
        r.patience_ms = 90_000;
        r.web = true; // what the program sends can come from anywhere
        var sunk: std.Io.Writer.Discarding = .init(&.{});
        var log: std.Io.Writer.Allocating = .init(a);
        var x: chat.Ctx = .{ .io = io, .gpa = gpa, .arena = a, .home = w.env.home, .o = .{ .cwd = w.root, .via_dash_p = true, .no_color = true }, .one_shot = true, .out_tty = false, .message = "", .stdout = &sunk.writer, .stderr = &log.writer, .grounds = false };
        var k: coder.Coder = undefined;
        if (!try x.openProject(&k)) return w.no("Zinc's tools are switched off in its settings, so it can do nothing in a folder.", .{});
        defer k.deinit();
        if (k.tmp) |p| k.tmp = try std.fmt.allocPrint(a, "{s}/{d}", .{ p, count.fetchAdd(1, .monotonic) }); // others work in this process too, and `deinit` deletes it
        if (!std.mem.eql(u8, k.project.root, w.root) or !held.is(io, k.project.dir)) return w.moved();
        k.held = held;
        k.planning = look;
        k.plan_note = convo.look_on;
        k.time = .of(w.end, @floatFromInt(w.env.limit_s));
        if (w.env.net != null) {
            k.fenced = true;
            if (k.cache) |p| k.cache = try std.fmt.allocPrint(a, "{s}-net", .{p}); // none of what the user's own builds left
            // the user's own plugins only say no here: their tools are not told to who asks
            if (k.plugins.tools.len > 0) {
                const p: @TypeOf(k.plugins) = @import("../terminal_chat/extensions/plugins.zig").find(a, io, "", w.root, k.allow_file, &coder.taken) catch .{};
                k.plugins.tools = p.tools;
            }
        }
        var c = x.chat(.{ .remote = &r });
        defer c.deinit(); // before the project's: it still uses that
        c.attached.off = true;
        c.by = .agent;
        c.last_file = "";
        if (c.store) |s| { // (nobody waits for an answer to a key here, and what is said to be done has to be on the drive)
            s.sync = true;
            s.pen = null;
        }
        if (r.who) |w_| w_.pen = null;
        if (w.env.net != null) c.skills = .{};
        try x.tellRules(&c, &k);
        var hooks = @import("../terminal_chat/extensions/hooks.zig").find(a, io, w.env.home, w.root, k.allow_file, try std.fmt.allocPrint(a, "{s}/{s}/cache", .{ w.env.home, config.dataDirName(io, w.env.home) })) catch null;
        if (hooks) |*h| k.hooks = h; // the user's own, around each tool
        c.to = w.sink();
        c.notify = false;
        var own: leaving.Own = .{};
        defer own.close(io);
        if (w.ask.session.len > 0) {
            const busy = "This session is open in a terminal of the user's now.";
            if (c.store) |s| own = try leaving.own(a, io, s.dir, w.ask.session) orelse return w.no(busy, .{});
            saved.resumeFrom(&c, w.ask.session) catch return w.no("This session cannot be read any more.", .{});
            if (k.project.undo.lacks == .busy) return w.no(busy, .{});
            r.web = true;
        }
        if (w.env.net != null) x.home = "/dev/null"; // the user's own instructions stay here
        // (over the network only the project's own: those of a repository around it lie outside)
        if (w.env.net == null or (try instructions.chain(a, io, w.root)).len == 1) try x.loadInstructions(&c) else try c.setSystemText(c.system_user);
        if (!held.still(io, w.root)) return w.moved();

        const at = c.convo.msgs.items.len;
        const failed: ?anyerror = if (c.send(try std.mem.concat(a, u8, &.{ convo.from_program, try text.utf8Clean(a, w.ask.prompt) }))) |_| null else |e| e;
        var out: Report = .{ .status = .answered, .folder = w.root };
        if (c.conv_id) |id| {
            out.session = try a.dupe(u8, id);
            // (a chat that was shortened goes on under a new id)
            if (c.store) |s| try s.append(a, id, .{ .t = "mcp", .folder = w.root, .look = look, .by = if (w.env.net) |n| n.who else "" });
        }
        const last: convo.Msg = c.convo.last() orelse .{ .role = .assistant, .content = "" };
        const words = if (last.role == .assistant and (failed == null or c.convo.msgs.items.len > at)) std.mem.trim(u8, last.content, " \r\n\t") else "";
        out.answer = try report.short(a, words, report.max_answer);
        const gone = w.turn.gone(w.turn.ctx);
        if (!gone and w.shut.load(.acquire)) {
            out.status = .failed;
            out.why = not_open;
        } else if (!gone and !held.still(io, w.root)) {
            out.status = .failed;
            out.why = "the folder was moved or replaced while it worked.";
        } else if (gone or w.timed.load(.acquire)) {
            out.status = if (gone) .cancelled else .out_of_time;
            out.why = if (gone) "It was cancelled." else try std.fmt.allocPrint(a, "its {d} minutes were up. reply goes on from here.", .{w.env.limit_s / 60});
        } else if (failed != null or c.cut or words.len == 0) {
            out.status = .failed;
            out.why = if (failed) |e| (if (e == error.ReplyFailed) lastError(log.written()) else @errorName(e)) else if (c.cut) "the answer was cut at its longest." else "it ended without an answer.";
        }
        if (k.jobs) |s| for (s.list.items) |j| {
            const done = j.done.load(.acquire);
            const code: ?i32 = if (done) if (j.got) |g| (if (g.end == .exited) g.code else null) else |_| null else null;
            try w.seen.ran(j.name, if (code) |n| try std.fmt.allocPrint(a, "exit {d}, in the background", .{n}) else if (done) "stopped" else "was still running in the background, and is ended now", code);
        };
        try report.files(a, &k.project.undo, &out);
        out.commands = w.seen.commands.items;
        out.more_commands = w.seen.left_out;
        out.refused = w.seen.refused.items;
        if (out.files.len > 0 and out.session.len > 0) out.undo = try std.fmt.allocPrint(a, "in a terminal in {s}: zinc --resume {s}, then /undo", .{ w.root, out.session });
        return out;
    }

    // what the chat calls while it runs; its subagents do from threads of their own

    fn sink(w: *Work) Sink {
        return .{ .ctx = w, .thinking = piece, .text = piece, .stop = over, .again = @import("../terminal_chat/turn.zig").unseen, .progress = progress, .tool_start = begins, .tool = ends, .denied = denied, .ran = ran };
    }

    fn of(ctx: *anyopaque) *Work {
        return @ptrCast(@alignCast(ctx));
    }
    fn over(ctx: *anyopaque) bool {
        const w = of(ctx);
        w.turn.tell("");
        if (w.turn.gone(w.turn.ctx) or w.closed()) return true;
        if (w.now() < w.end) return false;
        w.timed.store(true, .release);
        return true;
    }
    /// Whether the user has closed the folder to the network. Looked up every two seconds.
    fn closed(w: *Work) bool {
        const n = w.env.net orelse return false;
        const t = w.now();
        const was = w.looked.load(.acquire);
        if (w.shut.load(.acquire) or t - was < 2 * std.time.ns_per_s or w.looked.cmpxchgStrong(was, t, .acq_rel, .monotonic) != null) return w.shut.load(.acquire);
        var ar: std.heap.ArenaAllocator = .init(w.env.gpa);
        defer ar.deinit();
        for (open.list(ar.allocator(), w.env.io, n.folders) catch return false) |f| if (places.within(w.root, f)) return false;
        w.shut.store(true, .release);
        return true;
    }
    fn waits(ctx: *anyopaque) void {
        of(ctx).turn.tell("Waiting: another task is at work in this folder");
    }
    fn piece(_: *anyopaque, _: []const u8) anyerror!void {}
    fn progress(ctx: *anyopaque, done: usize, all: usize) void {
        if (done < all) of(ctx).turn.tell("Reading");
    }
    fn begins(ctx: *anyopaque, line: []const u8) anyerror!void {
        of(ctx).turn.tell(line);
    }
    fn ends(ctx: *anyopaque, _: []const u8, sum: []const u8, _: []const u8, _: bool, _: i64) anyerror!void {
        of(ctx).turn.tell(sum);
    }
    fn denied(ctx: *anyopaque, what: []const u8, why: []const u8) anyerror!void {
        try of(ctx).seen.denied(what, why);
    }
    fn ran(ctx: *anyopaque, cmd: []const u8, how: []const u8, code: ?i32) anyerror!void {
        try of(ctx).seen.ran(cmd, how, code);
    }
};

var count: std.atomic.Value(u32) = .init(0);

/// The chat's last "error: ..." line, as it told it.
fn lastError(log: []const u8) []const u8 {
    const at = std.mem.lastIndexOf(u8, log, "error: ") orelse return "the model did not answer.";
    return std.mem.sliceTo(log[at + 7 ..], '\n');
}
