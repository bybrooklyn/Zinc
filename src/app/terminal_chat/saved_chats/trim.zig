//! Keeps a long chat fast. Past about 48K tokens the card no longer holds all of the attention and
//! the model writes at half its speed, long before the context is full. So what is cheap to get
//! again goes out of the request first: the output of old steps and the old thinking. What the
//! model said, called and changed stays, and so does the saved conversation. When that is not
//! enough, a summary takes over (shorten.zig).
const std = @import("std");
const convo = @import("../convo.zig");
const turn = @import("../turn.zig");
const Remote = @import("../who_answers/remote.zig").Remote;
const Chat = @import("../repl.zig").Chat;
const wire = @import("../../other_ai_providers/connection/wire.zig");

/// Tokens of context at which a running exchange is trimmed: where the server says it gets slow,
/// but a chat of a sensible size is left alone.
pub fn full(c: *const Chat) usize {
    const card = if (c.eng == .remote) c.eng.remote.card_ctx else 0;
    return if (card == 0) 48 << 10 else std.math.clamp(card / 20 * 19, 24 << 10, 128 << 10);
}
/// The same while the user reads: then it costs nobody any time.
pub const idle = 32 << 10;
const keep = 12 << 10; // the newest, whole
/// A trim that saves less than this is not worth reading the rest again.
const worth = 8 << 10;
const small = 400; // bytes of a result that stay as they are, about

const gone = "\n[The rest of this old output was taken out to keep the chat fast. Run or read it again if you need it.]";

fn tokens(bytes: usize) usize {
    return bytes * 10 / 36;
}

/// Tokens of the chat's messages from `at` on, by their length: the server has not counted them yet.
pub fn since(c: *const Chat, at: usize) usize {
    return tail(c.convo.msgs.items, at, c.eng == .remote and c.eng.remote.far() != null);
}

fn tail(msgs: []const convo.Msg, at: usize, far: bool) usize {
    var n: usize = 0;
    for (msgs[@min(at, msgs.len)..]) |*m| n += size(m, far);
    return n;
}

const eye = 1500; // tokens of a picture, about

fn size(m: *const convo.Msg, far: bool) usize {
    var bytes = m.sentTo(far).len + if (m.muteTo(far)) 0 else m.reasoning.len;
    for (m.calls) |x| bytes += x.args.len;
    return tokens(bytes) + (m.images.len + m.videos.len + m.audios.len) * eye;
}

/// A conversation that grows, the chat's own or a subagent's: `r.last.context` tokens are
/// counted, about `fresh` came after that.
pub const Of = struct {
    r: *Remote,
    cv: *convo.Convo,
    fresh: *usize,

    fn chat(c: *Chat) Of {
        return .{ .r = c.eng.remote, .cv = &c.convo, .fresh = &c.fresh };
    }

    pub fn since(o: Of, at: usize) usize {
        return tail(o.cv.msgs.items, at, o.far());
    }

    fn far(o: Of) bool {
        return o.r.far() != null;
    }

    /// Set old output aside when the context is past `limit`. True: it did.
    pub fn slim(o: Of, limit: usize) !bool {
        const r = o.r;
        // a provider's model is as fast in a long chat, and what it has read costs less than reading anew
        const most = if (!o.far()) limit else if (r.n_ctx == 0) return false else r.n_ctx / 10 * 7;
        if (o.all() < most) return false;
        const a = o.cv.arena.allocator();
        if (try cut(a, o.cv.msgs.items, keep, o.far(), false) < worth) return false;
        r.last.context -|= try cut(a, o.cv.msgs.items, keep, o.far(), true);
        return true;
    }

    /// The results of the step that ended must leave room for a reply. Of those that do not, each
    /// keeps its start and its end; a short one stays whole.
    pub fn fit(o: Of) !bool {
        const n = o.r.n_ctx;
        if (n == 0 or o.all() <= n / 10 * 9) return false;
        return o.squeeze(n / 5 * 4, keep);
    }

    /// Down to `most` tokens, if output is what fills it. False: there was nothing to take out.
    fn squeeze(o: Of, most: usize, whole: usize) !bool {
        const a = o.cv.arena.allocator();
        const msgs = o.cv.msgs.items;
        const f = o.far();
        const out = try cut(a, msgs, whole, f, true);
        o.r.last.context -|= out;
        const new = msgs[seen(msgs)..];
        const was = tail(new, 0, f);
        const rest = o.all() -| sum(new, std.math.maxInt(usize), f); // all but the new results
        try clip(a, new, @max(most -| rest, most / 8), f);
        const off = was - tail(new, 0, f);
        o.r.last.context -|= off -| o.fresh.*; // (a chat that was just resumed has them in there)
        o.fresh.* -|= off;
        return out + off > 0;
    }

    fn all(o: Of) usize {
        return o.r.last.context + o.fresh.*;
    }

    /// One reply. The length of a text does not tell its tokens for sure: when the server says that
    /// it is too much after all, more goes out, three times at most. The tools never do.
    pub fn reply(o: Of, sink: turn.Sink) !turn.Reply {
        var part: usize = 7; // tenths of what was sent
        while (true) : (part -= 2) return o.r.reply(o.cv, sink) catch |e| {
            if (e != error.Server or !o.r.full or part < 3) return e;
            const n = if (o.r.n_ctx == 0) o.all() else @min(o.all(), o.r.n_ctx);
            if (!try o.squeeze(n / 10 * part, 0)) return e;
            continue;
        };
    }
};

