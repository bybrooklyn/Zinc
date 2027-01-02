//! task: the model hands a piece of work to a subagent, the same model in a conversation of its
//! own with the same tools. Only the subagent's answer comes back, so a review or a long read
//! does not fill the chat. Its prompt starts with the chat's own system text and tools, which
//! the server holds already. Several of one reply work side by side (`side`): their requests
//! run together, their tools one at a time.
const std = @import("std");
const hook_more = @import("../extensions/hook_more.zig");
const convo = @import("../convo.zig");
const turn = @import("../turn.zig");
const coder = @import("../coding/coder.zig");
const panel = @import("../screen/panel.zig");
const tool = @import("../../../agent_tools/tool.zig");
const text = @import("../screen/text.zig");
const One = @import("crew.zig").One;
const Pane = @import("../screen/pane.zig").Pane;
const does = @import("does.zig");
const Chat = @import("../repl.zig").Chat;
const who = @import("../who_answers/who.zig");
const trim = @import("../saved_chats/trim.zig");
const self_zig = @import("../who_answers/self.zig");
const mates = @import("mates.zig");
const Mate = mates.Mate;
const pages = @import("../coding/pages.zig");
const searches = @import("../../other_ai_providers/formats/searches.zig");
const sub_model = @import("sub_model.zig");
const Allocator = std.mem.Allocator;
const Answer = coder.Coder.Answer;

pub const name = "task";

/// For Zinc's own model: its subagents share one card with it, and are slower than doing it itself.
/// (No list of the models there are: it would be another one with each that is used, and all that was
/// read behind it would be read again.)
pub const json =
    \\{"type":"function","function":{"name":"task","description":"Give a long read or a wide search to a subagent: it starts with nothing but your prompt, has the same tools, and only its report comes back. That saves room in this chat, not time, for it shares one card with you. So only for what would fill this chat; what a few calls settle you do yourself.","parameters":{"type":"object","properties":{"title":{"type":"string","description":"three to six words"},"prompt":{"type":"string","description":"four parts. Goal: the question. Known: what you found out so far. Look: which files, folders or pages. Report: what it must say"},"model":{"type":"string","description":"only when the user asks for a certain model: its name, like haiku"},"go_on":{"type":"integer","description":"the number of an earlier subagent, to ask it more or to let it finish: it still knows what it read"}},"required":["title","prompt"]}}}
;

/// For a provider's model.
pub const json_far =
    \\{"type":"function","function":{"name":"task","description":"Give a separate piece of work to a subagent: it starts with nothing but your prompt, has the same tools, and only its report comes back. Good for a review, a wide search, a long read. Several task calls in one reply work side by side. Each reads everything anew and costs what the reading would cost you: use as many as the work has separate, large parts, and none for what a few calls settle. Check what your answer rests on, look yourself where two reports disagree, and keep their file:line and links in it.","parameters":{"type":"object","properties":{"title":{"type":"string","description":"three to six words"},"prompt":{"type":"string","description":"four parts. Goal: the question. Known: what you found out so far. Look: which files, folders or pages. Report: what it must say"},"model":{"type":"string","description":"only when the user asks for a certain model: its name, like haiku"},"go_on":{"type":"integer","description":"the number of an earlier subagent, to ask it more or to let it finish: it still knows what it read"}},"required":["title","prompt"]}}}
;

const rules = "\n\nYou are a subagent for this one task. Nobody sees your steps: your last message is all that is read, by the one who gave you the task. Look at everything the task names before you answer, and think as long as it needs. Then report, in at most 300 words unless the task wants more: the answer first, then each finding under a short heading, worst first, in at most two sentences, with its place, as file:line, or for the web as a link with the page's title and address, never as a number like [3] or the section it came in: only you see those. Add a chart when there are counts or numbers to compare. Say what is only inferred. End with what you did not check. When something is in the way, report what you have.";
const last_call = "[This is your last reply here: no more tools. Report now what you have found, and what is still open.]";
const max_replies = 80;
const max_answer = 24 << 10;
// where the chat's own level is auto: tokens a reply, and of all its replies; then short looks
const think = 16 << 10;
const think_all = 32 << 10; // about 7 minutes of an 8 GB card
const think_after = 512;
const side = 2; // at work together; the chat's own slot stays its own
/// After a line that stayed broken for all of a request's own tries (conn.zig); tests shorten it.
pub var pause_ms: i64 = 15_000;

