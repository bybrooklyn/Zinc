//! task: the model hands a piece of work to a subagent, the same model in a conversation of its
//! own with the same tools. Only the subagent's answer comes back, so a review or a long read
//! does not fill the chat. Its prompt starts with the chat's own system text and tools, which
//! the server holds already. Several of one reply work side by side (`side`): their requests
//! run together, their tools one at a time.
const std = @import("std");
const convo = @import("convo.zig");
const turn = @import("turn.zig");
const coder = @import("coder.zig");
const panel = @import("panel.zig");
const tool = @import("../../tools/tool.zig");
const text = @import("text.zig");
const One = @import("crew.zig").One;
const Pane = @import("pane.zig").Pane;
const does = @import("does.zig");
const Chat = @import("repl.zig").Chat;
const who = @import("who.zig");
const trim = @import("trim.zig");
const self_zig = @import("self.zig");
const Allocator = std.mem.Allocator;
const Answer = coder.Coder.Answer;

pub const name = "task";

/// For Zinc's own model: its subagents share one card, and are slower than doing it itself.
pub const json =
    \\{"type":"function","function":{"name":"task","description":"Give a long read or a wide search to a subagent. It starts fresh with the same tools, thinks for itself, and only its answer comes back. It saves room in this chat, not time. It cannot see this conversation: put all it needs into prompt, and say what the answer must contain.","parameters":{"type":"object","properties":{"title":{"type":"string","description":"three to six words"},"prompt":{"type":"string"}},"required":["title","prompt"]}}}
;

/// For a provider's model.
pub const json_far =
    \\{"type":"function","function":{"name":"task","description":"Give a self-contained piece of work to a subagent. It starts fresh with the same tools, thinks for itself, and only its answer comes back. Good for a review of a file, a wide search, a long read. Several task calls in one reply work side by side: one for each file or question. It cannot see this conversation: put all it needs into prompt, and say what the answer must contain.","parameters":{"type":"object","properties":{"title":{"type":"string","description":"three to six words"},"prompt":{"type":"string"}},"required":["title","prompt"]}}}
;

/// The same with `model`: the names of the models it can be given to. `scout`: the one the user
/// picked for those that only search ("": none).
pub fn withModels(a: Allocator, tools: []const u8, names: []const []const u8, scout: []const u8) ![]const u8 {
    const end = "\"prompt\":{\"type\":\"string\"}}";
    const list = try std.json.Stringify.valueAlloc(a, names, .{});
    const small = if (scout.len > 0) try std.fmt.allocPrint(a, "A task that only searches or reads goes to {s}: the user wants that. ", .{scout}) else "";
    const about = try std.json.Stringify.valueAlloc(a, try std.mem.concat(a, u8, &.{ "another model for it; leave it out to do it with your own. ", small, "Others than zinc cost the user money: only for a hard piece, or when the user asks" }), .{});
    const more = try std.fmt.allocPrint(a, "\"prompt\":{{\"type\":\"string\"}},\"model\":{{\"type\":\"string\",\"enum\":{s},\"description\":{s}}}}}", .{ list, about });
    return std.mem.replaceOwned(u8, a, tools, end, more);
}

const rules = "\n\nYou are a subagent for this one task: nobody sees your steps, only your last message. Look at everything the task names before you answer, and think as long as it needs. Your last message is the answer itself: every finding with file:line, or with the address of the page it is from, the most important first, each in as few words as are still clear. Say what you did not look at or could not find.";
const max_replies = 80;
const max_answer = 24 << 10;
// where the chat's own level is auto: tokens a reply, and of all its replies; then short looks
const think = 16 << 10;
const think_all = 32 << 10; // about 7 minutes of an 8 GB card
const think_after = 512;
const side = 2; // at work together; the chat's own slot stays its own

/// A call from its start to its answer.
const Job = struct {
    arena: std.heap.ArenaAllocator,
    x: convo.Call,
    title: []const u8 = "a task",
    prompt: ?[]const u8 = null,
    model: []const u8 = "", // who does it; "": the chat's own
    why: []const u8 = "prompt is missing", // where there is no prompt
    row: ?*One = null,
    steps: usize = 0,
    ms: i64 = 0,
    got: Got = .{ .ok = false, .text = "It did not run." },

    /// Where its work is drawn for who wants to look.
    fn pane(j: *const Job) ?*Pane {
        return if (j.row) |x| x.pane else null;
    }
};

const Got = struct { ok: bool = true, stop: bool = false, text: []const u8 };