pub fn run(c: *Chat, limit: usize) !bool {
    if (c.eng != .remote or !try Of.chat(c).slim(limit)) return false;
    c.disp.seedMeters(c.eng.last().context, c.eng.limit(), 0);
    @import("sent.zig").sync(c); // so it goes out from now on, also if the chat ends here
    return true;
}

pub fn fit(c: *Chat) !bool {
    return c.eng == .remote and try Of.chat(c).fit();
}

/// The first look through a big project takes its time, and says so.
const Looking = struct {
    sink: turn.Sink,
    io: std.Io,
    t0: i64,
    told: bool = false,

    fn stop(ctx: *anyopaque) bool {
        const l: *Looking = @ptrCast(@alignCast(ctx));
        if (!l.told and wire.ms(l.io) - l.t0 > 300) {
            l.told = true;
            if (l.sink.tool_start) |f| f(l.sink.ctx, "Looking for logins in this folder, to keep them here") catch {};
        }
        return l.sink.stop(l.sink.ctx);
    }
};

/// In a folder that is no project the chat works in several: the ones it was in or read something of.
/// (For a subagent under the team's lock.)
pub fn tops(c: *Chat, a: std.mem.Allocator) ![]const []const u8 {
    var l: std.ArrayList([]const u8) = .empty;
    if (c.coder) |k| if (k.ground) |g| {
        for (g.rooms.items) |r| try l.append(a, try a.dupe(u8, r.project.root));
        for (g.tops.items) |x| try l.append(a, try a.dupe(u8, x));
    };
    return l.items;
}

/// `cv` knows the logins of the project and of those in `more`, before anything goes to a provider.
pub fn know(a: std.mem.Allocator, io: std.Io, cv: *convo.Convo, x: *const @import("../../other_ai_providers/connection/conn.zig").Conn, more: []const []const u8, stop: wire.Stop) !void {
    const own = try x.logins(a, stop);
    if (x.far()) for (more) |root| try cv.know((try @import("../../other_ai_providers/keep_private/hold.zig").inProject(a, io, root, stop)).values);
    try cv.know(own.values);
}

pub fn reply(c: *Chat, sink: turn.Sink) !turn.Reply {
    c.fresh = since(c, c.counted);
    const x = c.eng.remote.far() orelse return Of.chat(c).reply(sink);
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    var look: Looking = .{ .sink = sink, .io = c.io, .t0 = wire.ms(c.io) };
    know(ar.allocator(), c.io, &c.convo, x, try tops(c, ar.allocator()), .{ .ctx = &look, .f = Looking.stop }) catch |e| return if (e == error.Interrupted) @import("../../other_ai_providers/connection/conn.zig").stopped(c.gpa) else e;
    if (look.told) if (sink.waits) |f| f(sink.ctx, "");
    if (c.eng.remote.who) |w| c.convo.search = w.s.d.search == .anthropic;
    try c.convo.meet(x.by, c.eng.remote.project, x.effort(c.convo.think), x.usual());
    const t0 = std.Io.Clock.boot.now(c.io).toMilliseconds();
    c.eng.remote.hour = c.convo.hours(x.by, t0, c.eng.remote.no_calls) and c.disp.docked; // (-p has no pauses)
    const r = try Of.chat(c).reply(sink);
    c.convo.used(x.by, t0 + @as(i64, @intCast(r.stats.ttft_ns / std.time.ns_per_ms)));
    return r;
}