/// A call from its start to its answer.
const Job = struct {
    arena: std.heap.ArenaAllocator,
    x: convo.Call,
    title: []const u8 = "a task",
    prompt: ?[]const u8 = null,
    model: sub_model.Choice = .{}, // who does it
    mate: ?*Mate = null, // an earlier one that goes on; else what this one came to know, once it is over
    why: []const u8 = "prompt is missing", // where there is no prompt
    agent: ?usize = null, // the kind of the user's it is
    row: ?*One = null,
    steps: usize = 0,
    ms: i64 = 0,
    dollars: f64 = 0,
    changed: std.ArrayList([]const u8) = .empty, // files
    got: Got = .{ .ok = false, .text = "It did not run." },

    /// Where its work is drawn for who wants to look.
    fn pane(j: *const Job) ?*Pane {
        return if (j.row) |x| x.pane else null;
    }

    fn no(j: *Job, why: []const u8) void {
        j.prompt = null;
        j.why = why;
    }
};

const Got = struct { ok: bool = true, stop: bool = false, text: []const u8 };

/// All the tasks among a reply's calls. One answer for each call; the other calls' are null.
pub fn runAll(c: *Chat, a: Allocator, calls: []const convo.Call, sink: turn.Sink) ![]?Answer {
    const out = try a.alloc(?Answer, calls.len);
    @memset(out, null);
    var jobs: std.ArrayList(*Job) = .empty;
    defer for (jobs.items) |j| {
        if (j.mate) |m| c.mates.keep(m);
        j.arena.deinit();
    };
    for (calls) |x| if (std.mem.eql(u8, x.name, name)) {
        const j = try a.create(Job);
        j.* = .{ .arena = .init(c.gpa), .x = x };
        try jobs.append(a, j);
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, x.args, .{}) catch continue;
        if (v != .object) continue;
        j.prompt = tool.str(v.object, "prompt");
        if (tool.str(v.object, "title")) |t| j.title = t;
        // which model, and which of the earlier ones, is settled before any of them starts
        if (tool.int(v.object, "go_on")) |n| if (n > 0) {
            j.mate = c.mates.take(std.math.cast(u32, n) orelse 0) orelse {
                j.no(try std.fmt.allocPrint(a, "Subagent {d} cannot go on: it is of another chat, or too long ago. Start a new one, and tell it what you know.", .{n}));
                continue;
            };
            j.model.as = j.mate.?.as;
            if (j.prompt == null) j.prompt = "Go on where you were stopped.";
            continue;
        };
        const kind = tool.str(v.object, "agent") orelse tool.str(v.object, "subagent_type") orelse "";
        // (with no kinds at all, such a word is passed over)
        if (c.agents.all.len > 0 and kind.len > 0 and !std.mem.eql(u8, kind, "general-purpose")) {
            for (c.agents.all, 0..) |g, i| if (std.mem.eql(u8, g.name, kind)) {
                j.agent = i;
            };
            if (j.agent == null) {
                j.no(try std.fmt.allocPrint(a, "There is no kind of subagent called {s}. Leave agent out, or name one of the list.", .{kind}));
                continue;
            }
        }
        if (j.prompt != null) j.model = try sub_model.choose(c, a, tool.str(v.object, "model") orelse "", &j.why) orelse {
            j.no(j.why);
            continue;
        };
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
    var team: Team = .{ .c = c, .jobs = jobs.items, .to = sink };
    const slots = if (c.eng == .remote) c.eng.remote.slots -| 1 else 1;
    var away: usize = 0; // those that other computers work on do not wait for this one's slots
    for (jobs.items) |j| away += @intFromBool(switch (j.model.as) {
        .same => c.eng == .remote and c.eng.remote.far() != null,
        .own => false,
        .other => true,
    });
    const n = @min(jobs.items.len, @max(1, @min(slots, @import("debug_env").subagents() orelse side)) + @min(away, 4));
    var threads: [8]std.Thread = undefined;
    var up: usize = 0;
    while (up + 1 < @min(n, threads.len)) : (up += 1) threads[up] = std.Thread.spawn(.{}, Team.work, .{&team}) catch break;
    team.work(); // this thread is one of them
    for (threads[0..up]) |t| t.join();
    var i: usize = 0;
    for (calls, out) |x, *o| if (std.mem.eql(u8, x.name, name)) {
        o.* = try tell(c, a, jobs.items, i, sink);
        i += 1;
        if (i < jobs.items.len) continue;
        const more = if (c.coder) |k| try k.news(a) else ""; // what ended meanwhile in the background
        if (more.len > 0) o.*.?.text = try std.mem.concat(a, u8, &.{ o.*.?.text, "\n", more });
    };
    return out;
}

