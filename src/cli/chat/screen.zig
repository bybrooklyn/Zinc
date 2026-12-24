//! The conversation on a screen of its own (docs/29): kept as it was written, so that it can be
//! scrolled, marked with the mouse and drawn again in a window of another size. Leaving the
//! chat gives the terminal back as it was before. dock.zig writes it, over its own rows.
const std = @import("std");
const text = @import("text.zig");
const Allocator = std.mem.Allocator;

pub const enter = "\x1b[?1049h\x1b[H\x1b[2J\x1b[?1002h\x1b[?1006h";
pub const leave = "\x1b[?1002l\x1b[?1006l\x1b[r\x1b[?1049l";

const Row = struct { line: u32, from: u32, to: u32 }; // offsets in `b`: where its line begins, and its own part
pub const Spot = struct { row: usize, col: usize };

pub const Screen = struct {
    gpa: Allocator,
    b: std.ArrayList(u8) = .empty, // the text with its colours; a line does not count on the one before
    rows: std.ArrayList(Row) = .empty,
    width: usize = 80,
    max: usize = 6 << 20, // bytes kept
    style: std.ArrayList(u8) = .empty, // the colours that are on at the end of `b`
    owed: bool = false, // ... which the new line has not got yet
    top: ?usize = null, // the first row shown; null: the newest rows
    mark: ?[2]Spot = null, // from where the button went down to where it is
    drawn: std.ArrayList(u64) = .empty, // what stands in each row of the window
    at: isize = 0, // the row that stands in its first one (less than 0: free rows over the text)
    tmp: std.ArrayList(u8) = .empty,

    pub fn deinit(s: *Screen) void {
        for ([_]*std.ArrayList(u8){ &s.b, &s.style, &s.tmp }) |l| l.deinit(s.gpa);
        s.rows.deinit(s.gpa);
        s.drawn.deinit(s.gpa);
    }

    /// More text, whole characters and sequences. What is for the terminal itself (a picture's
    /// data, the clipboard) goes into `past`.
    pub fn add(s: *Screen, t: []const u8, past: *std.ArrayList(u8)) !void {
        const from = if (s.b.items.len > 0 and s.b.items[s.b.items.len - 1] != '\n') s.rows.items[s.rows.items.len - 1].line else s.b.items.len;
        var i: usize = 0;
        while (i < t.len) {
            const j = i;
            switch (t[i]) {
                0x1b => {
                    i += seq(t[i..]);
                    const e = t[j..i];
                    if (e.len < 3) continue;
                    if (e[1] == ']' or e[1] == '_') try past.appendSlice(s.gpa, e);
                    if (e[1] != '[' or (e[e.len - 1] != 'm' and e[e.len - 1] != 'X')) continue;
                    if (e[e.len - 1] == 'X') try s.pay() else try s.tint(e);
                    if (!s.owed) try s.b.appendSlice(s.gpa, e);
                },
                '\n' => {
                    if (s.style.items.len > 0 and !s.owed) try s.b.appendSlice(s.gpa, "\x1b[0m");
                    try s.b.append(s.gpa, '\n');
                    s.owed = s.style.items.len > 0;
                    i += 1;
                },
                '\t' => {
                    try s.pay();
                    try s.b.appendSlice(s.gpa, "    ");
                    i += 1;
                },
                0...8, 0x0b...0x1a, 0x1c...0x1f, 0x7f => i += 1,
                else => {
                    while (i < t.len and t[i] >= 0x20 and t[i] != 0x7f) i += 1;
                    try s.pay();
                    try s.b.appendSlice(s.gpa, t[j..i]);
                },
            }
        }
        try s.wrap(from);
        if (s.b.items.len > s.max) try s.shorten();
    }

    /// The colours that go on over the end of a line.
    fn pay(s: *Screen) !void {
        if (s.owed) try s.b.appendSlice(s.gpa, s.style.items);
        s.owed = false;
    }

    fn tint(s: *Screen, e: []const u8) !void {
        const p = e[2 .. e.len - 1];
        const off = p.len == 0 or std.mem.eql(u8, p, "0");
        if (off or std.mem.startsWith(u8, p, "0;")) s.style.clearRetainingCapacity();
        if (!off) try s.style.appendSlice(s.gpa, e);
        if (s.style.items.len == 0) s.owed = false;
    }

    /// The rows of all lines from the offset `from` on.
    fn wrap(s: *Screen, from: usize) !void {
        const b = s.b.items;
        while (s.rows.items.len > 0 and s.rows.items[s.rows.items.len - 1].line >= from) s.rows.items.len -= 1;
        var line = from;
        while (line < b.len) {
            const end = std.mem.indexOfScalarPos(u8, b, line, '\n') orelse b.len;
            var start = line;
            var i = line;
            var w: usize = 0;
            while (i < end) {
                if (b[i] == 0x1b) {
                    i += seq(b[i..end]);
                    continue;
                }
                const j = @min(text.next(b, i), end);
                const c = text.seqWidth(b[i..j]);
                if (w + c > s.width and i > start) {
                    try s.rows.append(s.gpa, .{ .line = @intCast(line), .from = @intCast(start), .to = @intCast(i) });
                    start = i;
                    w = 0;
                }
                w += c;
                i = j;
            }
            try s.rows.append(s.gpa, .{ .line = @intCast(line), .from = @intCast(start), .to = @intCast(end) });
            line = end + 1;
        }
    }

    /// Too long: the oldest quarter goes.
    fn shorten(s: *Screen) !void {
        const cut = (std.mem.indexOfScalarPos(u8, s.b.items, s.b.items.len - s.max / 4 * 3, '\n') orelse return) + 1;
        const n = for (s.rows.items, 0..) |r, i| {
            if (r.line >= cut) break i;
        } else s.rows.items.len;
        s.b.replaceRangeAssumeCapacity(0, cut, "");
        s.rows.replaceRangeAssumeCapacity(0, n, &.{});
        for (s.rows.items) |*r| r.* = .{ .line = r.line - @as(u32, @intCast(cut)), .from = r.from - @as(u32, @intCast(cut)), .to = r.to - @as(u32, @intCast(cut)) };
        if (s.top) |t| s.top = t -| n;
        s.mark = null;
        s.at -= @intCast(n);
    }

    /// Another width; the rows shown stay about where they are.
    pub fn resize(s: *Screen, width: usize) !void {
        const keep: ?u32 = if (s.top) |t| (if (t < s.rows.items.len) s.rows.items[t].from else null) else null;
        s.width = @max(width, 2);
        try s.wrap(0);
        s.top = if (keep) |k| for (s.rows.items, 0..) |r, i| {
            if (r.to >= k) break i;
        } else null else null;
        s.mark = null;
        s.forget();
    }

    /// The window was cleared: everything is written again.
    pub fn forget(s: *Screen) void {
        s.drawn.clearRetainingCapacity();
    }

    /// Rows, with the empty one where the next line will go.
    fn total(s: *const Screen) usize {
        return s.rows.items.len + @intFromBool(s.b.items.len == 0 or s.b.items[s.b.items.len - 1] == '\n');
    }

    pub fn scroll(s: *Screen, by: isize, h: usize) void {
        const end = s.total() -| h;
        const to = @as(isize, @intCast(@min(s.top orelse end, end))) + by;
        s.top = if (to >= end) null else @intCast(@max(to, 0));
    }

    /// Rows under the window, when it does not show the newest.
    pub fn below(s: *const Screen, h: usize) usize {
        return if (s.top) |t| s.total() -| (t + h) else 0;
    }

    /// Write the rows of a window of `h`, those that changed.
    pub fn draw(s: *Screen, o: *std.ArrayList(u8), h: usize) !void {
        const n = s.total();
        const end = n -| h;
        const at = @as(isize, @intCast(@min(s.top orelse end, end))) - @as(isize, @intCast(h -| n));
        const had = s.drawn.items.len;
        const all = @max(had, h);
        // the terminal moves what only moves
        const by = at - s.at;
        if (had > 0) {
            try s.drawn.appendNTimes(s.gpa, 0, all - had);
            const k: usize = @intCast(@abs(by));
            if (k > 0 and k < all) {
                try o.print(s.gpa, "\x1b[1;{d}r\x1b[0m\x1b[{d}{s}\x1b[r", .{ all, k, if (by > 0) "S" else "T" });
                const d = s.drawn.items;
                if (by > 0) {
                    std.mem.copyForwards(u64, d[0 .. all - k], d[k..]);
                    @memset(d[all - k ..], 0);
                } else {
                    std.mem.copyBackwards(u64, d[k..], d[0 .. all - k]);
                    @memset(d[0..k], 0);
                }
            } else if (k > 0) @memset(s.drawn.items, 0);
            s.drawn.items.len = h;
        } else try s.drawn.appendNTimes(s.gpa, 0, h);
        s.at = at;
        for (s.drawn.items, 0..) |*was, y| {
            const i = at + @as(isize, @intCast(y));
            s.tmp.clearRetainingCapacity();
            if (i >= 0 and i < s.rows.items.len) try s.put(@intCast(i));
            const is = std.hash.Wyhash.hash(1, s.tmp.items) | 1; // (0: nothing is known)
            if (was.* == is) continue;
            was.* = is;
            try o.print(s.gpa, "\x1b[{d};1H\x1b[0m\x1b[K{s}\x1b[0m", .{ y + 1, s.tmp.items });
        }
    }

    /// Row `i` into `tmp`, with the colours its line has there and what is marked.
    fn put(s: *Screen, i: usize) !void {
        const r = s.rows.items[i];
        const b = s.b.items;
        var k: usize = r.line;
        while (k < r.from) {
            const n = if (b[k] == 0x1b) seq(b[k..]) else 1;
            if (b[k] == 0x1b and b[k + n - 1] == 'm') try s.tmp.appendSlice(s.gpa, b[k..][0..n]);
            k += n;
        }
        const m = s.marked(i) orelse return s.tmp.appendSlice(s.gpa, b[r.from..r.to]);
        var col: usize = 0;
        var on = false;
        while (k < r.to) {
            const want = col >= m[0] and col < m[1];
            if (want != on) try s.tmp.appendSlice(s.gpa, if (want) "\x1b[7m" else "\x1b[27m");
            on = want;
            const j = k + if (b[k] == 0x1b) seq(b[k..r.to]) else text.next(b, k) - k;
            try s.tmp.appendSlice(s.gpa, b[k..j]);
            if (b[k] != 0x1b) col += text.seqWidth(b[k..j]) else if (on) try s.tmp.appendSlice(s.gpa, "\x1b[7m");
            k = j;
        }
    }

    // ---- the mouse ----

    /// What stands at a place of the window (`y` from 0).
    pub fn spot(s: *const Screen, y: isize, col: usize) Spot {
        const i = s.at + y;
        if (i < 0 or s.rows.items.len == 0) return .{ .row = 0, .col = 0 };
        if (i >= s.rows.items.len) return .{ .row = s.rows.items.len - 1, .col = s.width };
        return .{ .row = @intCast(i), .col = col };
    }

    /// Mark the word (or, `line`, all of the line) at a spot.
    pub fn grow(s: *Screen, p: Spot, line: bool) void {
        if (p.row >= s.rows.items.len) return;
        const all = s.rows.items;
        if (line) {
            var a = p.row;
            var z = p.row;
            while (a > 0 and all[a - 1].line == all[p.row].line) a -= 1;
            while (z + 1 < all.len and all[z + 1].line == all[p.row].line) z += 1;
            s.mark = .{ .{ .row = a, .col = 0 }, .{ .row = z, .col = s.width } };
            return;
        }
        const b = s.b.items[0..all[p.row].to];
        var k: usize = all[p.row].from;
        var col: usize = 0;
        var from: usize = 0;
        while (k < b.len) {
            if (b[k] == 0x1b) {
                k += seq(b[k..]);
                continue;
            }
            const j = text.next(b, k);
            if (std.mem.indexOfScalar(u8, " \t()[]{}<>\"'`,;", b[k]) != null) {
                if (col > p.col) break;
                from = col + 1;
            }
            col += text.seqWidth(b[k..j]);
            k = j;
        }
        s.mark = if (from > p.col) null else .{ .{ .row = p.row, .col = from }, .{ .row = p.row, .col = col } };
    }

    /// The columns of row `i` that are marked.
    fn marked(s: *const Screen, i: usize) ?[2]usize {
        const m = s.mark orelse return null;
        const back = m[1].row < m[0].row or (m[1].row == m[0].row and m[1].col < m[0].col);
        const a, const z = if (back) .{ m[1], m[0] } else .{ m[0], m[1] };
        if (i < a.row or i > z.row) return null;
        return .{ if (i == a.row) a.col else 0, if (i == z.row) z.col else std.math.maxInt(usize) };
    }

    /// The marked text as it was written: no colours, no margin, a line that was cut at the
    /// window's side in one piece again.
    pub fn taken(s: *const Screen, a: Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (s.rows.items, 0..) |r, i| {
            const m = s.marked(i) orelse continue;
            const b = s.b.items[0..r.to];
            var k: usize = r.from;
            var col: usize = 0;
            while (k < b.len) {
                const j = k + if (b[k] == 0x1b) seq(b[k..]) else text.next(b, k) - k;
                if (b[k] != 0x1b) {
                    const margin = r.from == r.line and col < 2 and b[k] == ' ';
                    if (col >= m[0] and col < m[1] and !margin) try out.appendSlice(a, b[k..j]);
                    col += text.seqWidth(b[k..j]);
                }
                k = j;
            }
            const more = i + 1 < s.rows.items.len and s.rows.items[i + 1].line == r.line;
            if (more or s.marked(i + 1) == null) continue;
            out.items.len = std.mem.trimEnd(u8, out.items, " ").len;
            try out.append(a, '\n');
        }
        return std.mem.trimEnd(u8, out.items, " \n");
    }
};

