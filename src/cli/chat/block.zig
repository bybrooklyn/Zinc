//! The command in a question, right above the answers: whole where it has a few rows, else its
//! beginning, the row of the first word that counts, and how to see the rest (Ctrl+O).
const std = @import("std");
const text = @import("text.zig");
const theme = @import("theme.zig");

pub const Look = struct {
    width: usize,
    most: usize, // rows
    from: ?usize = null, // Ctrl+O: from this row on; null: the short way
    color: bool = false,
};

pub const Drawn = struct {
    rows: usize = 0, // written
    next: ?usize = null, // where Ctrl+O goes on; null: back to the short way
};

const indent = 4;
const Row = [2]u32;

/// `hot`: the bytes that are bold.
pub fn draw(gpa: std.mem.Allocator, w: *std.Io.Writer, s_: []const u8, hot: []const [2]u32, k: Look) !Drawn {
    const s = std.mem.trimEnd(u8, s_, " \n");
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const rows = try cut(ar.allocator(), s, @max(k.width -| (indent + 1), 8));
    const n = rows.len;
    const most = @max(k.most, 1);
    var out: Drawn = .{};
    if (k.from) |from| {
        const at = @min(from, n -| 1);
        const all = at == 0 and n < most; // (with the row that says how to close it)
        const end = if (all) n else @min(n, at + @max(most -| 1, 1));
        for (rows[at..end]) |r| try row(w, s, r, hot, k.color);
        out.rows = end - at;
        if (most > 1) {
            try more(w, n - end, if (end == n) "ctrl+o folds it" else "ctrl+o goes on", k);
            out.rows += 1;
        }
        out.next = if (end == n) null else end;
        return out;
    }
    if (n <= most) {
        for (rows) |r| try row(w, s, r, hot, k.color);
        return .{ .rows = n, .next = if (n > 0) 0 else null };
    }
    const first = if (hot.len > 0) for (rows, 0..) |r, i| {
        if (hot[0][0] < r[1]) break i;
    } else 0 else 0;
    const say = most > 1;
    const lead = if (first < most - @intFromBool(say) or most < 4) @max(most - @intFromBool(say), 1) else most - 3;
    for (rows[0..lead]) |r| try row(w, s, r, hot, k.color);
    out.rows = lead;
    out.next = 0;
    if (!say) return out;
    if (first >= lead and most >= 4) { // the word that counts is further down
        try more(w, first - lead, "", k);
        try row(w, s, rows[first], hot, k.color);
        try more(w, n - first - 1, "ctrl+o shows all of it", k);
        out.rows += 3;
    } else {
        try more(w, n - lead, "ctrl+o shows all of it", k);
        out.rows += 1;
    }
    return out;
}

fn more(w: *std.Io.Writer, n: usize, how: []const u8, k: Look) !void {
    try w.splatByteAll(' ', indent);
    var b: [80]u8 = undefined;
    var c: [120]u8 = undefined;
    const s = if (n == 0) how else std.fmt.bufPrint(&b, "… {d} more line{s}{s}{s}", .{ n, if (n == 1) "" else "s", if (how.len > 0) text.sep else "", how }) catch how;
    try w.print("{s}{s}{s}\n", .{ if (k.color) theme.dim else "", @import("wrap.zig").truncate(&c, s, k.width -| (indent + 1)), if (k.color) theme.reset else "" });
}

/// The rows of `s` in `width` columns: at its own line breaks, else after a word.
fn cut(a: std.mem.Allocator, s: []const u8, width: usize) ![]const Row {
    var out: std.ArrayList(Row) = .empty;
    var from: usize = 0;
    var gap: usize = 0; // after the last space of the row
    var wide: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\n') {
            try out.append(a, .{ @intCast(from), @intCast(i) });
            i += 1;
            from = i;
            gap = 0;
            wide = 0;
            continue;
        }
        const n = text.next(s, i);
        const cols = if (s[i] == '\t') 4 else text.width(s[i..n]);
        if (wide + cols > width and i > from) {
            const at = if (gap > from + (i - from) / 2) gap else i;
            try out.append(a, .{ @intCast(from), @intCast(from + std.mem.trimEnd(u8, s[from..at], " ").len) });
            from = at;
            i = at;
            gap = 0;
            wide = 0;
            continue;
        }
        wide += cols;
        if (s[i] == ' ') gap = n;
        i = n;
    }
    if (from < s.len) try out.append(a, .{ @intCast(from), @intCast(s.len) });
    return out.items;
}