/// Its line in the chat, and its answer for the model.
fn tell(c: *Chat, a: Allocator, jobs: []const *Job, at: usize, sink: turn.Sink) !Answer {
    const j = jobs[at];
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, j.got.text);
    if (j.model.note.len > 0) try out.print(a, "\n[{s}]", .{j.model.note});
    if (j.changed.items.len > 0) try out.print(a, "\n[It changed {s}]", .{try std.mem.join(a, ", ", j.changed.items)});
    for (jobs) |o| if (o != j) for (j.changed.items) |x| for (o.changed.items) |y| if (std.mem.eql(u8, x, y))
        try out.print(a, "\n[The subagent \"{s}\" changed {s}, too: look at the file as it is now, not at what either says of it]", .{ o.title, x });
    var b: [32]u8 = undefined;
    const cost = if (j.dollars > 0) who.money(&b, j.dollars) else "";
    if (j.mate) |m| try out.print(a, "\n[Subagent {d}{s}{s}.]", .{ m.id, if (cost.len > 0) ", " else "", cost });
    const on = if (j.mate != null and same(c, j.model.as)) "" else sub_model.label(c, j.model.as);
    const call = try std.json.Stringify.valueAlloc(a, .{ .name = j.x.name, .arguments = j.x.args }, .{});
    const sum = try std.fmt.allocPrint(a, "Subagent{s}{s}: {s}, {d} step{s}{s}{s}", .{ if (on.len > 0) " on " else "", on, j.title, j.steps, if (j.steps == 1) "" else "s", if (cost.len > 0) ", " else "", cost });
    if (sink.tool) |f| try f(sink.ctx, call, sum, out.items, j.got.ok, j.ms); // (its first lines; Ctrl+O shows all)
    if (sink.tool_all) |f| try f(sink.ctx, out.items);
    return .{ .text = out.items, .stop = j.got.stop, .step = .{ .sum = sum, .show = out.items, .ok = j.got.ok, .ms = j.ms } };
}

/// It is the model that has the chat now.
fn same(c: *const Chat, as: sub_model.As) bool {
    const now = if (c.eng == .remote) c.eng.remote.far() else null;
    return switch (as) {
        .same => true,
        .own => now == null,
        .other => |x| now == x,
    };
}

const Team = struct {
    c: *Chat,
    jobs: []*Job,
    to: turn.Sink,
    next: std.atomic.Value(usize) = .init(0),
    /// the project and the chat's own state: one subagent at a time, and not while its call waits (apart.zig)
    mu: std.Io.Mutex = .init,
    asking: std.Io.Mutex = .init, // the user, who answers one of them at a time (taken before the other lock)

    fn work(t: *Team) void {
        while (true) {
            const i = t.next.fetchAdd(1, .monotonic);
            if (i >= t.jobs.len) return;
            const j = t.jobs[i];
            const io = t.c.io;
            const t0 = std.Io.Clock.awake.now(io).nanoseconds;
            t.c.disp.crew.begin(j.row);
            j.got = if (j.prompt) |p| begin(t, j, p) catch |e| Got{ .ok = false, .text = @errorName(e) } else .{ .ok = false, .text = j.why };
            j.ms = @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds - t0, std.time.ns_per_ms));
            if (j.pane()) |p| p.over(if (j.got.ok) "" else j.got.text, j.ms) catch {};
            t.c.disp.subOver(j.row, j.got.ok, j.got.text);
        }
    }
};

