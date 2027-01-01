//! Where the screen stands, and its rows drawn.
pub const std = @import("std");
const text = @import("../text.zig");
const cells = @import("../cells.zig");
const theme = @import("../theme.zig");
const screen = @import("../screen.zig");
pub const Allocator = screen.Allocator;
const cap = screen.cap;
const edge = screen.edge;
const Block = screen.Block;
const Row = screen.Row;
const Flow = screen.Flow;
const Spot = screen.Spot;
const Shown = screen.Shown;
const Screen = screen.Screen;
const filled = Screen.filled;
pub const seq = screen.seq;

/// Rows, with an empty one behind them, also while the last line is still being written: what
/// stands under the text does not move when that ends.
pub fn total(s: *const Screen) usize {
    return s.up() + 1;
}

/// The rows of which something shows.
pub fn up(s: *const Screen) usize {
    var n = s.rows.items.len;
    if (s.lit) |l| while (n > 0 and s.rows.items[n - 1].from >= l) {
        n -= 1;
    };
    return n;
}

/// Letters that do not show yet.
pub fn dark(s: *const Screen) usize {
    var n: usize = 0;
    var i = s.lit orelse return 0;
    const b = s.b.items;
    while (i < b.len) i = if (b[i] == 0x1b) i + seq(b[i..]) else blk: {
        n += @intFromBool(b[i] != '\n');
        break :blk text.next(b, i);
    };
    return n;
}

/// `n` letters more, with what stands behind them and is none.
pub fn light(s: *Screen, n: usize) void {
    var i = s.lit orelse return;
    var k = n;
    const b = s.b.items;
    while (i < b.len) {
        const none = b[i] == 0x1b or b[i] == '\n';
        if (!none and k == 0) break;
        k -= @intFromBool(!none);
        i = if (b[i] == 0x1b) i + seq(b[i..]) else text.next(b, i);
    }
    s.lit = if (i < b.len) i else null;
}

/// The first row of a window of `h` rows that shows the newest.
pub fn topmost(s: *const Screen, h: usize) usize {
    const n = s.total();
    return @max(@min(@max(s.base, s.floor), n - 1), n -| h);
}

pub fn scroll(s: *Screen, by: isize, h: usize) void {
    const end = s.total() -| h;
    const to = @as(isize, @intCast(@min(s.top orelse s.topmost(h), end))) + by;
    s.top = if (to >= end) null else @intCast(@max(to, 0));
}

/// Rows under the window, when it does not show the newest.
pub fn below(s: *const Screen, h: usize) usize {
    return if (s.top) |t| s.total() -| (t + h) else 0;
}

/// Write a window of `h` rows, what changed in it.
pub fn draw(s: *Screen, o: *std.ArrayList(u8), pen: *cells.Pen, h: usize) !void {
    const n = s.total();
    const end = n -| h;
    if (s.top) |t| if (t >= end) {
        s.top = null; // (the box took fewer rows: the newest shows, and what comes is followed)
    };
    // (few rows stand at the top of the window, or, `low`, right above the box)
    const at = if (s.low) @as(isize, @intCast(@min(s.top orelse end, end))) - @as(isize, @intCast(h -| n)) else @as(isize, @intCast(s.top orelse s.topmost(h)));
    if (s.top == null) s.more = false;
    const head = s.asked();
    const over = [2]bool{ head != null, s.top != null and s.foot_n > 0 };
    const all = @max(s.high, h);
    while (s.drawn.items.len < all) try s.drawn.append(s.gpa, .{});
    const d = s.drawn.items;
    for (d[s.high..]) |*x| x.known = false; // (the box stood there)
    // the terminal moves what only moves
    const by = at - s.at;
    const k: usize = @intCast(@abs(by));
    // (but those two, which stay)
    const a: usize = @intFromBool(over[0] and s.over[0]);
    const z = all - @as(usize, @intFromBool(over[1] and s.over[1] and s.high == h));
    if (s.high > 0 and k > 0 and a + k < z) {
        try pen.off(s.gpa, o);
        try o.print(s.gpa, "\x1b[{d};{d}r\x1b[{d}{s}\x1b[r", .{ a + 1, z, k, if (by > 0) "S" else "T" });
        pen.at = null;
        std.mem.rotate(Shown, d[a..z], if (by > 0) k else z - a - k);
        for (if (by > 0) d[z - k .. z] else d[a..][0..k]) |*x| {
            x.known = true;
            x.s.clearRetainingCapacity();
        }
    }
    s.high = h;
    s.at = at;
    s.over = over;
    const shown = s.up();
    for (d[0..h], 0..) |*x, y| {
        const i = at + @as(isize, @intCast(y));
        s.tmp.clearRetainingCapacity();
        if (y == 0 and over[0]) try s.putAsked(head.?) else if (y + 1 == h and over[1]) {
            try s.tmp.appendSlice(s.gpa, s.foot[0..s.foot_n]);
        } else if (i >= 0 and i < shown) try s.put(@intCast(i));
        if (s.lay) |l| if (l.y == y) try s.laid(l);
        if (x.known and std.mem.eql(u8, x.s.items, s.tmp.items)) continue;
        try pen.row(s.gpa, o, y + 1, if (x.known) x.s.items else null, s.tmp.items, s.width);
        std.mem.swap(std.ArrayList(u8), &x.s, &s.tmp);
        x.known = true;
    }
}