/// All the tasks among a reply's calls. One answer for each call; the other calls' are null.
pub fn runAll(c: *Chat, a: Allocator, calls: []const convo.Call, sink: turn.Sink) ![]?Answer {
    const out = try a.alloc(?Answer, calls.len);
    @memset(out, null);
    var jobs: std.ArrayList(*Job) = .empty;
    defer for (jobs.items) |j| j.arena.deinit();
    for (calls) |x| if (std.mem.eql(u8, x.name, name)) {
        const j = try a.create(Job);
        j.* = .{ .arena = .init(c.gpa), .x = x };
        try jobs.append(a, j);
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, x.args, .{}) catch continue;
        if (v != .object) continue;
        j.prompt = tool.str(v.object, "prompt");
        if (tool.str(v.object, "title")) |t| j.title = t;
        if (tool.str(v.object, "model")) |m| j.model = m;
    };
    if (jobs.items.len == 0) return out;
    c.disp.crew.start();
    defer c.disp.crew.over();
    for (jobs.items) |j| {
        j.row = c.disp.crew.add(j.title);
        const x = j.row orelse continue;
        const p = Pane.create(c.disp.crew.gpa, c.disp.crew.dock orelse continue, &c.disp) catch continue;
        p.disp.said(j.prompt orelse j.title) catch {}; // its task, all of it
        x.pane = p;
    }
    if (sink.tool_start) |f| try f(sink.ctx, if (jobs.items.len == 1) "1 subagent at work" else try std.fmt.allocPrint(a, "{d} subagents at work", .{jobs.items.len}));
    // whether others may be asked is settled before they start
    for (jobs.items) |j| if (j.model.len > 0 and !std.mem.eql(u8, j.model, who.zinc)) {
        const w = if (c.eng == .remote) c.eng.remote.who else null;
        if (w == null or !try w.?.may(a, j.model, sink)) {
            j.prompt = null;
            j.why = who.not_allowed ++ "Give it out without model, or do it yourself.";
        }
    };
    var team: Team = .{ .c = c, .jobs = jobs.items, .to = sink };
    const slots = if (c.eng == .remote) c.eng.remote.slots -| 1 else 1;
    var away: usize = 0; // those that other computers work on do not wait for this one's slots
    for (jobs.items) |j| away += @intFromBool(if (j.model.len > 0) !std.mem.eql(u8, j.model, who.zinc) else c.eng == .remote and c.eng.remote.far() != null);
    const n = @min(jobs.items.len, @max(1, @min(slots, @import("debug_env").subagents() orelse side)) + @min(away, 4));
    var threads: [8]std.Thread = undefined;
    var up: usize = 0;
    while (up + 1 < @min(n, threads.len)) : (up += 1) threads[up] = std.Thread.spawn(.{}, Team.work, .{&team}) catch break;
    team.work(); // this thread is one of them
    for (threads[0..up]) |t| t.join();
    var i: usize = 0;
    for (calls, out) |x, *o| if (std.mem.eql(u8, x.name, name)) {
        o.* = try tell(a, jobs.items[i], sink);
        i += 1;
        if (i < jobs.items.len) continue;
        const more = if (c.coder) |k| try k.news(a) else ""; // what ended meanwhile in the background
        if (more.len > 0) o.*.?.text = try std.mem.concat(a, u8, &.{ o.*.?.text, "\n", more });
    };
    return out;
}

/// Its line in the chat, and its answer for the model.
fn tell(a: Allocator, j: *Job, sink: turn.Sink) !Answer {
    const say = try a.dupe(u8, j.got.text);
    const call = try std.json.Stringify.valueAlloc(a, .{ .name = j.x.name, .arguments = j.x.args }, .{});
    const sum = try std.fmt.allocPrint(a, "Subagent{s}{s}: {s}, {d} step{s}", .{ if (j.model.len > 0) " on " else "", j.model, j.title, j.steps, if (j.steps == 1) "" else "s" });
    if (sink.tool) |f| try f(sink.ctx, call, sum, say, j.got.ok, j.ms); // (its first lines; Ctrl+O shows all)
    if (sink.tool_all) |f| try f(sink.ctx, say);
    return .{ .text = say, .stop = j.got.stop, .step = .{ .sum = sum, .show = say, .ok = j.got.ok, .ms = j.ms } };
}

