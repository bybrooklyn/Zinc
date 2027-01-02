//! The subagents of this chat: what each does now or did last, and how it ended. Their threads fill
//! it in, the list under the composer shows it (under.zig), and one of them whole (pane.zig). Those of
//! earlier turns stay for as long as the chat is open.
const std = @import("std");
const text = @import("../screen/text.zig");
const term = @import("../screen/term.zig");
const Item = @import("../screen/under.zig").Item;
const Pane = @import("../screen/pane.zig").Pane;
const live = @import("../screen/live.zig");

const kept = 100; // more than that, and the oldest go

pub const One = struct {
    id: u32,
    batch: u32, // those of one reply
    title: [96]u8 = undefined,
    title_n: usize = 0,
    does: [160]u8 = undefined,
    does_n: usize = 0,
    tokens: usize = 0, // of the reply that runs
    past: usize = 0, // of its replies that are done
    from: i64 = 0,
    ms: i64 = 0, // once it ended
    is: enum { waits, works, done, failed } = .waits,
    owed: bool = false, // it failed, and the model has not said yet what it does about that
    asks: bool = false, // you
    why: [64]u8 = undefined, // it failed: "no connection"
    why_n: usize = 0,
    line: u32 = 0, // the step that its line in the chat is, until its answer is in it
    pane: ?*Pane = null,
    dollars: f64 = 0, // so far
};

