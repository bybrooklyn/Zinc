//! The subagents at work, as rows under the line: what each does now, its steps, how long it
//! has been at it and how much it wrote. Their threads fill it in; the composer draws it.
const std = @import("std");
const text = @import("text.zig");
const wrap = @import("wrap.zig");
const theme = @import("theme.zig");
const term = @import("term.zig");
const took = @import("remote_info.zig").took;
const count = @import("stats.zig").count;

pub const max = 8;

const One = struct {
    title: [96]u8 = undefined,
    title_n: usize = 0,
    doing: [160]u8 = undefined,
    doing_n: usize = 0,
    steps: usize = 0,
    tokens: usize = 0, // of the replies that ended
    now: usize = 0, // and of the one that runs
    from: i64 = 0,
    ms: i64 = 0, // once it ended
    is: enum { waits, works, done, failed } = .waits,
};

pub const Crew = struct {
    busy: std.atomic.Mutex = .unlocked, // held for a few copies only
    all: [max]One = undefined,
    n: usize = 0,

    fn lock(c: *Crew) void {
        while (!c.busy.tryLock()) std.atomic.spinLoopHint();
    }

    /// A row for it; null: no more room, it works unseen.
    pub fn add(c: *Crew, title: []const u8) ?usize {
        c.lock();
        defer c.busy.unlock();
        if (c.n == max) return null;
        const x = &c.all[c.n];
        x.* = .{};
        x.title_n = put(&x.title, title);
        c.n += 1;
        return c.n - 1;
    }

    pub fn begin(c: *Crew, i: ?usize) void {
        c.lock();
        defer c.busy.unlock();
        const x = &c.all[i orelse return];
        x.is = .works;
        x.from = term.nowMs();
        x.doing_n = put(&x.doing, "Thinking");
    }

    pub fn doing(c: *Crew, i: ?usize, what: []const u8) void {
        c.lock();
        defer c.busy.unlock();
        const x = &c.all[i orelse return];
        x.doing_n = put(&x.doing, what);
    }

    pub fn step(c: *Crew, i: ?usize) void {
        c.lock();
        defer c.busy.unlock();
        c.all[i orelse return].steps += 1;
    }

    /// One more piece of the reply that runs, or (`whole`) all of it, by the server's count.
    pub fn wrote(c: *Crew, i: ?usize, whole: ?usize) void {
        c.lock();
        defer c.busy.unlock();
        const x = &c.all[i orelse return];
        if (whole) |n| {
            x.tokens += n;
            x.now = 0;
        } else x.now += 1;
    }

    pub fn end(c: *Crew, i: ?usize, ok: bool) void {
        c.lock();
        defer c.busy.unlock();
        const x = &c.all[i orelse return];
        x.is = if (ok) .done else .failed;
        x.ms = term.nowMs() - x.from;
    }

    pub fn clear(c: *Crew) void {
        c.lock();
        defer c.busy.unlock();
        c.n = 0;
    }

    /// Tokens the running replies have written so far.
    pub fn tokens(c: *Crew) usize {
        c.lock();
        defer c.busy.unlock();
        var s: usize = 0;
        for (c.all[0..c.n]) |x| s += x.now;
        return s;
    }

    /// The rows, a '\n' after each: "⠹ Audit amd.c    Read src/c/amd.c      6 steps  1m 08s  4.1K tokens".
    pub fn rows(c: *Crew, w: *std.Io.Writer, cols: usize, color: bool, spin: []const u8, now: i64) !void {
        c.lock();
        defer c.busy.unlock();
        const dim = if (color) theme.dim else "";
        const off = if (color) theme.reset else "";
        var wide: usize = 0;
        for (c.all[0..c.n]) |*x| wide = @max(wide, text.width(x.title[0..x.title_n]));
        wide = @min(wide, @max(12, cols * 2 / 5));
        for (c.all[0..c.n]) |*x| {
            var tb: [120]u8 = undefined;
            var db: [200]u8 = undefined;
            var fb: [96]u8 = undefined;
            var t1: [24]u8 = undefined;
            var t2: [16]u8 = undefined;
            const title = wrap.truncate(&tb, x.title[0..x.title_n], wide);
            const mark, const tone = switch (x.is) {
                .waits => .{ "·", dim },
                .works => .{ spin, if (color) theme.heat(now - x.from) else "" },
                .done => .{ theme.dot, dim },
                .failed => .{ theme.dot, if (color) theme.bad else "" },
            };
            const right = if (x.is == .waits) "waits" else try std.fmt.bufPrint(&fb, "{d} step{s}" ++ text.sep ++ "{s}" ++ text.sep ++ "{s} tokens", .{ x.steps, if (x.steps == 1) "" else "s", took(&t1, if (x.is == .works) now - x.from else x.ms), count(&t2, x.tokens + x.now) });
            try w.print("{s}{s}{s} {f}", .{ tone, mark, off, text.safe(title) });
            var at = 2 + text.width(title);
            const gap = 2 + wide - text.width(title);
            const room = (cols -| 1) -| (at + gap + text.width(right) + 2);
            const what = if (x.is == .works and room >= 10) wrap.truncate(&db, x.doing[0..x.doing_n], room) else if (x.is == .failed and room >= 10) "no answer" else "";
            try w.splatByteAll(' ', gap);
            try w.print("{s}{f}", .{ dim, text.safe(what) });
            at += gap + text.width(what);
            if (at + text.width(right) + 2 < cols) {
                try w.splatByteAll(' ', (cols - 1) - at - text.width(right));
                try w.writeAll(right);
            }
            try w.print("{s}\n", .{off});
        }
    }
};

fn put(b: []u8, s: []const u8) usize {
    const t = text.completePrefix(s[0..@min(s.len, b.len)]);
    const n = std.mem.indexOfScalar(u8, t, '\n') orelse t.len;
    @memcpy(b[0..n], t[0..n]);
    return n;
}

test "crew: a row for each, within the width" {
    var c: Crew = .{};
    const a = c.add("Audit amd.c backend");
    const b = c.add("Audit the NVIDIA one, all of it, with every call and struct it uses");
    _ = c.add("Third");
    c.begin(a);
    c.doing(a, "Read src/c/amd.c, 900 lines\nmore");
    c.step(a);
    c.wrote(a, 1500);
    c.wrote(a, null);
    c.begin(b);
    c.end(b, false);
    for ([_]usize{ 60, 100, 200 }) |cols| {
        var w: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer w.deinit();
        try c.rows(&w.writer, cols, false, "*", term.nowMs());
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, w.written(), "\n"), '\n');
        var n: usize = 0;
        while (it.next()) |l| : (n += 1) try std.testing.expect(text.width(l) < cols);
        try std.testing.expectEqual(@as(usize, 3), n);
        try std.testing.expect(std.mem.startsWith(u8, w.written(), "* Audit amd.c backend"));
        try std.testing.expect(std.mem.indexOf(u8, w.written(), "1 step" ++ text.sep) != null and std.mem.indexOf(u8, w.written(), "waits\n") != null);
    }
    try std.testing.expectEqual(@as(usize, 1), c.tokens());
}