/// What it was sent out with, and at the end its report as the chat gets it.
fn begin(t: *Team, j: *Job, prompt: []const u8) !Got {
    const c = t.c;
    const k = c.coder orelse return .{ .ok = false, .text = "there is no project to work in" };
    if (c.eng != .remote) return .{ .ok = false, .text = "subagents need a running server" };
    const a = j.arena.allocator();
    var r = c.eng.remote.*;
    r.ahead = null;
    r.hour = false;
    r.once = true;
    r.conv_id = ""; // its own (these pointed into the other's buffers)
    r.resumed_conv_id = null;
    r.err_msg = "";
    r.paid = 0;
    r.own = .{ .pasted = &c.pasted, .convo = &c.convo }; // its first message is the model's
    const kind = if (j.mate) |m| m.agent else j.agent;
    // a project's file is text of the repository's, as its skills are
    r.foreign = r.foreign or k.web or k.private or (if (kind) |i| c.agents.all[i].project else false);
    if (r.who) |w| if (!same(c, j.model.as)) {
        if (j.model.as == .other) r.as = j.model.as.other else r.who = null;
        w.fit(&r, r.as);
        if ((r.far() != null) != (c.eng.remote.far() != null)) r.project = try w.tools(a, r.far() != null);
    };
    const new = j.mate == null;
    if (new) {
        const m = try Mate.create(c.gpa);
        m.agent = j.agent;
        j.mate = m;
        const self = try self_zig.line(a, self_zig.ownName(c), self_zig.where(c), r.far(), c.convo.think);
        // (else it stands behind its task: what the chat's own model has read already stays as it is)
        try m.cv.setSystem(if (same(c, j.model.as)) c.convo.system else try c.systemFor(a, r.far() != null, self));
        const told = std.mem.eql(u8, self_zig.in(m.cv.system), self);
        const role = if (j.agent) |i| try std.fmt.allocPrint(a, "Your role, from the agent file \"{s}\":\n{s}\n\nYour task:\n", .{ c.agents.all[i].name, c.agents.all[i].role }) else "";
        m.think = think_all;
        t.mu.lockUncancelable(c.io);
        defer t.mu.unlock(c.io);
        m.id = c.mates.number();
        const added = try hook_more.subagent(c, a, .SubagentStart, m.id, kindName(c, m), "", false, t.to) orelse "";
        try m.cv.add(.{ .role = .user, .content = try std.mem.concat(a, u8, &.{ added, if (added.len > 0) "\n\n" else "", role, prompt, try behind(c, a), rules, if (told) "" else "\n\n", if (told) "" else self }) });
    } else try j.mate.?.cv.add(.{ .role = .user, .content = try std.mem.concat(a, u8, &.{ prompt, "\n\nThen report as before, what is new first." }) });
    const m = j.mate.?;
    m.as = if (r.far()) |x| .{ .other = x } else .own;
    m.tried = false;
    r.pages = &m.pages;
    const from = m.cv.msgs.items.len;
    var got = one(t, j, m, &r) catch |e| Got{ .ok = false, .text = @errorName(e) };
    // a SubagentStop hook may send it back to work, a few times
    var again: usize = 0;
    while (got.ok and again < 3 and !t.to.stop(t.to.ctx)) : (again += 1) {
        const why = blk: {
            t.mu.lockUncancelable(c.io);
            defer t.mu.unlock(c.io);
            break :blk try hook_more.subagent(c, a, .SubagentStop, m.id, kindName(c, m), got.text, again > 0, t.to) orelse break;
        };
        try m.cv.add(.{ .role = .user, .aside = true, .content = try std.mem.concat(a, u8, &.{ convo.hook_mark, why }) });
        got = one(t, j, m, &r) catch |e| Got{ .ok = false, .text = @errorName(e) };
    }
    j.dollars = r.paid;
    if (!got.ok) got.text = try mates.unfinished(a, m.cv.msgs.items[from..], m.id, got.text);
    t.mu.lockUncancelable(c.io); // (the others' pages come into the second one)
    defer t.mu.unlock(c.io);
    for (m.cv.msgs.items[from..]) |*x| for (searches.read(a, x.searched)) |y| for (y.s) |z| try m.pages.put(z.n, z.t, z.u);
    got.text = try pages.linked(a, got.text, if (c.eng.remote.who) |w| &.{ &m.pages, &w.web.pages } else &.{&m.pages});
    const more = try m.pages.missing(a, got.text);
    if (more.len > 0) got.text = try std.fmt.allocPrint(a, "{s}\n[Pages it read: {s}]", .{ got.text, more });
    return got;
}

