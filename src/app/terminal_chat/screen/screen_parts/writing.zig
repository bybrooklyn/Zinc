//! What is written onto the screen, and its lines at a width.
pub const std = @import("std");
const text = @import("../text.zig");
const theme = @import("../theme.zig");
pub const Renderer = @import("../render.zig").Renderer;
const screen = @import("../screen.zig");
const edge = screen.edge;
const Row = screen.Row;
const Flow = screen.Flow;
const Lay = screen.Lay;
const Screen = screen.Screen;
pub const seq = screen.seq;
pub const block = Screen.block;
pub const flowing = Screen.flowing;
pub const colour = Screen.colour;

/// More text, whole characters and sequences. What is for the terminal itself (a picture's
/// data, the clipboard) goes into `past`.
pub fn add(s: *Screen, t: []const u8, past: *std.ArrayList(u8)) !void {
    const open_ = if (s.b.items.len > 0 and s.b.items[s.b.items.len - 1] != '\n') s.rows.getLastOrNull() else null;
    const line = if (open_) |r| r.line else s.b.items.len;
    s.from = line;
    const old = s.lit orelse s.b.items.len;
    const cuts = s.cuts;
    s.lit = null;
    defer if (std.mem.endsWith(u8, t, flowing) and s.top == null and cuts == s.cuts and old < s.b.items.len) {
        s.lit = old;
    };
    var i: usize = 0;
    while (i < t.len) {
        const j = i;
        switch (t[i]) {
            0x1b => {
                i += seq(t[i..]);
                const e = t[j..i];
                if (e.len < 3) continue;
                if (std.mem.startsWith(u8, e, block)) {
                    try s.noted(e[block.len .. e.len - 1]);
                    continue;
                }
                if (e[1] == ']' or e[1] == '_') try past.appendSlice(s.gpa, e);
                if (e[1] != '[') continue;
                if (e[e.len - 1] == 'z') try s.b.appendSlice(s.gpa, e);
                if (e[e.len - 1] != 'm' and e[e.len - 1] != 'X') continue;
                if (e[e.len - 1] == 'X') try s.pay() else try s.tint(e);
                if (!s.owed) try s.b.appendSlice(s.gpa, e);
            },
            '\n' => {
                if (s.style.items.len > 0 and !s.owed) try s.b.appendSlice(s.gpa, theme.reset);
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
    const n = s.rows.items.len;
    if (open_ != null and s.from == line) try s.wrapOn(open_.?) else try s.wrap(s.from);
    if (s.top != null and s.rows.items.len > n) s.more = true;
    if (s.b.items.len > s.max + s.held) try s.shorten();
}

pub fn noted(s: *Screen, t: []const u8) !void {
    if (t.len == 0) {
        if (s.anew) |x| return s.renew(x.id, x.at);
        var i = s.blocks.items.len;
        while (i > 0) { // (the innermost that is not closed)
            i -= 1;
            if (s.blocks.items[i].to == 0) {
                s.blocks.items[i].to = s.b.items.len;
                break;
            }
        }
        return;
    }
    if (std.mem.eql(u8, t, "f")) return;
    if (std.mem.eql(u8, t, "w")) {
        s.wipe = 0;
        return;
    }
    if (std.mem.startsWith(u8, t, "u;")) {
        s.anew = .{ .id = std.fmt.parseInt(u32, t[2..], 10) catch 0, .at = s.b.items.len };
        return;
    }
    if (std.mem.startsWith(u8, t, "s;")) return s.blocks.append(s.gpa, .{ .at = s.b.items.len, .id = std.fmt.parseInt(u32, t[2..], 10) catch 0 });
    const semi = std.mem.indexOfScalarPos(u8, t, 1, ';') orelse return;
    const src = try s.gpa.dupe(u8, t[semi + 1 ..]);
    errdefer s.gpa.free(src);
    try s.blocks.append(s.gpa, .{ .at = s.b.items.len, .margin = std.fmt.parseInt(usize, t[1..semi], 10) catch 0, .src = src });
}

/// What was written since `at` stands where step `id` did (one that is open keeps its rows).
pub fn renew(s: *Screen, id: u32, at: usize) !void {
    s.anew = null;
    const new = try s.gpa.dupe(u8, s.b.items[at..]);
    defer s.gpa.free(new);
    s.b.items.len = at;
    s.from = @min(s.from, at); // (it may have come in several parts)
    const i = s.step(id) orelse return;
    const x = &s.blocks.items[i];
    if (x.open and new.len > 0) {
        const src = try s.gpa.dupe(u8, new);
        s.gpa.free(x.src);
        x.src = src;
        return;
    }
    s.from = @min(s.from, x.at);
    var none: ?u32 = null;
    try s.swap(i, new, &none);
    if (new.len == 0) {
        s.gpa.free(s.blocks.items[i].src);
        _ = s.blocks.orderedRemove(i);
    }
}

/// The blocks as they are in a window of this width. `keep`: a place in the text, moved along.
pub fn redraw(s: *Screen, keep: *?u32) !void {
    var i = s.blocks.items.len;
    while (i > 0) {
        i -= 1;
        const x = &s.blocks.items[i];
        if (x.to <= x.at or x.id > 0) continue; // (its end is still to come; a step wraps as text does)
        var out: std.Io.Writer.Allocating = .init(s.gpa);
        defer out.deinit();
        var r: Renderer = .{ .out = &out.writer, .width = edge(s.width), .margin = x.margin, .flows = true, .redrawn = true, .gpa = s.gpa, .th = s.th };
        r.feed(x.src) catch continue;
        r.finish() catch continue;
        try s.swap(i, out.written(), keep);
    }
}

/// Other text for a block. What stands behind it moves, `keep` too.
pub fn swap(s: *Screen, i: usize, new: []const u8, keep: *?u32) !void {
    const x = &s.blocks.items[i];
    const was = x.to;
    s.lit = null;
    s.cuts += 1;
    try s.b.replaceRange(s.gpa, x.at, was - x.at, new);
    x.to = x.at + new.len;
    while (i + 1 < s.blocks.items.len and s.blocks.items[i + 1].at < was) s.gpa.free(s.blocks.orderedRemove(i + 1).src); // (what stood in it)
    const moved = struct {
        fn f(n: usize, from: usize, to: usize) usize {
            return n + to - from;
        }
    }.f;
    for (s.blocks.items, 0..) |*y, k| if (k != i) {
        if (y.at >= was) y.at = moved(y.at, was, x.to);
        if (y.to >= was) y.to = moved(y.to, was, x.to); // (and the one it stands in)
    };
    if (keep.*) |k| keep.* = if (k >= was) @intCast(moved(k, was, x.to)) else @min(k, @as(u32, @intCast(x.at)));
}

pub fn step(s: *const Screen, id: u32) ?usize {
    for (s.blocks.items, 0..) |x, i| if (id > 0 and x.id == id and x.to > x.at) return i;
    return null;
}

/// The step that stands at a spot (0: none), and whether its row says that there is more.
/// `l` over the row in `tmp`. The colours of the text go on behind it.
pub fn laid(s: *Screen, l: Lay) !void {
    const gpa = s.gpa;
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(gpa);
    var on: std.ArrayList(u8) = .empty; // the colours at a place
    defer on.deinit(gpa);
    const t = s.tmp.items;
    var col: usize = 0;
    var k: usize = 0;
    while (k < t.len) { // what stays before it
        if (t[k] == 0x1b) {
            const e = t[k..][0..seq(t[k..])];
            try colour(gpa, &on, e);
            try o.appendSlice(gpa, e);
            k += e.len;
            continue;
        }
        const j = text.next(t, k);
        const w = text.seqWidth(t[k..j]);
        if (col + w > l.x) break;
        try o.appendSlice(gpa, t[k..j]);
        col += w;
        k = j;
    }
    try o.appendSlice(gpa, theme.reset);
    try o.appendNTimes(gpa, ' ', l.x - col);
    try o.print(gpa, "{s}{s}", .{ l.s, theme.reset });
    while (k < t.len and col < l.x + l.w) { // what lies under it
        if (t[k] == 0x1b) {
            const e = t[k..][0..seq(t[k..])];
            try colour(gpa, &on, e);
            if (e[e.len - 1] != 'm') try o.appendSlice(gpa, e);
            k += e.len;
            continue;
        }
        const j = text.next(t, k);
        col += text.seqWidth(t[k..j]);
        k = j;
    }
    try o.appendNTimes(gpa, ' ', col -| (l.x + l.w)); // (half a wide letter)
    try o.appendSlice(gpa, on.items);
    try o.appendSlice(gpa, t[k..]);
    s.tmp.clearRetainingCapacity();
    try s.tmp.appendSlice(gpa, o.items);
}

pub fn tint(s: *Screen, e: []const u8) !void {
    const p = e[2 .. e.len - 1];
    const off = p.len == 0 or std.mem.eql(u8, p, "0");
    if (off or std.mem.startsWith(u8, p, "0;")) s.style.clearRetainingCapacity();
    if (!off) try s.style.appendSlice(s.gpa, e);
    if (s.style.items.len == 0) s.owed = false;
}

/// The rows of all lines from the offset `from` on.
pub fn wrap(s: *Screen, from: usize) !void {
    const b = s.b.items;
    while (s.rows.items.len > 0 and s.rows.items[s.rows.items.len - 1].line >= from) s.rows.items.len -= 1;
    var line = from;
    while (line < b.len) {
        const end = std.mem.indexOfScalarPos(u8, b, line, '\n') orelse b.len;
        try s.wrapLine(line, end);
        line = end + 1;
    }
}

/// The same after the last line grew: the rows before its last one stay. (A line can have
/// megabytes, and it comes word by word.)
pub fn wrapOn(s: *Screen, last: Row) !void {
    s.rows.items.len -= 1;
    const end = std.mem.indexOfScalarPos(u8, s.b.items, last.from, '\n') orelse s.b.items.len;
    try s.wrapFrom(last.line, last.from, end);
    if (end < s.b.items.len) try s.wrap(end + 1);
}

pub fn wrapLine(s: *Screen, line: usize, end: usize) !void {
    return s.wrapFrom(line, line, end);
}

/// The rows of a line from the one that begins at `from`.
pub fn wrapFrom(s: *Screen, line: usize, from: usize, end: usize) !void {
    const b = s.b.items;
    const f = Flow.of(b[line..end]);
    const hang = s.hangs(f);
    const last = if (f.most > 0) @min(f.most, edge(s.width)) else if (f.cut and s.width < 30) s.width else edge(s.width);
    var start = from;
    var i = from;
    var w: usize = if (from == line) 0 else hang;
    var lead = if (from == line) @max(hang, f.own) else hang; // no row ends before this column
    var gap: ?[2]usize = null; // the last spaces in the row: it can end before them, and go on after them
    while (i < end) {
        if (b[i] == 0x1b) {
            i += seq(b[i..end]);
            continue;
        }
        const j = @min(text.next(b, i), end);
        const c = text.seqWidth(b[i..j]);
        const space = b[i] == ' ' and !f.cut;
        if (space and w >= lead) {
            const first = if (gap) |g| (if (g[1] == i) g[0] else i) else i; // (apart: `gap = .{...gap...}` reads what it has begun to write)
            gap = .{ first, j };
        } else if (c == 2 and !f.cut and w > lead) gap = .{ i, i }; // (日本語 has no spaces)
        if (!space and w + c > last and w > lead) {
            const g = gap orelse .{ i, i };
            try s.rows.append(s.gpa, .{ .line = @intCast(line), .from = @intCast(start), .to = @intCast(g[0]) });
            start = g[1];
            lead = hang;
            w = hang + wide(b[start..i]);
            gap = null;
            if (w + c > last and w > lead) continue; // (what was carried over fills this row already)
        }
        w += c;
        i = j;
    }
    // spaces that stand past the edge do not show
    const to = if (w > last) if (gap) |g| (if (g[1] == end) g[0] else end) else end else end;
    try s.rows.append(s.gpa, .{ .line = @intCast(line), .from = @intCast(start), .to = @intCast(to) });
}

pub fn hangs(s: *const Screen, f: Flow) usize {
    return @min(f.hang, s.width / 2);
}

/// Where the text of row `r` begins.
pub fn textAt(s: *const Screen, r: Row) usize {
    return if (r.from == r.line) 0 else s.hangs(.of(s.b.items[r.line..r.to]));
}

pub fn wide(t: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < t.len) {
        const j = if (t[i] == 0x1b) i + seq(t[i..]) else text.next(t, i);
        if (t[i] != 0x1b) w += text.seqWidth(t[i..j]);
        i = j;
    }
    return w;
}

/// Too long: the oldest quarter goes.
pub fn shorten(s: *Screen) !void {
    s.held = 0;
    const cut = (std.mem.indexOfScalarPos(u8, s.b.items, s.b.items.len - s.max / 4 * 3, '\n') orelse {
        s.held = s.b.items.len + s.max / 4 - s.max; // (looked for again when it has grown as much)
        return;
    }) + 1;
    const n = for (s.rows.items, 0..) |r, i| {
        if (r.line >= cut) break i;
    } else s.rows.items.len;
    s.b.replaceRangeAssumeCapacity(0, cut, "");
    var gone: usize = 0;
    for (s.blocks.items) |*x| {
        if (x.at < cut) {
            s.gpa.free(x.src);
            gone += 1;
        } else {
            x.at -= cut;
            x.to -|= cut;
        }
    }
    s.blocks.replaceRangeAssumeCapacity(0, gone, &.{});
    s.rows.replaceRangeAssumeCapacity(0, n, &.{});
    for (s.rows.items) |*r| r.* = .{ .line = r.line - @as(u32, @intCast(cut)), .from = r.from - @as(u32, @intCast(cut)), .to = r.to - @as(u32, @intCast(cut)) };
    if (s.top) |t| s.top = t -| n;
    s.mark = null;
    s.base -|= n;
    s.floor = 0;
    s.lit = null;
    s.cuts += 1;
    s.at -= @intCast(n);
}

/// Another width; the rows shown stay about where they are.
pub fn resize(s: *Screen, width: usize) !void {
    var keep: ?u32 = if (s.top) |t| (if (t < s.rows.items.len) s.rows.items[t].from else null) else null;
    s.width = @max(width, 2);
    try s.redraw(&keep);
    try s.wrap(0);
    s.top = if (keep) |k| for (s.rows.items, 0..) |r, i| {
        if (r.to >= k) break i;
    } else null else null;
    s.base = 0;
    s.floor = 0;
    s.lit = null;
    s.mark = null;
    s.forget();
}