pub const Crew = struct {
    gpa: std.mem.Allocator = std.heap.page_allocator,
    busy: std.atomic.Mutex = .unlocked, // held for a few copies only
    all: std.ArrayList(*One) = .empty,
    dock: ?*@import("../screen/dock.zig").Dock = null, // where they can be looked at
    gone: std.ArrayList(*One) = .empty, // no longer in the list, and somebody may look at one yet
    last: u32 = 0, // the newest id
    batch: u32 = 0,
    live: bool = false, // that batch is at work
    from: i64 = 0, // since then
    jobs: u32 = 0, // the commands in the background up to this one are an earlier chat's (tasks.zig)

    fn lock(c: *Crew) void {
        while (!c.busy.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn deinit(c: *Crew) void {
        for ([_]*std.ArrayList(*One){ &c.all, &c.gone }) |l| {
            for (l.items) |x| c.free(x);
            l.deinit(c.gpa);
            l.* = .empty;
        }
    }

    fn free(c: *Crew, x: *One) void {
        if (x.pane) |p| p.destroy();
        c.gpa.destroy(x);
    }

    /// (The thread that shows them frees them: `sweep`.)
    fn drop(c: *Crew, x: *One) void {
        if (c.dock == null) return c.free(x);
        c.gone.append(c.gpa, x) catch {};
    }

    /// Whether `x` is no longer in the list.
    pub fn left(c: *Crew, x: *const One) bool {
        c.lock();
        defer c.busy.unlock();
        for (c.all.items) |y| if (x == y) return false;
        return true;
    }

    /// All of them put aside with their chat (page.zig), to `give` back or to `forget`.
    pub fn take(c: *Crew) std.ArrayList(*One) {
        c.lock();
        defer c.busy.unlock();
        defer c.all = .empty;
        return c.all;
    }

    pub fn give(c: *Crew, l: std.ArrayList(*One)) void {
        c.clear();
        c.lock();
        defer c.busy.unlock();
        c.all.deinit(c.gpa);
        c.all = l;
    }

    pub fn forget(c: *Crew, l: *std.ArrayList(*One)) void {
        c.lock();
        defer c.busy.unlock();
        for (l.items) |x| c.drop(x);
        l.deinit(c.gpa);
        l.* = .empty;
    }

    /// By the thread that shows them, when it looks at none of those.
    pub fn sweep(c: *Crew) void {
        c.lock();
        defer c.busy.unlock();
        for (c.gone.items) |x| c.free(x);
        c.gone.clearRetainingCapacity();
    }

    /// The views of all of them.
    pub fn panes(c: *Crew, a: std.mem.Allocator, out: *std.ArrayList(*Pane)) !void {
        c.lock();
        defer c.busy.unlock();
        for (c.all.items) |x| if (x.pane) |p| try out.append(a, p);
    }

    pub fn get(c: *Crew, id: u32) ?*One {
        c.lock();
        defer c.busy.unlock();
        for (c.all.items) |x| if (x.id == id) return x;
        return null;
    }

    /// Those of one reply: `add` each, and `over` once all have ended.
    pub fn start(c: *Crew) void {
        c.lock();
        defer c.busy.unlock();
        c.batch += 1;
        c.live = true;
        c.from = term.nowMs();
    }

    pub fn over(c: *Crew) void {
        c.lock();
        defer c.busy.unlock();
        c.live = false;
        for (c.all.items) |x| x.owed = x.batch == c.batch and x.is == .failed;
    }

    /// The model has gone on with what they brought it: none that is over is in its way any more.
    pub fn settle(c: *Crew) void {
        c.lock();
        defer c.busy.unlock();
        for (c.all.items) |x| x.owed = false;
    }

    /// Null: no memory for it, it works unseen.
    pub fn add(c: *Crew, title: []const u8) ?*One {
        c.lock();
        defer c.busy.unlock();
        while (c.all.items.len >= kept and c.all.items[0].batch != c.batch) c.drop(c.all.orderedRemove(0));
        const x = c.gpa.create(One) catch return null;
        c.last += 1;
        x.* = .{ .id = c.last, .batch = c.batch };
        x.title_n = put(&x.title, title);
        c.all.append(c.gpa, x) catch {
            c.gpa.destroy(x);
            return null;
        };
        return x;
    }

    pub fn begin(c: *Crew, x_: ?*One) void {
        const x = x_ orelse return;
        c.lock();
        defer c.busy.unlock();
        x.is = .works;
        x.from = term.nowMs();
        x.does_n = put(&x.does, "thinks"); // (until its first step: later the last one stands while it thinks)
    }

    pub fn doing(c: *Crew, x_: ?*One, what: []const u8) void {
        const x = x_ orelse return;
        c.lock();
        defer c.busy.unlock();
        x.does_n = put(&x.does, what);
    }

    /// One more piece of the reply that runs, or so many tokens in all (0: it is there, and is counted
    /// elsewhere).
    pub fn wrote(c: *Crew, x_: ?*One, n: ?usize) void {
        const x = x_ orelse return;
        c.lock();
        defer c.busy.unlock();
        x.tokens = n orelse x.tokens + 1;
    }

    /// A reply of its own ended with `n` tokens: they are its own, and the chat counts them elsewhere.
    pub fn replied(c: *Crew, x_: ?*One, n: usize) void {
        const x = x_ orelse return;
        c.lock();
        defer c.busy.unlock();
        x.past += @max(n, x.tokens);
        x.tokens = 0;
    }

    pub fn asks(c: *Crew, x_: ?*One, yes: bool) void {
        const x = x_ orelse return;
        c.lock();
        defer c.busy.unlock();
        x.asks = yes;
    }

    /// The line in the chat of one that is called so; 0: it has none.
    pub fn lineOf(c: *Crew, title: []const u8) u32 {
        c.lock();
        defer c.busy.unlock();
        var i = c.all.items.len;
        while (i > 0) {
            i -= 1;
            const x = c.all.items[i];
            if (x.line == 0 or !std.mem.eql(u8, x.title[0..x.title_n], title[0..@min(title.len, x.title_n)])) continue; // (also an older batch: its report can come late)
            defer x.line = 0;
            return x.line;
        }
        return 0;
    }

    pub fn end(c: *Crew, x_: ?*One, ok: bool) void {
        const x = x_ orelse return;
        c.lock();
        defer c.busy.unlock();
        x.is = if (ok) .done else .failed;
        x.ms = term.nowMs() - x.from;
        x.tokens = 0;
    }

    pub fn cost(c: *Crew, x_: ?*One, dollars: f64) void {
        const x = x_ orelse return;
        c.lock();
        defer c.busy.unlock();
        x.dollars = dollars;
    }

    /// Another chat: they were the other one's.
    pub fn clear(c: *Crew) void {
        c.lock();
        defer c.busy.unlock();
        for (c.all.items) |x| c.drop(x);
        c.all.clearRetainingCapacity();
    }

    /// Tokens the running replies have written so far.
    pub fn tokens(c: *Crew) usize {
        c.lock();
        defer c.busy.unlock();
        var s: usize = 0;
        for (c.all.items) |x| s += x.tokens;
        return s;
    }

    /// The one word for what the first of them at work does ("Reading…"); "": none is.
    pub fn word(c: *Crew, buf: []u8) []const u8 {
        var db: [160]u8 = undefined;
        @memset(&db, 0);
        var have = false;
        c.lock();
        defer c.busy.unlock();
        if (!c.live) return "";
        for (c.all.items) |x| {
            if (x.batch != c.batch or (x.is != .waits and x.is != .works)) continue;
            have = true;
            if (x.does_n > 0) {
                const n = @min(x.does_n, db.len);
                @memcpy(db[0..n], x.does[0..n]);
                db[n] = 0;
                break;
            }
        }
        if (!have) return "";
        var wb: [64]u8 = undefined;
        const w = live.word(&wb, if (std.mem.indexOfScalar(u8, &db, 0)) |i| db[0..i] else "thinks");
        return std.fmt.bufPrint(buf, "{s}…", .{w}) catch "";
    }

    /// "6 subagents at work", "3 of 6 subagents at work"; "": none is.
    pub fn now(c: *Crew, buf: []u8) []const u8 {
        c.lock();
        defer c.busy.unlock();
        if (!c.live) return "";
        var n: usize = 0;
        var of: usize = 0;
        for (c.all.items) |x| if (x.batch == c.batch) {
            of += 1;
            n += @intFromBool(x.is == .waits or x.is == .works);
        };
        const s = if (of == 1) "" else "s";
        return if (n == 0) "" else (if (n == of) std.fmt.bufPrint(buf, "{d} subagent{s} at work", .{ n, s }) else std.fmt.bufPrint(buf, "{d} of {d} subagents at work", .{ n, of })) catch "";
    }

    /// Those of the reply that runs and those that failed just now, or (`old`) the others of this chat,
    /// the newest first.
    pub fn list(c: *Crew, a: std.mem.Allocator, out: *std.ArrayList(Item), old: bool) !void {
        c.lock();
        defer c.busy.unlock();
        var end_ = c.all.items.len;
        while (end_ > 0) {
            const b = c.all.items[end_ - 1].batch;
            var i = end_;
            while (i > 0 and c.all.items[i - 1].batch == b) i -= 1;
            for (c.all.items[i..end_]) |x| if (old != (x.owed or (c.live and b == c.batch and x.is != .done))) try out.append(a, .{
                .key = .{ .id = x.id },
                .name = try a.dupe(u8, x.title[0..x.title_n]),
                .what = if (x.is == .works) try a.dupe(u8, text.completePrefix(x.does[0..x.does_n])) else if (x.is != .failed) "" else if (x.why_n == 0) "failed" else try std.mem.concat(a, u8, &.{ "failed: ", text.completePrefix(x.why[0..x.why_n]) }),
                .ms = if (x.is == .done or x.is == .failed) x.ms else null,
                .from = x.from,
                .dollars = x.dollars,
                .tokens = x.past + x.tokens,
                .is = switch (x.is) {
                    .waits, .works => if (x.asks) .asks else .works,
                    .done => .done,
                    .failed => .failed,
                },
            });
            end_ = i;
        }
    }
};

fn put(b: []u8, s: []const u8) usize {
    const t = text.completePrefix(s[0..@min(s.len, b.len)]);
    const n = std.mem.indexOfScalar(u8, t, '\n') orelse t.len;
    @memcpy(b[0..n], t[0..n]);
    return n;
}

test "crew: those at work first, and those of before stay" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c: Crew = .{ .gpa = std.testing.allocator };
    defer c.deinit();
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("", c.now(&b));
    try std.testing.expectEqualStrings("", c.word(&b));
    c.start();
    const x = c.add("Audit site\nmore");
    const y = c.add("Audit codecs");
    try std.testing.expectEqualStrings("2 subagents at work", c.now(&b));
    try std.testing.expectEqualStrings("Thinking…", c.word(&b)); // (none has begun: it thinks)
    c.begin(x);
    c.doing(x, "reads a.ts");
    try std.testing.expectEqualStrings("Reading…", c.word(&b)); // (the live line's one word, not the count)
    c.wrote(x, null); // (it thinks about it)
    try std.testing.expectEqual(@as(usize, 1), c.tokens());
    c.replied(x, 1200); // (its row keeps them, the running count has them no more)
    try std.testing.expectEqual(@as(usize, 0), c.tokens());
    try std.testing.expectEqual(@as(usize, 1200), x.?.past);
    c.begin(y);
    c.end(y, false);
    try std.testing.expectEqualStrings("1 of 2 subagents at work", c.now(&b));
    var l: std.ArrayList(Item) = .empty;
    try c.list(a, &l, true);
    try std.testing.expectEqual(@as(usize, 0), l.items.len);
    try c.list(a, &l, false);
    try std.testing.expectEqualStrings("Audit site", l.items[0].name);
    try std.testing.expect(std.mem.eql(u8, l.items[0].what, "reads a.ts") and l.items[0].from > 0 and l.items[0].is == .works);
    c.asks(x, true);
    try c.list(a, &l, false);
    try std.testing.expect(l.items[2].is == .asks);
    c.asks(x, false);
    try std.testing.expectEqualStrings("failed", l.items[1].what);
    try std.testing.expect(l.items[0].ms == null and l.items[1].is == .failed and l.items[1].ms != null);
    c.end(x, true);
    c.over();
    c.settle();
    c.start(); // the next turn's
    _ = c.add("third");
    l.clearRetainingCapacity();
    try c.list(a, &l, false);
    try c.list(a, &l, true);
    try std.testing.expectEqualStrings("third", l.items[0].name);
    try std.testing.expect(l.items[0].from == 0); // it waits
    try std.testing.expect(std.mem.eql(u8, l.items[1].name, "Audit site") and l.items[1].is == .done);
    try std.testing.expectEqual(@as(usize, 3), l.items.len);
    c.over();
    c.clear();
    try std.testing.expectEqual(@as(usize, 0), c.all.items.len);
}

test "crew: one that is done leaves the list, one that failed once the model has gone on; all are kept" {
    const a = std.testing.allocator;
    var c: Crew = .{ .gpa = a };
    defer c.deinit();
    const T = struct {
        fn shows(x: *Crew, old: bool) ![]const u8 {
            var l: std.ArrayList(Item) = .empty;
            var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer ar.deinit();
            try x.list(ar.allocator(), &l, old);
            const S = struct {
                var b: [16]u8 = undefined;
            };
            for (l.items, 0..) |i, n| S.b[n] = i.name[0];
            return S.b[0..l.items.len];
        }
    };
    const eq = std.testing.expectEqualStrings;
    c.start();
    var x: [3]?*One = undefined;
    for (&x, [_][]const u8{ "a", "b", "c" }) |*o, n| {
        o.* = c.add(n);
        c.begin(o.*);
    }
    c.end(x[0], true);
    c.end(x[1], false);
    try eq("bc", try T.shows(&c, false)); // (one that is done has its line in the chat)
    try eq("a", try T.shows(&c, true));
    c.end(x[2], true);
    c.over();
    try eq("b", try T.shows(&c, false));
    try eq("ac", try T.shows(&c, true));
    c.settle(); // it has said what it does about it
    try eq("", try T.shows(&c, false));
    try eq("abc", try T.shows(&c, true));
    c.start(); // the next ones, and nothing of the others
    c.begin(c.add("d"));
    try eq("d", try T.shows(&c, false));
}
