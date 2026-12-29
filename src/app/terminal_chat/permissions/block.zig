//! The command in a question, right above the answers: whole where it has a few rows, else the rows
//! of the words that count, its beginning, and how to see the rest (Ctrl+O).
const std = @import("std");
const text = @import("../screen/text.zig");
const theme = @import("../screen/theme.zig");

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
            try more(w, n - end, 0, if (end == n) "ctrl+o folds it" else "ctrl+o goes on", k);
            out.rows += 1;
        }
        out.next = if (end == n) null else end;
        return out;
    }
    if (n <= most) {
        for (rows) |r| try row(w, s, r, hot, k.color);
        return .{ .rows = n, .next = if (n > 0) 0 else null };
    }
    out.next = 0;
    const first = for (rows, 0..) |r, i| {
        if (hot.len > 0 and in(r, hot[0..1])) break i;
    } else 0;
    if (most < 3) { // no room for what stands between
        if (most == 1) try part(w, s, rows[first], hot, k) else {
            try row(w, s, rows[first], hot, k.color);
            try more(w, n - 1, 0, all_of_it, k);
        }
        out.rows = most;
        return out;
    }
    const on = try pick(ar.allocator(), rows, hot, first, most);
    const last = std.mem.lastIndexOfScalar(bool, on, false).?;
    var i: usize = 0;
    while (i < n) : (out.rows += 1) {
        if (on[i]) {
            try row(w, s, rows[i], hot, k.color);
            i += 1;
            continue;
        }
        const from = i;
        var bold: usize = 0;
        while (i < n and !on[i]) : (i += 1) bold += @intFromBool(in(rows[i], hot));
        try more(w, i - from, bold, if (last < i) all_of_it else "", k);
    }
    return out;
}

const all_of_it = "ctrl+o shows all of it";

/// The only row there is room for: it must not look like all of the command.
fn part(w: *std.Io.Writer, s: []const u8, r: Row, hot: []const [2]u32, k: Look) !void {
    const end = if (k.width < 30) " …" else " … ctrl+o";
    const wide = k.width -| (indent + 1 + text.width(end));
    var to: usize = r[0];
    var n: usize = 0;
    while (to < r[1]) {
        const next = text.next(s, to);
        n += if (s[to] == '\t') 4 else text.width(s[to..next]);
        if (n > wide) break;
        to = next;
    }
    var o: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer o.deinit();
    try row(&o.writer, s, .{ r[0], @intCast(to) }, hot, k.color);
    try w.print("{s}{s}{s}{s}\n", .{ std.mem.trimEnd(u8, o.written(), " \n"), if (k.color) theme.dim else "", end, if (k.color) theme.reset else "" });
}

/// Whether one of the words is in the row.
fn in(r: Row, hot: []const [2]u32) bool {
    for (hot) |h| if (h[0] < r[1] and h[1] > r[0] and h[0] < h[1]) return true;
    return false;
}

/// Which rows stand there: those with a word that counts, the first and then from the last one on, and
/// only after them the beginning, as long as there is room for it and the "more lines" in between.
fn pick(a: std.mem.Allocator, rows: []const Row, hot: []const [2]u32, first: usize, most: usize) ![]const bool {
    const on = try a.alloc(bool, rows.len);
    @memset(on, false);
    on[first] = true;
    var i = rows.len;
    while (i > 0) {
        i -= 1;
        if (in(rows[i], hot) and !fits(on, i, most)) break;
    }
    for (0..rows.len) |x| if (!fits(on, x, most)) break;
    return on;
}

/// Row `i` too, if there is room.
fn fits(on: []bool, i: usize, most: usize) bool {
    if (on[i]) return true;
    on[i] = true;
    var n: usize = 0;
    for (on, 0..) |x, j| n += @intFromBool(x or j == 0 or on[j - 1]);
    if (n > most) on[i] = false;
    return on[i];
}