/// The row where the message begins that the window's first row belongs to, when that has gone out
/// of the window; null: nothing is scrolled up, or it stands there.
pub fn asked(s: *const Screen) ?usize {
    var i = s.top orelse return null;
    if (i >= s.rows.items.len) return null;
    const from = i;
    while (true) : (i -= 1) {
        const r = s.rows.items[i];
        if (r.from == r.line and s.sent(r)) return if (i == from) null else i;
        if (i == 0) return null;
    }
}

/// Whether a message of the user's begins there: its mark stands in the margin, and alone has its
/// colour (a command is all of one).
pub fn sent(s: *const Screen, r: Row) bool {
    const t = s.b.items[r.from..r.to];
    var i: usize = 0;
    while (i < t.len and t[i] == 0x1b) i += seq(t[i..]);
    return std.mem.startsWith(u8, t[i..], theme.pick ++ "\x1b");
}

/// The message that begins in row `i`, as one dim row.
pub fn putAsked(s: *Screen, i: usize) !void {
    const b = s.b.items;
    const line = s.rows.items[i].line;
    const end = std.mem.indexOfScalarPos(u8, b, line, '\n') orelse b.len;
    const most = edge(s.width) -| 1;
    try s.tmp.appendSlice(s.gpa, theme.dim);
    var w: usize = 0;
    var k: usize = line;
    while (k < end) {
        const j = k + if (b[k] == 0x1b) seq(b[k..end]) else text.next(b, k) - k;
        if (b[k] != 0x1b) {
            w += text.seqWidth(b[k..j]);
            if (w > most) {
                try s.tmp.appendSlice(s.gpa, "…");
                break;
            }
            try s.tmp.appendSlice(s.gpa, b[k..j]);
        }
        k = j;
    }
    try s.tmp.appendSlice(s.gpa, theme.reset);
}

