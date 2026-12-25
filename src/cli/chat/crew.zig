//! The subagents of this chat: what each does now or did last, and how it ended. Their threads fill
//! it in, the list under the composer shows it (under.zig). Those of earlier turns stay for as long
//! as the chat is open.
const std = @import("std");
const text = @import("text.zig");
const term = @import("term.zig");
const Item = @import("under.zig").Item;

const kept = 200; // more than that, and the oldest go

pub const One = struct {
    id: u32,
    batch: u32, // those of one reply
    title: [96]u8 = undefined,
    title_n: usize = 0,
    does: [160]u8 = undefined,
    does_n: usize = 0,
    tokens: usize = 0, // of the reply that runs
    from: i64 = 0,
    ms: i64 = 0, // once it ended
    is: enum { waits, works, done, failed } = .waits,
};

pub const Crew = struct {
    gpa: std.mem.Allocator = std.heap.page_allocator,
    busy: std.atomic.Mutex = .unlocked, // held for a few copies only
    all: std.ArrayList(*One) = .empty,
    last: u32 = 0, // the newest id
    batch: u32 = 0,
    live: bool = false, // that batch is at work
    from: i64 = 0, // since then

    fn lock(c: *Crew) void {
        while (!c.busy.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn deinit(c: *Crew) void {
        for (c.all.items) |x| c.gpa.destroy(x);
        c.all.deinit(c.gpa);
        c.all = .empty;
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
    }

    /// Null: no memory for it, it works unseen.
    pub fn add(c: *Crew, title: []const u8) ?*One {
        c.lock();
        defer c.busy.unlock();
        while (c.all.items.len >= kept and c.all.items[0].batch != c.batch) c.gpa.destroy(c.all.orderedRemove(0));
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

    /// One more piece of the reply that runs; `over_`: the reply is there, and is counted elsewhere.
    pub fn wrote(c: *Crew, x_: ?*One, over_: bool) void {
        const x = x_ orelse return;
        c.lock();
        defer c.busy.unlock();
        x.tokens = if (over_) 0 else x.tokens + 1;
    }

    pub fn end(c: *Crew, x_: ?*One, ok: bool) void {
        const x = x_ orelse return;
        c.lock();
        defer c.busy.unlock();
        x.is = if (ok) .done else .failed;
        x.ms = term.nowMs() - x.from;
        x.tokens = 0;
    }

    /// Another chat: they were the other one's.
    pub fn clear(c: *Crew) void {
        c.lock();
        defer c.busy.unlock();
        for (c.all.items) |x| c.gpa.destroy(x);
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

    /// Those at work, or (`old`) those of earlier turns, the newest first.
    pub fn list(c: *Crew, a: std.mem.Allocator, out: *std.ArrayList(Item), old: bool) !void {
        c.lock();
        defer c.busy.unlock();
        var end_ = c.all.items.len;
        while (end_ > 0) {
            const b = c.all.items[end_ - 1].batch;
            var i = end_;
            while (i > 0 and c.all.items[i - 1].batch == b) i -= 1;
            if (old != (c.live and b == c.batch)) for (c.all.items[i..end_]) |x| try out.append(a, .{
                .key = .{ .id = x.id },
                .name = try a.dupe(u8, x.title[0..x.title_n]),
                .what = if (x.is == .waits) "waits" else try a.dupe(u8, x.does[0..x.does_n]),
                .ms = if (x.is == .done or x.is == .failed) x.ms else null,
                .is = switch (x.is) {
                    .waits, .works => .works,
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

test "crew: those at work first, the last step stands, and those of before stay" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c: Crew = .{ .gpa = std.testing.allocator };
    defer c.deinit();
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("", c.now(&b));
    c.start();
    const x = c.add("Audit site\nmore");
    const y = c.add("Audit codecs");
    try std.testing.expectEqualStrings("2 subagents at work", c.now(&b));
    c.begin(x);
    c.doing(x, "reads a.ts");
    c.wrote(x, false); // (it thinks about it)
    try std.testing.expectEqual(@as(usize, 1), c.tokens());
    c.begin(y);
    c.end(y, false);
    try std.testing.expectEqualStrings("1 of 2 subagents at work", c.now(&b));
    var l: std.ArrayList(Item) = .empty;
    try c.list(a, &l, true);
    try std.testing.expectEqual(@as(usize, 0), l.items.len);
    try c.list(a, &l, false);
    try std.testing.expectEqualStrings("Audit site", l.items[0].name);
    try std.testing.expectEqualStrings("reads a.ts", l.items[0].what);
    try std.testing.expect(l.items[0].ms == null and l.items[1].is == .failed and l.items[1].ms != null);
    c.end(x, true);
    c.over();
    c.start(); // the next turn's
    _ = c.add("third");
    l.clearRetainingCapacity();
    try c.list(a, &l, false);
    try c.list(a, &l, true);
    try std.testing.expectEqualStrings("third", l.items[0].name);
    try std.testing.expectEqualStrings("waits", l.items[0].what);
    try std.testing.expectEqualStrings("Audit site", l.items[1].name);
    try std.testing.expectEqual(@as(usize, 3), l.items.len);
    c.over();
    c.clear();
    try std.testing.expectEqual(@as(usize, 0), c.all.items.len);
}