/// `bold`: how many of the `n` lines that are not there have a word that counts.
fn more(w: *std.Io.Writer, n: usize, bold: usize, how: []const u8, k: Look) !void {
    try w.splatByteAll(' ', indent);
    var b: [100]u8 = undefined;
    var c: [120]u8 = undefined;
    var o: std.Io.Writer = .fixed(&b);
    if (n > 0) try o.print("… {d} more line{s}", .{ n, if (n == 1) "" else "s" });
    if (bold > 0) try o.print(", {d} bold", .{bold});
    if (n > 0 and how.len > 0) try o.writeAll(text.sep);
    try o.writeAll(how);
    try w.print("{s}{s}{s}\n", .{ if (k.color) theme.dim else "", @import("../screen/wrap.zig").truncate(&c, o.buffered(), k.width -| (indent + 1)), if (k.color) theme.reset else "" });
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
    // hardly any room: the word that counts still shows, and nothing is wider than the window
    for ([_]usize{ 1, 2, 3 }) |m| for ([_]usize{ 14, 30 }) |wide| {
        var o: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer o.deinit();
        const d = try draw(std.testing.allocator, &o.writer, long, &at, .{ .width = wide, .most = m });
        try std.testing.expect(d.rows <= m and std.mem.indexOf(u8, o.written(), if (m == 1) "    sudo …" else "    sudo\n") != null);
        var it = std.mem.splitScalar(u8, o.written(), '\n');
        while (it.next()) |l| try std.testing.expect(text.width(l) <= wide);
    };
    _ = try T.eq("    ab\n", "a\x1b[2Jb", &.{}, k); // its bytes do nothing here
    // one row for a command of two: it does not look like all of it
    _ = try T.eq("    rm -rf build && git push … ctrl+o\n", "rm -rf build && git push --force origin main", &.{}, .{ .width = 39, .most = 1 });
}

fn drawn(a: std.mem.Allocator, s: []const u8, words: []const [2]u32, most: usize) ![]const u8 {
    var o: std.Io.Writer.Allocating = .init(a);
    const d = try draw(std.testing.allocator, &o.writer, s, words, .{ .width = 60, .most = most });
    try std.testing.expectEqual(std.mem.count(u8, o.written(), "\n"), d.rows);
    try std.testing.expect(d.rows <= most);
    return o.written();
}

test "each row with a word that counts stands in the question before any other" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "kill 1\n");
    for (0..60) |i| try s.print(a, "echo {d}\n", .{i});
    const at: u32 = @intCast(s.items.len);
    try s.appendSlice(a, "sudo cp x /etc/y\nls");
    const two = [_][2]u32{ .{ 0, 4 }, .{ at, at + 4 } };
    try std.testing.expectEqualStrings("    kill 1\n    echo 0\n    echo 1\n    … 58 more lines\n    sudo cp x /etc/y\n    … 1 more line   ctrl+o shows all of it\n", try drawn(a, s.items, &two, 6));
    // too many for the room: the first and the last, and how many more there are
    var many: std.ArrayList([2]u32) = .empty;
    try many.append(a, two[0]);
    for (0..10) |i| {
        const x: u32 = @intCast(std.mem.indexOf(u8, s.items, try std.fmt.allocPrint(a, "echo {d}\n", .{10 + 3 * i})).?);
        try many.append(a, .{ x, x + 4 });
    }
    try many.append(a, two[1]);
    try std.testing.expectEqualStrings("    kill 1\n    … 37 more lines, 9 bold\n    echo 37\n    … 22 more lines\n    sudo cp x /etc/y\n    … 1 more line   ctrl+o shows all of it\n", try drawn(a, s.items, many.items, 6));
    // hardly any room
    try std.testing.expectEqualStrings("    sudo cp x /etc/y … ctrl+o\n", try drawn(a, s.items, two[1..], 1));
    try std.testing.expectEqualStrings("    sudo cp x /etc/y\n    … 62 more lines   ctrl+o shows all of it\n", try drawn(a, s.items, two[1..], 2));
}