/// Row `i` into `tmp`, with the colours its line has there and what is marked.
pub fn put(s: *Screen, i: usize) !void {
    const r = s.rows.items[i];
    const b = s.b.items;
    const to = @min(r.to, s.lit orelse r.to);
    const f = Flow.of(b[r.line..r.to]);
    const m = s.marked(i) orelse .{ 0, 0 };
    const lead = if (r.from == r.line) 0 else s.hangs(f);
    var k: usize = r.line;
    var col: usize = 0;
    while (k < r.from) { // what stands before each row of the line: its bar and its tone
        if (b[k] != 0x1b and col >= lead) { // (the rest is only passed over: it can be megabytes)
            k = std.mem.indexOfScalarPos(u8, b[0..r.from], k, 0x1b) orelse r.from;
            continue;
        }
        const j = k + if (b[k] == 0x1b) seq(b[k..]) else text.next(b, k) - k;
        if (b[k] == 0x1b) try s.pass(b[k..j], col) else if (col < lead) {
            const c = text.seqWidth(b[k..j]);
            if (std.mem.eql(u8, b[k..j], "│") or std.mem.eql(u8, b[k..j], "▌")) try s.tmp.appendSlice(s.gpa, b[k..j]) else try s.tmp.appendNTimes(s.gpa, ' ', @min(c, lead - col));
            col += c;
        }
        k = j;
    }
    col = lead;
    const own = if (r.from == r.line) f.own else 0;
    var on = false;
    const end = if (s.wipe != filled and std.mem.indexOf(u8, b[r.from..r.to], "█") != null) s.wipe else filled;
    while (k < to) {
        if (b[k] != 0x1b and col >= end) break;
        const want = col >= m[0] and col < m[1] and col >= own;
        const j = k + if (b[k] == 0x1b) seq(b[k..to]) else text.next(b, k) - k;
        if (b[k] == 0x1b) {
            try s.pass(b[k..j], col);
            if (on) try s.tmp.appendSlice(s.gpa, theme.invert);
        } else {
            if (want != on) try s.tmp.appendSlice(s.gpa, if (want) theme.invert else theme.invert_off);
            on = want;
            try s.tmp.appendSlice(s.gpa, b[k..j]);
            col += text.seqWidth(b[k..j]);
        }
        k = j;
    }
}

/// A sequence of the text for the terminal. A tone goes to the edge of the window as it is now:
/// one that begins at its left edge to the right one, else to where text ends.
pub fn pass(s: *Screen, e: []const u8, col: usize) !void {
    switch (e[e.len - 1]) {
        'm' => try s.tmp.appendSlice(s.gpa, for (s.old.items) |*t| {
            if (s.th.now(t, e)) |x| break x;
        } else e),
        'X' => try s.tmp.print(s.gpa, "\x1b[{d}X", .{@max(1, (if (col == 0) @min(s.width, cap) else edge(s.width)) -| col)}),
        else => {},
    }
}

/// All of the text with its colours, for a pager.
pub fn everything(s: *const Screen, o: *std.ArrayList(u8)) !void {
    const b = s.b.items;
    var i: usize = 0;
    while (i < b.len) {
        const at = std.mem.indexOfScalarPos(u8, b, i, 0x1b) orelse b.len;
        try o.appendSlice(s.gpa, b[i..at]);
        if (at == b.len) return;
        i = at + seq(b[at..]);
        if (b[i - 1] == 'm') try o.appendSlice(s.gpa, b[at..i]);
    }
}

/// What stands at a place of the window (`y` from 0).
pub fn spot(s: *const Screen, y: isize, col: usize) Spot {
    const i = s.at + y;
    if (i < 0 or s.rows.items.len == 0) return .{ .row = 0, .col = 0 };
    if (i >= s.rows.items.len) return .{ .row = s.rows.items.len - 1, .col = s.width };
    return .{ .row = @intCast(i), .col = col };
}

/// The id of the picture at a spot, from the colour its cells carry (pictures.zig); null: none.
pub fn pictureAt(s: *const Screen, p: Spot) ?u24 {
    if (p.row >= s.rows.items.len) return null;
    const r = s.rows.items[p.row];
    const b = s.b.items;
    var col = s.textAt(r);
    var fg: u24 = 0;
    var k: usize = r.from;
    while (k < r.to) {
        if (b[k] == 0x1b) {
            const e = b[k..][0..seq(b[k..r.to])];
            if (e.len > 2 and e[1] == '[' and e[e.len - 1] == 'm') fg = fgOf(e[2 .. e.len - 1], fg);
            k += e.len;
            continue;
        }
        const j = text.next(b, k);
        if (std.mem.startsWith(u8, b[k..j], "\u{10eeee}")) {
            if (col == p.col) return if (fg > 0) fg else null;
            if (col > p.col) return null;
        }
        col += text.seqWidth(b[k..j]);
        if (col > p.col and !std.mem.startsWith(u8, b[k..j], "\u{10eeee}")) return null;
        k = j;
    }
    return null;
}