/// How long the escape sequence at the start of `s` is.
fn seq(s: []const u8) usize {
    if (s.len < 2) return s.len;
    if (s[1] == '[') {
        for (s[2..], 3..) |c, n| if (c >= 0x40 and c <= 0x7e) return n;
        return s.len;
    }
    if (s[1] == ']' or s[1] == '_') {
        for (s[2..], 2..) |c, i| {
            if (c == 7) return i + 1;
            if (c == 0x1b and i + 1 < s.len and s[i + 1] == '\\') return i + 2;
        }
        return s.len;
    }
    return 2;
}

/// A terminal's window as the sequences leave it, for the tests: `h` rows of plain text.
const Fake = struct {
    a: Allocator,
    rows: [12][]const u8 = @splat(""),

    fn feed(f: *Fake, o: []const u8) !void {
        var y: usize = 0;
        var low: usize = f.rows.len;
        var i: usize = 0;
        while (i < o.len) {
            if (o[i] == 0x1b) {
                const n = seq(o[i..]);
                const p = o[i + 2 .. i + n - 1];
                switch (o[i + n - 1]) {
                    'H' => y = try std.fmt.parseInt(usize, p[0..std.mem.indexOfScalar(u8, p, ';').?], 10) - 1,
                    'r' => low = if (p.len == 0) f.rows.len else try std.fmt.parseInt(usize, p[2..], 10),
                    'K' => f.rows[y] = "",
                    'S', 'T' => |c| for (0..try std.fmt.parseInt(usize, p, 10)) |_| if (c == 'S') {
                        std.mem.copyForwards([]const u8, f.rows[0 .. low - 1], f.rows[1..low]);
                        f.rows[low - 1] = "";
                    } else {
                        std.mem.copyBackwards([]const u8, f.rows[1..low], f.rows[0 .. low - 1]);
                        f.rows[0] = "";
                    },
                    else => {},
                }
                i += n;
                continue;
            }
            const j = std.mem.indexOfScalarPos(u8, o, i, 0x1b) orelse o.len;
            f.rows[y] = try std.mem.concat(f.a, u8, &.{ f.rows[y], o[i..j] });
            i = j;
        }
    }
};