const Team = struct {
    c: *Chat,
    jobs: []*Job,
    to: turn.Sink,
    next: std.atomic.Value(usize) = .init(0),
    /// the project, the questions and the chat's own state: one subagent at a time
    mu: std.Io.Mutex = .init,

    fn work(t: *Team) void {
        while (true) {
            const i = t.next.fetchAdd(1, .monotonic);
            if (i >= t.jobs.len) return;
            const j = t.jobs[i];
            const io = t.c.io;
            const t0 = std.Io.Clock.awake.now(io).nanoseconds;
            t.c.disp.crew.begin(j.row);
            j.got = if (j.prompt) |p| one(t, j, p) catch |e| Got{ .ok = false, .text = @errorName(e) } else .{ .ok = false, .text = j.why };
            j.ms = @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds - t0, std.time.ns_per_ms));
            if (j.pane()) |p| p.over(if (j.got.ok) "" else j.got.text, j.ms) catch {};
            t.c.disp.subOver(j.row, j.got.ok, j.got.text);
        }
    }
};

fn one(t: *Team, j: *Job, prompt: []const u8) !Got {
    const c = t.c;
    const k = c.coder orelse return .{ .ok = false, .text = "there is no project to work in" };
    if (c.eng != .remote) return .{ .ok = false, .text = "subagents need a running server" };
    const a = j.arena.allocator();
    const crew = &c.disp.crew;
    var q: Quiet = .{ .t = t, .j = j, .own = if (j.pane()) |p| p.disp.sink() else null };
    defer c.gpa.free(q.change);
    var r = c.eng.remote.*;
    r.ahead = null;
    r.hour = false;
    r.once = true;
    r.conv_id = ""; // its own (these pointed into the other's buffers)
    r.resumed_conv_id = null;
    r.err_msg = "";
    r.own = .{ .pasted = &c.pasted, .convo = &c.convo }; // its first message is the model's
    r.foreign = r.foreign or k.web or k.private;
    var system = c.convo.system;
    if (r.who) |w| if (j.model.len > 0) {
        const own = std.mem.eql(u8, j.model, who.zinc);
        const m: ?*const @import("../providers/conn.zig").Conn = if (own) null else try w.conn(j.model) orelse return .{ .ok = false, .text = "There is no model of that name here." };
        if (own and !w.zinc) return .{ .ok = false, .text = "Zinc's own model does not run here." };
        if (own) r.who = null else r.as = m;
        w.fit(&r, m);
        if ((r.far() != null) != (c.eng.remote.far() != null)) r.project = try w.tools(a, !own);
    };
    const self = try self_zig.line(a, self_zig.ownName(c), self_zig.where(c), r.far(), c.convo.think);
    if (j.model.len > 0) system = try c.systemFor(a, r.far() != null, self);
    // (else behind its task: what the chat's own model has read already stays as it is)
    const told = std.mem.eql(u8, self_zig.in(system), self);
    var cv: convo.Convo = .init(c.gpa);
    defer cv.deinit();
    cv.system = system;
    cv.think = c.convo.think;
    cv.search = if (r.far()) |x| (if (c.convo.first(x.by)) |f| f.search else c.convo.search) else false;
    var left: usize = think_all;
    try cv.add(.{ .role = .user, .content = try std.mem.concat(a, u8, &.{ prompt, rules, if (told) "" else "\n\n", if (told) "" else self }) });
    var fresh: usize = 0;
    const size: trim.Of = .{ .r = &r, .cv = &cv, .fresh = &fresh };
    r.last.context = 0;
    r.keep = &cv;
    var asked = false; // for an answer it did not write
    var same: Same = .{};
    for (0..max_replies) |_| {
        if (c.convo.think == .auto and !asked and r.far() == null) cv.think = .{ .tokens = @max(think_after, @min(think, left)) };
        if (j.pane()) |p| p.disp.begin();
        const got = size.reply(q.sink());
        if (j.pane()) |p| p.disp.end() catch {};
        var rep = got catch |e| return if (e == error.Interrupted and k.time.closing(c.io)) too_late else .{ .ok = false, .stop = e == error.Interrupted, .text = try std.fmt.allocPrint(a, "The subagent stopped: {s}", .{if (e == error.Server) (if (r.wrong.kind != null) try r.wrong.told(a) else r.err_msg) else @errorName(e)}) };
        defer rep.deinit(c.gpa);
        left -|= rep.reasoning.len / 4;
        crew.wrote(j.row, 0);
        if (j.pane()) |p| p.disp.counted(rep.stats.tokens);
        q.lock();
        defer q.unlock();
        // what it read stands behind its answer in the chat
        k.web = k.web or r.web;
        c.eng.remote.web = c.eng.remote.web or r.web;
        r.foreign = r.foreign or k.web or k.private;
        c.disp.counted(rep.stats.tokens);
        if (rep.calls.len == 0) {
            const s = std.mem.trim(u8, rep.text, " \r\n\t");
            if (s.len > 0) return .{ .text = try @import("cited.zig").under(a, try a.dupe(u8, text.completePrefix(s[0..@min(s.len, max_answer)])), cv.msgs.items) };
            if (k.time.closing(c.io)) return too_late;
            if (asked) return .{ .ok = false, .text = "The subagent ended without an answer." };
            asked = true; // it is all in its thinking, which ran to its limit
            if (r.far() == null) cv.think = .off; // (at a provider another level would cost its cache)
            try cv.add(.{ .role = .user, .content = try convo.answerNow(a, rep.reasoning, false) });
            continue;
        }
        const counted = cv.msgs.items.len + 1;
        try cv.add(.{ .role = .assistant, .content = rep.text, .reasoning = rep.reasoning, .calls = rep.calls, .by = rep.by, .proof = rep.proof, .searched = rep.searched, .brief = try convo.gist(cv.arena.allocator(), rep.text, rep.calls) });
        for (rep.calls, 1..) |y, n| {
            if (rep.doneFor(y.id)) |m| {
                try cv.add(m);
                continue;
            }
            k.rest = rep.calls[n..];
            var arena = std.heap.ArenaAllocator.init(c.gpa);
            defer arena.deinit();
            j.steps += 1;
            const s = q.sink();
            k.helper = true; // (under the team's lock)
            defer k.helper = false;
            same.swap(k);
            defer same.swap(k);
            const ans: Answer = if (std.mem.eql(u8, y.name, name)) .{ .text = "A subagent has no subagents: do it yourself." } else try k.call(arena.allocator(), y, s);
            try cv.add(try c.resultOf(arena.allocator(), y.id, ans));
            if (k.time.closing(c.io)) return too_late;
            if (s.stop(s.ctx)) return .{ .ok = false, .stop = true, .text = "The user stopped the subagent." };
            if (ans.stop) return .{ .ok = false, .text = "The subagent was stuck on the same call." };
        }
        // (its long reads would fill the context: old ones go as in the chat)
        fresh = size.since(counted);
        _ = try size.slim(trim.full(c));
        _ = try size.fit();
    }
    return .{ .ok = false, .text = "The subagent used up its steps without an answer. Give it a smaller piece, or do it here." };
}