fn row(w: *std.Io.Writer, s: []const u8, r: Row, hot: []const [2]u32, color: bool) !void {
    try w.splatByteAll(' ', indent);
    var i: usize = r[0];
    while (i < r[1]) {
        var end: usize = r[1];
        const on = for (hot) |h| {
            if (h[0] > i) end = @min(end, h[0]);
            if (h[0] <= i and i < h[1]) {
                end = @min(end, h[1]);
                break true;
            }
        } else false;
        if (on and color) try w.writeAll(theme.bold);
        var it = std.mem.splitScalar(u8, s[i..end], '\t');
        while (it.next()) |x| {
            try w.print("{f}", .{text.safe(x)});
            if (it.peek() != null) try w.writeAll("    ");
        }
        if (on and color) try w.writeAll(theme.reset);
        i = end;
    }
    try w.writeByte('\n');
}

const T = struct {
    fn eq(want: []const u8, s: []const u8, hot: []const [2]u32, k: Look) !?usize {
        var o: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer o.deinit();
        const d = try draw(std.testing.allocator, &o.writer, s, hot, k);
        try std.testing.expectEqualStrings(want, o.written());
        try std.testing.expectEqual(std.mem.count(u8, want, "\n"), d.rows);
        return d.next;
    }
};

test "a command in a question: whole, or its beginning, the word that counts, and the way to all of it" {
    _ = try T.eq("    make; \x1b[1msudo\x1b[0m x\n", "make; sudo x\n", &.{.{ 6, 10 }}, .{ .width = 40, .most = 6, .color = true });
    _ = try T.eq("    one two\n    three\n        four\n", "one two three\n\tfour", &.{}, .{ .width = 15, .most = 6 });
    const long = "l1\nl2\nl3\nl4\nl5\nl6\nl7\nsudo\nl9\n";
    const at = [_][2]u32{.{ 21, 25 }};
    const k: Look = .{ .width = 60, .most = 6 };
    try std.testing.expectEqual(@as(?usize, 0), try T.eq("    l1\n    l2\n    l3\n    l4\n    l5\n    … 4 more lines   ctrl+o shows all of it\n", long, &.{}, k));
    _ = try T.eq("    l1\n    l2\n    l3\n    … 4 more lines\n    sudo\n    … 1 more line   ctrl+o shows all of it\n", long, &at, k);
    // Ctrl+O: as much as there is room for, on to the end, and back
    try std.testing.expectEqual(@as(?usize, 5), try T.eq("    l1\n    l2\n    l3\n    l4\n    l5\n    … 4 more lines   ctrl+o goes on\n", long, &at, .{ .width = 60, .most = 6, .from = 0 }));
    try std.testing.expectEqual(@as(?usize, null), try T.eq("    l6\n    l7\n    sudo\n    l9\n    ctrl+o folds it\n", long, &at, .{ .width = 60, .most = 6, .from = 5 }));
    try std.testing.expectEqual(@as(?usize, null), try T.eq("    l1\n    l2\n    l3\n    l4\n    l5\n    l6\n    l7\n    sudo\n    l9\n    ctrl+o folds it\n", long, &at, .{ .width = 60, .most = 20, .from = 0 }));
    // hardly any room: something of it still shows, and nothing is wider than the window
    for ([_]usize{ 1, 2, 3 }) |m| for ([_]usize{ 14, 30 }) |wide| {
        var o: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer o.deinit();
        const d = try draw(std.testing.allocator, &o.writer, long, &at, .{ .width = wide, .most = m });
        try std.testing.expect(d.rows <= m and std.mem.startsWith(u8, o.written(), "    l1\n"));
        var it = std.mem.splitScalar(u8, o.written(), '\n');
        while (it.next()) |l| try std.testing.expect(text.width(l) <= wide);
    };
    _ = try T.eq("    ab\n", "a\x1b[2Jb", &.{}, k); // its bytes do nothing here
}