fn kindName(c: *const Chat, m: *const Mate) []const u8 {
    return if (m.agent) |i| c.agents.all[i].name else "general-purpose";
}

/// What the user asked for, under a task: the brief says what the model made of it.
fn behind(c: *Chat, a: Allocator) ![]const u8 {
    const m = &c.convo.msgs.items[c.lastAsked() orelse return ""];
    const s = std.mem.trim(u8, try c.pasted.without(a, m.request()), " \t\r\n");
    if (s.len == 0) return "";
    const n = text.completePrefix(s[0..@min(s.len, 600)]).len;
    return std.fmt.allocPrint(a, "\n\n[For the background, what the user asked for in the chat; yours is only the task above: \"{s}{s}\"]", .{ s[0..n], if (n < s.len) "..." else "" });
}

/// Its work, reply after reply. Not ok: `text` is why there is no report.
fn one(t: *Team, j: *Job, m: *Mate, r: *@import("../who_answers/remote.zig").Remote) !Got {
    const c = t.c;
    const k = c.coder.?;
    const a = j.arena.allocator();
    const crew = &c.disp.crew;
    const cv = &m.cv;
    var again: Same = .{};
    var q: Quiet = .{ .t = t, .j = j, .m = m, .count = &again, .own = if (j.pane()) |p| p.disp.sink() else null };
    defer {
        q.asked();
        q.said.deinit(c.gpa);
        c.gpa.free(q.change);
    }
    cv.think = c.convo.think;
    cv.search = if (r.far()) |x| (if (c.convo.first(x.by)) |f| f.search else c.convo.search) else false;
    var fresh: usize = 0;
    const size: trim.Of = .{ .r = r, .cv = cv, .fresh = &fresh };
    r.last.context = 0;
    if (cv.msgs.items.len > 1) fresh = size.since(0); // (it goes on: all of it is still to be counted)
    r.keep = cv;
    var asked = false; // for an answer it did not write
    var n: usize = 0;
    while (n < max_replies) : (n += 1) {
        if (n + 1 == max_replies) {
            try cv.add(.{ .role = .user, .content = last_call, .aside = true });
            r.no_calls = true;
        }
        if (c.convo.think == .auto and !asked and r.far() == null) cv.think = .{ .tokens = @max(think_after, @min(think, m.think)) };
        if (r.far()) |x| {
            var ar: std.heap.ArenaAllocator = .init(c.gpa);
            defer ar.deinit();
            q.lock();
            const tops = trim.tops(c, ar.allocator());
            q.unlock();
            const s = q.sink();
            trim.know(ar.allocator(), c.io, cv, x, try tops, .{ .ctx = s.ctx, .f = s.stop }) catch |e| return if (e == error.Interrupted) (if (k.time.closing(c.io)) too_late else stopped) else e;
        }
        if (j.pane()) |p| p.disp.begin();
        const got = size.reply(q.sink());
        if (j.pane()) |p| p.disp.end() catch {};
        crew.cost(j.row, r.paid);
        var rep = got catch |e| {
            if (k.time.closing(c.io)) return too_late;
            if (e == error.Interrupted) return stopped;
            if (e != error.Server) return .{ .ok = false, .text = try std.fmt.allocPrint(a, "it stopped ({s}).", .{@errorName(e)}) };
            // a line that breaks for a minute costs a pause, not the work of ten
            const passes = if (r.wrong.kind) |x| x.passes() else r.lost;
            if (passes and !m.tried) {
                m.tried = true;
                crew.doing(j.row, "waits, the line broke");
                if (!q.nap(pause_ms)) return if (k.time.closing(c.io)) too_late else stopped;
                continue;
            }
            // (what passes is said without what the user could do about it: the model is to let it go on)
            const why: []const u8 = switch (r.wrong.kind orelse .unknown) {
                .busy => "the provider is overloaded.",
                .often => "the provider wants a pause.",
                .line, .unended => "the connection broke.",
                else => if (r.wrong.kind != null) try r.wrong.told(a) else try a.dupe(u8, r.err_msg),
            };
            return .{ .ok = false, .text = why };
        };
        defer rep.deinit(c.gpa);
        m.think -|= rep.reasoning.len / 4;
        crew.replied(j.row, rep.stats.tokens);
        if (j.pane()) |p| p.disp.counted(rep.stats.tokens);
        q.lock();
        defer q.unlock();
        // what it read stands behind its answer in the chat
        k.web = k.web or r.web;
        c.eng.remote.web = c.eng.remote.web or r.web;
        r.foreign = r.foreign or k.web or k.private;
        c.disp.counted(rep.stats.tokens);
        if (rep.stats.interrupted) { // (a provider's gives what it had until then)
            if (rep.text.len > 0) try cv.add(.{ .role = .assistant, .content = rep.text, .by = rep.by });
            return if (k.time.closing(c.io)) too_late else stopped;
        }
        if (rep.calls.len == 0 or r.no_calls) {
            const s = std.mem.trim(u8, rep.text, " \r\n\t");
            if (s.len > 0) {
                try cv.add(.{ .role = .assistant, .content = rep.text, .reasoning = rep.reasoning, .by = rep.by, .proof = rep.proof, .searched = rep.searched });
                return .{ .text = try std.mem.concat(a, u8, &.{ text.completePrefix(s[0..@min(s.len, max_answer)]), if (rep.stats.truncated or s.len > max_answer) "\n[cut off here]" else "" }) };
            }
            if (k.time.closing(c.io)) return too_late;
            if (asked or r.no_calls) return .{ .ok = false, .text = "it ended without an answer." };
            asked = true; // it is all in its thinking, which ran to its limit
            if (r.far() == null) cv.think = .off; // (at a provider another level would cost its cache)
            try cv.add(.{ .role = .user, .content = try convo.answerNow(a, rep.reasoning, false) });
            continue;
        }
        const counted = cv.msgs.items.len + 1;
        try cv.add(.{ .role = .assistant, .content = rep.text, .reasoning = rep.reasoning, .calls = rep.calls, .by = rep.by, .proof = rep.proof, .searched = rep.searched, .brief = try convo.gist(cv.arena.allocator(), rep.text, rep.calls) });
        for (rep.calls, 1..) |y, i| {
            if (rep.doneFor(y.id)) |x| {
                try cv.add(x);
                continue;
            }
            k.rest = rep.calls[i..];
            var arena = std.heap.ArenaAllocator.init(c.gpa);
            defer arena.deinit();
            const s = q.sink();
            const barred = if (m.agent) |g| !c.agents.all[g].may(y.name) else false;
            // (every call needs its answer, or it could not go on later)
            const ans: Answer = if (s.stop(s.ctx)) .{ .text = "Not run: the user broke in." } else if (std.mem.eql(u8, y.name, name)) .{ .text = "A subagent has no subagents: do it yourself." } else if (barred) .{ .text = "Not run: the file of this kind of subagent does not let it use that tool. Do it with those you have, or report it." } else ran: {
                j.steps += 1;
                try q.enter(k); // (under the team's lock)
                defer q.leave(k);
                defer q.asked(); // (it was shown, and nobody was there to ask)
                break :ran try k.call(arena.allocator(), y, s);
            };
            try cv.lent(arena.allocator(), c.io, y);
            try cv.add(try c.resultOf(arena.allocator(), y.id, ans));
            if (ans.stop) return .{ .ok = false, .text = "it was stuck on the same call." };
        }
        if (k.time.closing(c.io)) return too_late;
        if (t.to.stop(t.to.ctx)) return stopped;
        // (its long reads would fill the context: old ones go as in the chat)
        fresh = size.since(counted);
        _ = try size.slim(trim.full(c));
        _ = try size.fit();
    }
    return .{ .ok = false, .text = "it used up its steps without an answer." };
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

const too_late: Got = .{ .ok = false, .text = "the time for this run is nearly over." };
const stopped: Got = .{ .ok = false, .stop = true, .text = "the user stopped it." };

/// A subagent's steps show in its row and its own view; a question of its is asked in the chat.
const Quiet = struct {
    t: *Team,
    j: *Job,
    m: *Mate,
    count: *Same, // of its repeated calls
    own: ?turn.Sink, // its view
    change: []u8 = &.{}, // what it was asked about: the view gets it once it is made
    held: bool = false, // it has the team's lock
    aside: @import("apart.zig").Own = undefined, // what is its call's in the Coder, while that waits
    asks: bool = false, // it is its turn to ask the user
    said: std.ArrayList(u8) = .empty, // what they answered

    /// What is this one's own in the Coder while a call of its runs.
    fn enter(q: *Quiet, k: *coder.Coder) !void {
        try q.m.files.enter(k, q.j.arena.allocator());
        k.helper = true;
        k.pages = &q.m.pages;
        q.count.swap(k);
    }
    fn leave(q: *Quiet, k: *coder.Coder) void {
        q.count.swap(k);
        k.helper = false;
        k.pages = null;
        const a = q.j.arena.allocator();
        q.m.files.leave(k, a, &q.j.changed, a) catch {};
    }

    /// The call waits (apart.zig): the others need not.
    fn apart(ctx: *anyopaque, out: bool) void {
        const q = of(ctx);
        const k = q.t.c.coder.?;
        if (out) {
            q.aside = .out(k);
            q.leave(k);
            q.unlock();
        } else {
            q.lock();
            q.enter(k) catch {};
            q.aside.back(k);
        }
    }

    /// The user answers one of them after the other: the next one with a question waits for that here, and
    /// nobody else does.
    fn mayAsk(q: *Quiet) void {
        if (q.asks) return;
        const in = q.held;
        if (in) apart(q, true);
        q.t.asking.lockUncancelable(q.t.c.io);
        q.asks = true;
        if (in) apart(q, false);
    }
    fn asked(q: *Quiet) void {
        if (!q.asks) return;
        q.asks = false;
        q.t.asking.unlock(q.t.c.io);
    }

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
            .apart = apart,
            .peek = if (q.j.pane()) |p| &p.peek else null,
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
    /// False: it was broken off.
    fn nap(q: *Quiet, ms: i64) bool {
        var left = ms;
        while (left > 0) : (left -= 50) {
            if (stop(q)) return false;
            q.t.c.io.sleep(.fromMilliseconds(@min(left, 50)), .awake) catch return false;
        }
        return true;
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
        const q = of(ctx);
        const mine = !q.held; // (a hook of the server's call says no while a reply streams)
        if (mine) q.lock();
        defer if (mine) q.unlock();
        return q.t.to.denied.?(q.t.to.ctx, what, why);
    }
    fn ran(ctx: *anyopaque, cmd: []const u8, how: []const u8, code: ?i32) anyerror!void {
        const to = &of(ctx).t.to;
        return to.ran.?(to.ctx, cmd, how, code);
    }
    /// (what a question is about stands above it: it is that one's turn from here on)
    fn diff(ctx: *anyopaque, what: []const u8, d: []const u8) anyerror!void {
        const q = of(ctx);
        q.mayAsk();
        const mine = !q.held;
        if (mine) q.lock();
        defer if (mine) q.unlock();
        q.t.c.gpa.free(q.change);
        q.change = q.t.c.gpa.dupe(u8, d) catch &.{};
        return q.t.to.diff.?(q.t.to.ctx, what, d);
    }
    fn approve(ctx: *anyopaque, n: []const u8, args: []const u8, conv: []const u8) anyerror![]const u8 {
        const q = of(ctx);
        q.t.c.disp.crew.asks(q.j.row, true); // (also while another one's question stands there)
        defer q.t.c.disp.crew.asks(q.j.row, false);
        q.mayAsk();
        const in = q.held;
        if (in) apart(q, true);
        const got = blk: {
            defer q.asked();
            const x = q.t.to.approve.?(q.t.to.ctx, n, args, conv) catch |e| break :blk @as(anyerror![]const u8, e);
            q.said.clearRetainingCapacity();
            q.said.appendSlice(q.t.c.gpa, x) catch |e| break :blk @as(anyerror![]const u8, e);
            break :blk @as(anyerror![]const u8, q.said.items); // (the next question writes over the other one)
        };
        if (in) apart(q, false);
        return got;
    }
    fn questions(ctx: *anyopaque, a: Allocator, qs: []const panel.Question) anyerror!?[]const []const u8 {
        const q = of(ctx);
        q.t.c.disp.crew.asks(q.j.row, true);
        defer q.t.c.disp.crew.asks(q.j.row, false);
        q.mayAsk();
        defer q.asked();
        apart(q, true); // (only from a tool: the lock is held)
        defer apart(q, false);
        return q.t.to.questions.?(q.t.to.ctx, a, qs);
    }
};

test {
    _ = mates;
    _ = pages;
    _ = sub_model;
    _ = @import("subagent_test.zig");
}