test "screen: what is written, scrolled and resized shows as it would in the terminal" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 10 };
    defer s.deinit();
    var f: Fake = .{ .a = a };
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(std.testing.allocator);
    var past: std.ArrayList(u8) = .empty;
    const T = struct {
        fn see(x: *Screen, y: *Fake, w: *std.ArrayList(u8), h: usize, want: []const u8) !void {
            w.clearRetainingCapacity();
            try x.draw(w, h);
            try y.feed(w.items);
            try std.testing.expectEqualStrings(want, try std.mem.join(y.a, "|", y.rows[0..h]));
            const n = w.items.len;
            try x.draw(w, h); // nothing changed: nothing is written
            try std.testing.expectEqual(n, w.items.len);
        }
    };
    try s.add("one\ntwo\n", &past);
    try T.see(&s, &f, &o, 5, "||one|two|");
    try s.add("three", &past);
    try T.see(&s, &f, &o, 5, "||one|two|three");
    try s.add(" four five\n", &past);
    try T.see(&s, &f, &o, 5, "one|two|three four| five|");
    try s.add("\x1b[31mred\nstill\x1b[0m\nend\n", &past);
    try T.see(&s, &f, &o, 5, " five|red|still|end|");
    try T.see(&s, &f, &o, 3, "still|end|"); // the box under it grew
    try T.see(&s, &f, &o, 6, "three four| five|red|still|end|");
    s.scroll(-2, 4);
    try T.see(&s, &f, &o, 4, "three four| five|red|still");
    try std.testing.expectEqual(@as(usize, 2), s.below(4));
    try s.add("new\n", &past); // it stays where it is
    try T.see(&s, &f, &o, 4, "three four| five|red|still");
    s.scroll(-99, 4);
    try T.see(&s, &f, &o, 4, "one|two|three four| five");
    s.scroll(99, 4);
    try T.see(&s, &f, &o, 4, "still|end|new|");
    try s.resize(5);
    f.rows = @splat("");
    try T.see(&s, &f, &o, 9, "two|three| four| five|red|still|end|new|");
    try std.testing.expectEqual(@as(usize, 0), past.items.len);
    // a colour that goes on is in the next line too
    try std.testing.expect(std.mem.indexOf(u8, s.b.items, "\x1b[31mred\x1b[0m\n\x1b[31mstill") != null);
}