/// Where the messages begin that the model has not seen: behind its last reply.
fn seen(msgs: []const convo.Msg) usize {
    var i = msgs.len;
    while (i > 0) : (i -= 1) if (msgs[i - 1].role == .assistant) return i;
    return 0;
}

/// Tokens that go when all but the newest `whole` of what the model has seen is cut to a line;
/// `do`: take them out, for a provider's model (`far`: then for both) or for Zinc's own alone.
fn cut(a: std.mem.Allocator, msgs: []convo.Msg, whole: usize, far: bool, do: bool) !usize {
    var past: usize = 0;
    var saved: usize = 0;
    var i = msgs.len;
    const old = seen(msgs);
    while (i > 0) {
        i -= 1;
        const m = &msgs[i];
        const stays = past < whole or i >= old;
        past += tokens(m.sentTo(far).len + if (m.muteTo(far)) 0 else m.reasoning.len);
        if (stays) continue;
        if (m.role == .assistant and !m.muteTo(far) and m.reasoning.len > 0) {
            saved += tokens(m.reasoning.len);
            if (do) (if (far) &m.mute else &m.hush).* = true;
        }
        if (m.role != .tool or m.sentTo(far).len <= small + gone.len) continue;
        const line = m.content[0..@min(std.mem.indexOfScalar(u8, m.content, '\n') orelse small, small)];
        const head = @import("../screen/text.zig").completePrefix(line);
        saved += tokens(m.sentTo(far).len - head.len -| gone.len);
        if (do) (if (far) &m.brief else &m.near).* = try std.mem.concat(a, u8, &.{ head, gone });
    }
    return saved;
}

/// The results among `msgs` hold at most `most` tokens together, the longest ones give first.
fn clip(a: std.mem.Allocator, msgs: []convo.Msg, most: usize, far: bool) !void {
    var no: usize = 0; // bytes that each may have: too many
    var yes: usize = 0;
    for (msgs) |*m| if (m.role == .tool) {
        no = @max(no, m.sentTo(far).len);
    };
    if (sum(msgs, no, far) <= most) return;
    while (no - yes > 64) {
        const mid = yes + (no - yes) / 2;
        if (sum(msgs, mid, far) <= most) yes = mid else no = mid;
    }
    for (msgs) |*m| if (m.role == .tool and m.sentTo(far).len > yes) {
        const s = try middleOut(a, m.content, yes);
        if (s.len < m.sentTo(far).len) (if (far) &m.brief else &m.near).* = s; // (the note alone is longer than some results)
    };
}

fn sum(msgs: []const convo.Msg, each: usize, far: bool) usize {
    var n: usize = 0;
    for (msgs) |*m| if (m.role == .tool) {
        n += @min(m.sentTo(far).len, each);
    };
    return tokens(n);
}

const less = "\n[{d} bytes are left out here: all of it does not fit into this chat. Ask for the part you need, a smaller one.]\n";

/// Whole lines from the start and the end, at most `most` bytes with the note between them.
fn middleOut(a: std.mem.Allocator, s: []const u8, most: usize) ![]const u8 {
    const room = most -| less.len;
    var from = room / 3 * 2;
    if (std.mem.lastIndexOfScalar(u8, s[0..from], '\n')) |i| {
        if (i > from / 2) from = i;
    }
    var to = s.len - room / 3;
    if (std.mem.indexOfScalarPos(u8, s, to, '\n')) |i| {
        if (i - to < room / 6) to = i + 1;
    }
    while (to < s.len and s[to] & 0xC0 == 0x80) to += 1;
    const head = @import("../screen/text.zig").completePrefix(s[0..from]);
    return std.fmt.allocPrint(a, "{s}" ++ less ++ "{s}", .{ head, to - head.len, s[to..] });
}

