//! Several web calls of one reply, for a provider's model (beside Zinc's own the server's loop does
//! this: tools/loop.zig runRound). Each runs on a thread of its own and holds `mu` whenever it
//! touches the chat; it stands aside (Sink.apart, apart.zig) while the network answers. They begin
//! in call order, so the questions come one at a time, and they end in call order: the lines, the
//! page numbers and the hooks are as if they had run one by one.
const std = @import("std");
const Allocator = std.mem.Allocator;
const apart = @import("../subagents/apart.zig");
const coder = @import("../coding/coder.zig");
const convo = @import("../convo.zig");
const turn = @import("../turn.zig");
const Chat = @import("../repl.zig").Chat;

pub const most = 4;

/// Whose turn it is. `in`: the call that may begin, `out`: the call that may end.
pub const Line = struct {
    io: std.Io,
    mu: std.Io.Mutex = .init,
    moved: std.Io.Condition = .init,
    in: usize = 0,
    out: usize = 0,

    /// Takes the lock when call `i` may begin.
    pub fn begin(l: *Line, i: usize) void {
        l.mu.lockUncancelable(l.io);
        while (l.in < i) l.moved.waitUncancelable(l.io, &l.mu);
    }

    /// Gives it up: the call waits for the network, and the next one may begin.
    pub fn away(l: *Line, i: usize) void {
        l.pass(i);
        l.mu.unlock(l.io);
    }

    /// Takes it again, when all the calls before have ended.
    pub fn back(l: *Line, i: usize) void {
        l.mu.lockUncancelable(l.io);
        while (l.out < i) l.moved.waitUncancelable(l.io, &l.mu);
    }

    /// The call has ended (it may never have been away). The lock is held, and given up.
    pub fn end(l: *Line, i: usize) void {
        l.pass(i);
        while (l.out < i) l.moved.waitUncancelable(l.io, &l.mu);
        l.out = i + 1;
        l.pass(i);
        l.mu.unlock(l.io);
    }

    /// Call `i` has no more need to be the last one begun.
    pub fn pass(l: *Line, i: usize) void {
        l.in = @max(l.in, i + 1);
        l.moved.broadcast(l.io);
    }
};

const Job = struct {
    b: *Batch,
    i: usize,
    x: convo.Call,
    arena: std.heap.ArenaAllocator,
    own: apart.Own = undefined,
    holds: bool = false, // the lock
    label: []const u8 = "", // what the live line says of it
    over: bool = false,
    got: anyerror!coder.Coder.Answer = error.NotRun,
};

pub const Batch = struct {
    c: *Chat,
    k: *coder.Coder,
    sink: turn.Sink,
    all: []const convo.Call = &.{}, // the batch's calls and those behind them
    line: Line,
    stop: std.atomic.Value(bool) = .init(false),
    ended: std.atomic.Value(usize) = .init(0),
    jobs: [most]Job = undefined,
    n: usize = 0,

    pub fn deinit(b: *Batch) void {
        for (b.jobs[0..b.n]) |*j| j.arena.deinit();
    }

    /// Runs the first `n` of `all` (at most `most`). Their answers live as long as the batch.
    pub fn run(b: *Batch, all: []const convo.Call, n: usize) void {
        b.all = all;
        b.n = n;
        for (all[0..n], b.jobs[0..n], 0..) |x, *j, i| j.* = .{ .b = b, .i = i, .x = x, .arena = .init(b.c.gpa) };
        const sink_before = b.k.sink;
        defer b.k.sink = sink_before;
        var threads: [most]?std.Thread = @splat(null);
        for (b.jobs[0..b.n], threads[0..b.n]) |*j, *t| {
            t.* = std.Thread.spawn(.{}, work, .{j}) catch null;
            if (t.* == null) work(j);
        }
        // Ctrl+C and Esc are looked for here, while no call has the terminal
        while (b.ended.load(.acquire) < b.n) {
            if (b.line.mu.tryLock()) {
                if (b.sink.stop(b.sink.ctx)) b.stop.store(true, .release);
                b.line.mu.unlock(b.line.io);
            }
            std.Io.sleep(b.line.io, .fromMilliseconds(20), .awake) catch {};
        }
        for (threads[0..b.n]) |t| if (t) |th| th.join();
    }
};

threadlocal var me: ?*Job = null;

/// This thread's call runs beside others: it numbers its pages from 1 (web_here.zig).
pub fn beside() bool {
    return me != null;
}

/// How many calls at the start of `calls` can run side by side.
pub fn many(calls: []const convo.Call) usize {
    var n: usize = 0;
    while (n < calls.len and n < most and (std.mem.eql(u8, calls[n].name, "web_search") or std.mem.eql(u8, calls[n].name, "fetch_url"))) n += 1;
    return n;
}