test "screen: marked text comes back as it was written" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 12 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    defer past.deinit(std.testing.allocator);
    try s.add("  see \x1b[1msrc/a.zig\x1b[0m now\n    in\x1b]52;c;QQ==\x07dent\n\n  end\n", &past);
    try std.testing.expectEqualStrings("\x1b]52;c;QQ==\x07", past.items);
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(std.testing.allocator);
    try s.draw(&o, 6);
    s.mark = .{ s.spot(0, 0), s.spot(4, 5) };
    try std.testing.expectEqualStrings("see src/a.zig now\n  indent\n\nend", try s.taken(ar.allocator()));
    o.clearRetainingCapacity();
    try s.draw(&o, 6);
    try std.testing.expect(std.mem.indexOf(u8, o.items, "\x1b[7m") != null);
    s.mark = .{ s.spot(0, 8), s.spot(0, 6) }; // from right to left
    try std.testing.expectEqualStrings("sr", try s.taken(ar.allocator()));
    s.grow(s.spot(2, 5), false);
    try std.testing.expectEqualStrings("indent", try s.taken(ar.allocator()));
    s.grow(s.spot(1, 1), true);
    try std.testing.expectEqualStrings("see src/a.zig now", try s.taken(ar.allocator()));
}

test "screen: a long chat keeps its newest part, and the rows shown stay" {
    var s: Screen = .{ .gpa = std.testing.allocator, .width = 40, .max = 4000 };
    defer s.deinit();
    var past: std.ArrayList(u8) = .empty;
    var b: [40]u8 = undefined;
    for (0..1000) |i| {
        try s.add(try std.fmt.bufPrint(&b, "line {d}\n", .{i}), &past);
        if (i == 900) s.scroll(-3, 10);
        try std.testing.expect(s.b.items.len <= 4000);
    }
    const r = s.rows.items[s.rows.items.len - 1];
    try std.testing.expectEqualStrings("line 999", s.b.items[r.from..r.to]);
    const t = s.rows.items[s.top.?];
    try std.testing.expectEqualStrings("line 889", s.b.items[t.from..t.to]);
}