test "trim: old output and old thinking go, the newest and every word of the chat stay" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const long: []const u8 = try std.mem.concat(a, u8, &.{ "a.zig, 900 lines:\n", try a.alloc(u8, 60_000) });
    var m = [_]convo.Msg{
        .{ .role = .user, .content = "do it" },
        .{ .role = .assistant, .content = "Reading.", .reasoning = "hm" },
        .{ .role = .tool, .content = long, .call_id = "1" },
        .{ .role = .assistant, .content = "Now the test.", .reasoning = long },
        .{ .role = .tool, .content = "ok", .call_id = "2" },
        .{ .role = .tool, .content = long, .call_id = "3" },
    };
    const saves = try cut(a, &m, keep, true, false);
    try std.testing.expect(m[2].brief == null and saves > 25_000);
    // for Zinc's own model alone: a provider's still gets it whole
    try std.testing.expectEqual(saves, try cut(a, &m, keep, false, true));
    try std.testing.expect(std.mem.startsWith(u8, m[2].sent(), "a.zig, 900 lines:\n[The rest") and m[3].muteTo(false));
    try std.testing.expect(m[2].sentTo(true).ptr == long.ptr and !m[3].muteTo(true));
    try std.testing.expectEqual(saves, try cut(a, &m, keep, true, true));
    try std.testing.expect(std.mem.startsWith(u8, m[2].sent(), "a.zig, 900 lines:\n[The rest"));
    try std.testing.expect(m[3].mute and m[5].brief == null and m[4].brief == null);
    try std.testing.expectEqualStrings("Now the test.", m[3].sent());
    try std.testing.expectEqualStrings(long, m[2].content); // what is saved
    for ([_]bool{ true, false }) |far| try std.testing.expectEqual(@as(usize, 0), try cut(a, &m, keep, far, true));
}

test "trim: what the model has not seen stays whole while it fits; else every long result gives, a short one nothing" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var page: std.ArrayList(u8) = .empty;
    for (0..1500) |i| try page.print(a, "line {d} of a page with some words in it\n", .{i});
    var cv: convo.Convo = .init(a);
    try cv.add(.{ .role = .user, .content = "compare them" });
    try cv.add(.{ .role = .assistant, .content = "Reading." });
    for ([_][]const u8{ page.items, "short", page.items }, [_][]const u8{ "1", "2", "3" }) |s, id| try cv.add(.{ .role = .tool, .content = s, .call_id = id });
    const all = tail(cv.msgs.items, 2, false);
    var r: Remote = .{ .gpa = a, .port = 1, .n_ctx = 65536 };
    r.last.context = 3000;
    var fresh = all;
    const o: Of = .{ .r = &r, .cv = &cv, .fresh = &fresh };
    try std.testing.expect(!try o.slim(1000) and !try o.fit()); // much, but it fits
    r.n_ctx = 16384;
    try std.testing.expect(try o.fit());
    const m = cv.msgs.items;
    try std.testing.expect(r.last.context + fresh <= 16384 / 5 * 4 and fresh > 16384 / 2);
    try std.testing.expectEqualStrings("short", m[3].sent());
    for ([_]usize{ 2, 4 }) |i| {
        const s = m[i].sent();
        try std.testing.expect(std.mem.startsWith(u8, s, "line 0 of") and std.mem.endsWith(u8, s, "line 1499 of a page with some words in it\n"));
        try std.testing.expect(std.mem.indexOf(u8, s, "it\n[") != null and std.mem.indexOf(u8, s, "a smaller one.]\nline ") != null); // whole lines
        try std.testing.expectEqualStrings(page.items, m[i].content); // what is saved
    }
    try cv.add(.{ .role = .assistant, .content = "Seen." }); // from now on they are old output like all other
    try std.testing.expect(try cut(a, cv.msgs.items, 0, false, true) > 5000);
    try std.testing.expect(std.mem.endsWith(u8, cv.msgs.items[2].sent(), gone));
}

test "trim: next to no room, and results shorter than the note on what is left out: they stay as they are" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var cv: convo.Convo = .init(a);
    try cv.add(.{ .role = .user, .content = "look" });
    try cv.add(.{ .role = .assistant, .content = "Reading." });
    const text = try a.alloc(u8, 80); // the note has more
    @memset(text, 'x');
    for ([_][]const u8{ "1", "2", "3" }) |id| try cv.add(.{ .role = .tool, .content = text, .call_id = id });
    var r: Remote = .{ .gpa = a, .port = 1, .n_ctx = 500 };
    r.last.context = 480;
    var fresh = tail(cv.msgs.items, 2, false);
    const had = fresh;
    const o: Of = .{ .r = &r, .cv = &cv, .fresh = &fresh };
    try std.testing.expect(!try o.fit()); // nothing went out, and the count did not wrap round to 0
    try std.testing.expectEqual(480 + had, o.all());
    for (cv.msgs.items[2..]) |*m| try std.testing.expectEqualStrings(text, m.sent());
}