/// The 24-bit colour in an SGR (38;2;r;g;b, or 0/39 for none), starting from `was`.
fn fgOf(p: []const u8, was: u24) u24 {
    var fg = was;
    var it = std.mem.splitScalar(u8, p, ';');
    while (it.next()) |t| {
        const n = std.fmt.parseInt(u32, t, 10) catch continue;
        if (n == 0 or n == 39) fg = 0 else if (n == 38) {
            if (!std.mem.eql(u8, it.next() orelse continue, "2")) continue;
            const r = std.fmt.parseInt(u24, it.next() orelse continue, 10) catch continue;
            const g = std.fmt.parseInt(u24, it.next() orelse continue, 10) catch continue;
            const bl = std.fmt.parseInt(u24, it.next() orelse continue, 10) catch continue;
            fg = r << 16 | g << 8 | bl;
        }
    }
    return fg;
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
    const own = if (all[p.row].from == all[p.row].line) Flow.of(b[all[p.row].line..]).own else 0;
    var k: usize = all[p.row].from;
    var col = s.textAt(all[p.row]);
    var from = @max(col, own);
    while (k < b.len) {
        if (b[k] == 0x1b) {
            k += seq(b[k..]);
            continue;
        }
        const j = text.next(b, k);
        if (col >= own and std.mem.indexOfScalar(u8, " \t()[]{}<>\"'`,;", b[k]) != null) {
            if (col > p.col) break;
            from = col + 1;
        }
        col += text.seqWidth(b[k..j]);
        k = j;
    }
    s.mark = if (from > p.col) null else .{ .{ .row = p.row, .col = from }, .{ .row = p.row, .col = col } };
}

/// The columns of row `i` that are marked.
pub fn marked(s: *const Screen, i: usize) ?[2]usize {
    const m = s.mark orelse return null;
    const back = m[1].row < m[0].row or (m[1].row == m[0].row and m[1].col < m[0].col);
    const a, const z = if (back) .{ m[1], m[0] } else .{ m[0], m[1] };
    if (i < a.row or i > z.row) return null;
    return .{ if (i == a.row) a.col else 0, if (i == z.row) z.col else std.math.maxInt(usize) };
}

/// The picture that this row and the next are part of, when both are marked.
pub fn picture(s: *const Screen, i: usize) ?*const Block {
    if (i + 1 >= s.rows.items.len or s.marked(i + 1) == null) return null;
    const r = s.rows.items[i];
    for (s.blocks.items) |*x| {
        if (r.line >= x.at and r.line < x.to and x.id == 0 and std.mem.startsWith(u8, x.src, "```")) return if (s.rows.items[i + 1].line < x.to) x else null;
    }
    return null;
}

/// The marked text as it was written: no colours, nothing of ours, and a line that takes
/// several rows here in one piece.
pub fn taken(s: *const Screen, a: Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const b = s.b.items;
    var past: usize = 0; // a picture whose source was taken
    for (s.rows.items, 0..) |r, i| {
        const m = s.marked(i) orelse continue;
        if (r.line < past) continue;
        if (s.picture(i)) |x| { // more than a row of one: its source, which can be drawn again elsewhere
            try out.appendSlice(a, x.src);
            try out.append(a, '\n');
            past = x.to;
            continue;
        }
        const f = Flow.of(b[r.line..r.to]);
        var k: usize = r.from;
        var col = s.textAt(r);
        while (k < r.to) {
            const j = k + if (b[k] == 0x1b) seq(b[k..r.to]) else text.next(b, k) - k;
            if (b[k] != 0x1b) {
                const ours = r.from == r.line and (col < f.own or (f.own == 0 and col < 2 and b[k] == ' '));
                if (col >= m[0] and col < m[1] and !ours) try out.appendSlice(a, b[k..j]);
                col += text.seqWidth(b[k..j]);
            }
            k = j;
        }
        const more = i + 1 < s.rows.items.len and s.rows.items[i + 1].line == r.line;
        if (s.marked(i + 1) == null) continue;
        if (more) { // the spaces it was wrapped at
            for (b[r.to..s.rows.items[i + 1].from]) |c| if (c == ' ') try out.append(a, c);
            continue;
        }
        out.items.len = std.mem.trimEnd(u8, out.items, " ").len;
        try out.append(a, '\n');
    }
    return std.mem.trimEnd(u8, out.items, " \n");
}