/// How often its last call came in a row. Several that begin alike are not one that is stuck, and the
/// chat's own count goes on behind them.
const Same = struct {
    last: u64 = 0,
    again: usize = 0,

    fn swap(s: *Same, k: *coder.Coder) void {
        std.mem.swap(u64, &s.last, &k.last);
        std.mem.swap(usize, &s.again, &k.again);
    }
};

const too_late: Got = .{ .ok = false, .text = "The time for this run is nearly over, so the subagent was ended before it had an answer." };

/// A subagent's steps show in its row and its own view; a question of its is asked in the chat.
const Quiet = struct {
    t: *Team,
    j: *Job,
    own: ?turn.Sink, // its view
    change: []u8 = &.{}, // what it was asked about: the view gets it once it is made
    held: bool = false, // this thread has the team's lock

    fn lock(q: *Quiet) void {
        q.t.mu.lockUncancelable(q.t.c.io);
        q.held = true;
    }
    fn unlock(q: *Quiet) void {
        q.held = false;
        q.t.mu.unlock(q.t.c.io);
    }

    fn sink(q: *Quiet) turn.Sink {
        const to = &q.t.to;
        return .{
            .ctx = q,
            .thinking = thinks,
            .text = says,
            .again = again,
            .wrote = wrote,
            .writing = if (q.own != null) writing else null,
            .progress = if (q.own != null) progress else null,
            .waits = if (q.own != null) waits else null,
            .tool_all = if (q.own != null) all else null,
            .stop = stop,
            .tool_start = start,
            .tool = done,
            .diff = if (to.diff != null) diff else null,
            .approve = if (to.approve != null) approve else null,
            .denied = if (to.denied != null) denied else null,
            .ran = if (to.ran != null) ran else null,
            .questions = if (to.questions != null) questions else null,
        };
    }

    fn of(ctx: *anyopaque) *Quiet {
        return @ptrCast(@alignCast(ctx));
    }
    fn thinks(ctx: *anyopaque, s: []const u8) anyerror!void {
        const q = of(ctx);
        q.t.c.disp.crew.wrote(q.j.row, null);
        if (q.own) |o| try o.thinking(o.ctx, s);
    }
    fn says(ctx: *anyopaque, s: []const u8) anyerror!void {
        const q = of(ctx);
        q.t.c.disp.crew.wrote(q.j.row, null);
        if (q.own) |o| try o.text(o.ctx, s);
    }
    fn again(ctx: *anyopaque, why: []const u8) anyerror!void {
        if (of(ctx).own) |o| try o.again.?(o.ctx, why);
    }
    fn wrote(ctx: *anyopaque, n: usize) void {
        const q = of(ctx);
        q.t.c.disp.crew.wrote(q.j.row, n);
        if (q.own) |o| o.wrote.?(o.ctx, n);
    }
    fn writing(ctx: *anyopaque, tool_: []const u8, what: []const u8, lines: usize, tokens: usize) void {
        const o = &of(ctx).own.?;
        o.writing.?(o.ctx, tool_, what, lines, tokens);
    }
    fn progress(ctx: *anyopaque, n: usize, whole: usize) void {
        const o = &of(ctx).own.?;
        o.progress.?(o.ctx, n, whole);
    }
    fn waits(ctx: *anyopaque, name_: []const u8) void {
        const o = &of(ctx).own.?;
        if (o.waits) |f| f(o.ctx, name_);
    }
    fn all(ctx: *anyopaque, s: []const u8) anyerror!void {
        const o = &of(ctx).own.?;
        try o.tool_all.?(o.ctx, s);
    }
    fn stop(ctx: *anyopaque) bool {
        const q = of(ctx);
        if (q.t.c.coder) |k| if (k.time.closing(q.t.c.io)) return true; // (what is left is for the chat's answer)
        return q.t.to.stop(q.t.to.ctx);
    }
    fn start(ctx: *anyopaque, line: []const u8) anyerror!void {
        const q = of(ctx);
        var ar: std.heap.ArenaAllocator = .init(q.t.c.gpa);
        defer ar.deinit();
        q.t.c.disp.crew.doing(q.j.row, try does.line(ar.allocator(), line));
        if (q.own) |o| try o.tool_start.?(o.ctx, line);
    }
    /// A step that ended, the server's own (a page, a search) among them.
    fn done(ctx: *anyopaque, call: []const u8, sum: []const u8, show: []const u8, ok: bool, ms: i64) anyerror!void {
        const q = of(ctx);
        var ar: std.heap.ArenaAllocator = .init(q.t.c.gpa);
        defer ar.deinit();
        q.t.c.disp.crew.doing(q.j.row, try does.step(ar.allocator(), call, sum, show, ok));
        if (!q.held) q.j.steps += 1; // (else it is counted with its call)
        if (q.own) |o| try o.tool.?(o.ctx, call, sum, if (show.len == 0 and ok) q.change else show, ok, ms);
        q.t.c.gpa.free(q.change);
        q.change = &.{};
    }
    fn denied(ctx: *anyopaque, what: []const u8, why: []const u8) anyerror!void {
        const to = &of(ctx).t.to;
        return to.denied.?(to.ctx, what, why);
    }
    fn ran(ctx: *anyopaque, cmd: []const u8, how: []const u8, code: ?i32) anyerror!void {
        const to = &of(ctx).t.to;
        return to.ran.?(to.ctx, cmd, how, code);
    }
    fn diff(ctx: *anyopaque, what: []const u8, d: []const u8) anyerror!void {
        const q = of(ctx);
        const mine = !q.held;
        if (mine) q.lock();
        defer if (mine) q.unlock();
        q.t.c.gpa.free(q.change);
        q.change = q.t.c.gpa.dupe(u8, d) catch &.{};
        return q.t.to.diff.?(q.t.to.ctx, what, d);
    }
    fn approve(ctx: *anyopaque, n: []const u8, args: []const u8, conv: []const u8) anyerror![]const u8 {
        const q = of(ctx);
        const mine = !q.held;
        q.t.c.disp.crew.asks(q.j.row, true); // (also while another one's question stands there)
        defer q.t.c.disp.crew.asks(q.j.row, false);
        if (mine) q.lock();
        defer if (mine) q.unlock();
        return q.t.to.approve.?(q.t.to.ctx, n, args, conv);
    }
    fn questions(ctx: *anyopaque, a: Allocator, qs: []const panel.Question) anyerror!?[]const []const u8 {
        const q = of(ctx);
        q.t.c.disp.crew.asks(q.j.row, true);
        defer q.t.c.disp.crew.asks(q.j.row, false);
        return q.t.to.questions.?(q.t.to.ctx, a, qs); // (only from a tool: the lock is held)
    }
};