fn work(j: *Job) void {
    const b = j.b;
    const before = me;
    me = j;
    defer me = before;
    b.line.begin(j.i);
    j.holds = true;
    var sink = b.sink;
    sink.apart = stand;
    sink.stop = stopped;
    if (sink.tool_start != null) sink.tool_start = started;
    sink.tool = shown;
    if (sink.denied != null) sink.denied = refused;
    b.k.rest = b.all[j.i + 1 ..];
    j.got = b.k.call(j.arena.allocator(), j.x, sink);
    if (j.got) |*r| {
        if (b.c.leave.unanswered.swap(false, .acq_rel))
            r.text = std.mem.concat(j.arena.allocator(), u8, &.{ r.text, "\n[Nobody could answer: the user's terminal was gone. That is not a no: ask again if it still matters.]" }) catch r.text;
    } else |_| {}
    b.line.pass(j.i);
    while (b.line.out < j.i) b.line.moved.waitUncancelable(b.line.io, &b.line.mu);
    j.over = true;
    // the live line: the next one is still at it
    if (j.i + 1 < b.n) {
        const next = &b.jobs[j.i + 1];
        if (!next.over and next.label.len > 0) if (b.sink.tool_start) |f| f(b.sink.ctx, next.label) catch {};
    }
    j.holds = false;
    b.line.end(j.i);
    _ = b.ended.fetchAdd(1, .acq_rel);
}

fn stand(_: *anyopaque, out: bool) void {
    const j = me.?;
    if (out) {
        j.own = apart.Own.out(j.b.k);
        j.b.k.web = true; // (as after the call, which is what the next one would see)
        j.holds = false;
        j.b.line.away(j.i);
    } else {
        const k = j.b.k;
        const t0 = std.Io.Clock.awake.now(j.b.line.io).nanoseconds;
        j.b.line.back(j.i);
        j.holds = true;
        j.own.back(k);
        k.waited += std.Io.Clock.awake.now(j.b.line.io).nanoseconds - t0; // (not its own time)
    }
}

/// What a call shows comes after what the calls before it show, also when it did not wait for the
/// network itself (the user said no).
fn inTurn() void {
    const j = me.?;
    const k = j.b.k;
    if (j.b.line.out >= j.i) return;
    const web = k.web;
    stand(j.b.sink.ctx, true);
    k.web = web;
    stand(j.b.sink.ctx, false);
}

fn shown(ctx: *anyopaque, json: []const u8, sum: []const u8, show: []const u8, ok: bool, ms: i64) anyerror!void {
    inTurn();
    if (me.?.b.sink.tool) |f| try f(ctx, json, sum, show, ok, ms);
}

fn refused(ctx: *anyopaque, what: []const u8, why: []const u8) anyerror!void {
    inTurn();
    try me.?.b.sink.denied.?(ctx, what, why);
}

fn stopped(ctx: *anyopaque) bool {
    const j = me.?;
    if (j.holds and j.b.sink.stop(ctx)) j.b.stop.store(true, .release);
    return j.b.stop.load(.acquire);
}

fn started(ctx: *anyopaque, label: []const u8) anyerror!void {
    const j = me.?;
    j.label = try j.arena.allocator().dupe(u8, label);
    try j.b.sink.tool_start.?(ctx, label);
}

test "side web: the calls begin and end in their order, and wait for the network at the same time" {
    const T = struct {
        line: Line,
        log: [16]u8 = undefined, // under line.mu
        n: usize = 0,
        out_now: std.atomic.Value(usize) = .init(0),

        fn note(t: *@This(), c: u8) void {
            t.log[t.n] = c;
            t.n += 1;
        }
        fn call(t: *@This(), i: usize, waits: bool) void {
            t.line.begin(i);
            t.note('a' + @as(u8, @intCast(i)));
            if (waits) {
                _ = t.out_now.fetchAdd(1, .acq_rel);
                t.line.away(i);
                // both that wait are away at once, or this never returns
                while (t.out_now.load(.acquire) < 2) std.Thread.yield() catch {};
                t.line.back(i);
            }
            t.line.pass(i);
            while (t.line.out < i) t.line.moved.waitUncancelable(t.line.io, &t.line.mu);
            t.note('A' + @as(u8, @intCast(i)));
            t.line.end(i);
        }
    };
    var t: T = .{ .line = .{ .io = std.testing.io } };
    var th: [3]std.Thread = undefined;
    // the last first; the middle one does not wait at all (a call that was refused)
    for ([_]usize{ 2, 1, 0 }, &th) |i, *x| x.* = try std.Thread.spawn(.{}, T.call, .{ &t, i, i != 1 });
    for (th) |x| x.join();
    try std.testing.expectEqualStrings("abcABC", t.log[0..t.n]);
}

test "side web: only web calls, from the first on, four at most" {
    const w: convo.Call = .{ .id = "", .name = "fetch_url", .args = "" };
    const r: convo.Call = .{ .id = "", .name = "read_file", .args = "" };
    try std.testing.expectEqual(2, many(&.{ w, w, r, w }));
    try std.testing.expectEqual(0, many(&.{ r, w }));
    try std.testing.expectEqual(4, many(&.{ w, w, w, w, w }));
}
