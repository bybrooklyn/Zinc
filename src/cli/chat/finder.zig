//! A long list in the question panel: what is typed narrows it, the arrows choose.
const std = @import("std");
const panel = @import("panel.zig");
const keys = @import("keys.zig");
const text = @import("text.zig");
const Allocator = std.mem.Allocator;

pub const Finder = struct {
    gpa: Allocator,
    all: []const panel.Choice,
    query: std.ArrayList(u8) = .empty,
    shown: [panel.max_choices]panel.Choice = undefined,
    at: [panel.max_choices]usize = undefined, // where each stands in `all`
    n: usize = 0,
    hits: usize = 0,
    note: [120]u8 = undefined,
    q: [1]panel.Question,

    /// In place: the panel points into it. `query`: typed already.
    pub fn init(f: *Finder, gpa: Allocator, ask: []const u8, all: []const panel.Choice, query: []const u8) !void {
        f.* = .{ .gpa = gpa, .all = all, .q = .{.{ .text = ask, .choices = &.{}, .other = "" }} };
        try f.query.appendSlice(gpa, query);
        f.look();
    }

    pub fn deinit(f: *Finder) void {
        f.query.deinit(f.gpa);
    }

    /// True: the key was for the search.
    pub fn key(f: *Finder, p: *panel.Panel, k: keys.Key) !bool {
        switch (k) {
            .char => if (f.query.items.len < 100) try f.query.appendSlice(f.gpa, k.bytes()),
            .backspace => f.query.items.len = text.prev(f.query.items, f.query.items.len),
            .kill_start, .kill_word => f.query.clearRetainingCapacity(),
            .enter => return f.n == 0, // nothing to take
            .up, .down => return f.n == 0,
            else => return false,
        }
        f.look();
        p.cur[0] = 0;
        return true;
    }

    /// Every word has to be in it; what begins with the first one goes ahead.
    fn look(f: *Finder) void {
        f.n = 0;
        f.hits = 0;
        const s = std.mem.trim(u8, f.query.items, " ");
        var first = std.mem.tokenizeScalar(u8, s, ' ');
        const head = first.next() orelse "";
        for ([_]bool{ true, false }) |ahead| for (f.all, 0..) |c, i| {
            const starts = head.len == 0 or std.ascii.startsWithIgnoreCase(c.label, head);
            if (starts != ahead or !has(c, s)) continue;
            f.hits += 1;
            if (f.n == f.shown.len) continue;
            f.shown[f.n] = c;
            f.at[f.n] = i;
            f.n += 1;
        };
        f.q[0].choices = f.shown[0..f.n];
        f.q[0].note = (if (s.len == 0) std.fmt.bufPrint(&f.note, "Type to search {d}.", .{f.all.len}) else if (f.hits == 0) std.fmt.bufPrint(&f.note, "Search: {s}   nothing has that", .{s}) else std.fmt.bufPrint(&f.note, "Search: {s}   {d} found", .{ s, f.hits })) catch "";
    }

    fn has(c: panel.Choice, s: []const u8) bool {
        var it = std.mem.tokenizeScalar(u8, s, ' ');
        while (it.next()) |w| if (std.ascii.findIgnoreCase(c.label, w) == null and std.ascii.findIgnoreCase(c.note, w) == null) return false;
        return true;
    }

    /// What was chosen, in `all`.
    pub fn chosen(f: *const Finder, p: *const panel.Panel) ?usize {
        return if (p.state == .done and p.cur[0] < f.n) f.at[p.cur[0]] else null;
    }
};

/// Show it; null: the user left.
pub fn pick(gpa: Allocator, show: anytype, ask: []const u8, all: []const panel.Choice, query: []const u8) !?usize {
    var f: Finder = undefined;
    try f.init(gpa, ask, all, query);
    defer f.deinit();
    var p: panel.Panel = .init(gpa, "", &f.q);
    defer p.deinit();
    p.finder = &f;
    p.own = true;
    show.f(show.ctx, &p);
    return f.chosen(&p);
}

test "finder: typing narrows, the choice is one of the whole list" {
    const a = std.testing.allocator;
    var all: [40]panel.Choice = undefined;
    var names: [40][16]u8 = undefined;
    for (&all, &names, 0..) |*c, *b, i| c.* = .{ .label = try std.fmt.bufPrint(b, "model {d}", .{i}), .note = if (i == 33) "sees pictures" else "" };
    all[7].label = "The 3 of them";
    const T = struct {
        const T = @This();
        send: []const u8,
        out: std.Io.Writer.Allocating,
        fn show(t: *T, p: *panel.Panel) void {
            var ps: keys.Parser = .{};
            for (t.send) |b| if (ps.feed(b)) |k| p.key(k) catch unreachable;
            t.out.clearRetainingCapacity();
            _ = p.draw(&t.out.writer, 60, 40, false) catch unreachable;
        }
        fn go(t: *T, s: []const u8, list: []const panel.Choice, q: []const u8) !?usize {
            t.send = s;
            return pick(std.testing.allocator, .{ .ctx = t, .f = show }, "Which?", list, q);
        }
    };
    var t: T = .{ .send = "", .out = .init(a) };
    defer t.out.deinit();
    try std.testing.expectEqual(@as(?usize, 1), try t.go("\x1b[B\r", &all, ""));
    try std.testing.expect(std.mem.indexOf(u8, t.out.written(), "Type to search 40.") != null);
    try std.testing.expectEqual(@as(?usize, 33), try t.go("PICT\r", &all, ""));
    try std.testing.expectEqual(@as(?usize, 39), try t.go("9 \x1b[B\x1b[B\x1b[B\r", &all, "model ")); // 9, 19, 29, 39: digits are for the search
    try std.testing.expectEqual(@as(?usize, 7), try t.go("the 3\r", &all, ""));
    try std.testing.expectEqual(@as(?usize, null), try t.go("zzz\r", &all, ""));
    try std.testing.expect(std.mem.indexOf(u8, t.out.written(), "nothing has that") != null);
    try std.testing.expectEqual(@as(?usize, 3), try t.go("zz\r\x7f\x7f3\r", &all, "")); // an enter on nothing takes nothing
    try std.testing.expectEqual(@as(?usize, null), try t.go("\x1b", &all, "")); // (still pending: closed by nobody, so nothing is chosen)
}
