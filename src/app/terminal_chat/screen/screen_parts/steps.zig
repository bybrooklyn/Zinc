//! Steps that open and fold, and links.
pub const std = @import("std");
const text = @import("../text.zig");
const theme = @import("../theme.zig");
const screen = @import("../screen.zig");
pub const Allocator = screen.Allocator;
const Spot = screen.Spot;
const Screen = screen.Screen;
pub const seq = screen.seq;

pub fn colour(gpa: Allocator, on: *std.ArrayList(u8), e: []const u8) !void {
    if (e[e.len - 1] != 'm') return;
    if (std.mem.eql(u8, e, theme.reset)) on.clearRetainingCapacity() else try on.appendSlice(gpa, e);
}

/// Whether it shows that a click there takes something: a file (they are blue), a link, the first line
/// of a step or the one that says there is more of it.
pub fn takes(s: *const Screen, a: Allocator, p: Spot) bool {
    if (p.row >= s.rows.items.len) return false;
    const r = s.rows.items[p.row];
    const b = s.b.items;
    var col = s.textAt(r);
    if (p.col < col) return false;
    var blue = false;
    var k: usize = r.line;
    while (k < r.to) {
        if (b[k] == 0x1b) {
            const n = seq(b[k..r.to]);
            if (b[k + n - 1] == 'm') blue = std.mem.eql(u8, b[k..][0..n], theme.code) or (blue and !std.mem.eql(u8, b[k..][0..n], theme.reset));
            k += n;
            continue;
        }
        const j = text.next(b, k);
        if (k >= r.from) {
            col += text.seqWidth(b[k..j]);
            if (p.col < col) break;
        }
        k = j;
    } else return false; // (behind its end)
    if (blue) return true;
    const x = s.stepAt(p);
    if (x.id > 0 and (x.more or x.first)) return true;
    const line = b[r.line .. std.mem.indexOfScalarPos(u8, b, r.line, '\n') orelse b.len];
    return std.mem.indexOf(u8, line, "://") != null and (s.linkAt(a, p) catch null) != null;
}

pub fn stepAt(s: *const Screen, p: Spot) struct { id: u32 = 0, more: bool = false, first: bool = false } {
    if (p.row >= s.rows.items.len or p.col >= s.width) return .{};
    const r = s.rows.items[p.row];
    var k_ = s.blocks.items.len;
    while (k_ > 0) { // the innermost
        k_ -= 1;
        const x = s.blocks.items[k_];
        if (x.id > 0 and r.line >= x.at and r.line < x.to) {
            var k: usize = r.line;
            while (k < r.to) k += if (s.b.items[k] == 0x1b) seq(s.b.items[k..]) else if (s.b.items[k] == ' ') 1 else break;
            return .{ .id = x.id, .more = std.mem.startsWith(u8, s.b.items[k..r.to], "…"), .first = r.line == x.at };
        }
    }
    return .{};
}

/// The whole line under a spot, over all its rows and without its colours, and where in it that is.
pub fn under(s: *const Screen, a: Allocator, p: Spot) !?struct { line: []const u8, at: usize } {
    if (p.row >= s.rows.items.len) return null;
    const r = s.rows.items[p.row];
    const b = s.b.items;
    const end = std.mem.indexOfScalarPos(u8, b, r.line, '\n') orelse b.len;
    var line: std.ArrayList(u8) = .empty; // without colours
    var at: ?usize = null;
    var col = s.textAt(r);
    var k: usize = r.line;
    while (k < end) {
        const j = k + if (b[k] == 0x1b) seq(b[k..end]) else text.next(b, k) - k;
        if (b[k] != 0x1b) {
            if (k >= r.from and k < r.to) {
                if (p.col >= col and p.col < col + text.seqWidth(b[k..j])) at = line.items.len;
                col += text.seqWidth(b[k..j]);
            }
            try line.appendSlice(a, b[k..j]);
        }
        k = j;
    }
    return .{ .line = line.items, .at = at orelse return null };
}

/// The web address at a spot, whole also where it goes over several rows; null: there is none.
pub fn linkAt(s: *const Screen, a: Allocator, p: Spot) !?[]const u8 {
    const u = try s.under(a, p) orelse return null;
    const line = u.line;
    const i = u.at;
    const stop = " \t<>\"'`|{}";
    if (std.mem.indexOfScalar(u8, stop, line[i]) != null) return null;
    const from = if (std.mem.lastIndexOfAny(u8, line[0..i], stop)) |x| x + 1 else 0;
    const word = line[from .. std.mem.indexOfAnyPos(u8, line, i, stop) orelse line.len];
    const http = std.mem.indexOf(u8, word, "https://") orelse std.mem.indexOf(u8, word, "http://") orelse return null;
    if (from + http > i) return null; // (what stands before it: "(see")
    var url = word[http..];
    while (url.len > 0) { // the sentence goes on behind it
        const c = url[url.len - 1];
        const open_ = std.mem.count(u8, url, "(") >= std.mem.count(u8, url, ")");
        if (std.mem.indexOfScalar(u8, ".,;:!?", c) == null and !(c == ')' and !open_)) break;
        url.len -= 1;
    }
    return if (url.len > "https://".len) url else null;
}

/// For the key: the last step that a window of `h` rows shows, else the last of all; 0: there is none.
pub fn stepNear(s: *const Screen, h: usize) u32 {
    const all = s.rows.items;
    if (all.len == 0) return 0;
    const a: usize = @intCast(@max(s.at, 0));
    const top = all[@min(a, all.len - 1)].line;
    const end = all[@min(a + h -| 1, all.len - 1)].to;
    var last: u32 = 0;
    var i = s.blocks.items.len;
    while (i > 0) {
        i -= 1;
        const x = s.blocks.items[i];
        if (x.id == 0 or x.to <= x.at) continue;
        const inside = for (s.blocks.items[0..i]) |y| {
            if (y.id > 0 and y.at <= x.at and y.to >= x.to) break true;
        } else false;
        if (inside) continue;
        if (last == 0) last = x.id;
        if (x.at <= end and x.to > top) return x.id;
    }
    return last;
}

pub fn isOpen(s: *const Screen, id: u32) bool {
    return if (s.step(id)) |i| s.blocks.items[i].open else false;
}

/// Step `id` opens where it stands: `more` comes under its rows, or (`anew`) instead of them.
/// False: that is all there is.
pub fn open(s: *Screen, id: u32, more: []const u8, anew: bool) !bool {
    const i = s.step(id) orelse return false;
    const x = &s.blocks.items[i];
    if (x.open) return false;
    var t: Screen = .{ .gpa = s.gpa, .width = s.width }; // (as text that is written comes in)
    defer t.deinit();
    var past: std.ArrayList(u8) = .empty;
    defer past.deinit(s.gpa);
    if (!anew) try t.b.appendSlice(s.gpa, s.b.items[x.at..x.to]);
    const from = t.b.items.len;
    if (from > 0) try t.wrap(0);
    try t.add(more, &past);
    if (t.b.items.len == from or (anew and try s.alike(s.b.items[x.at..x.to], t.b.items))) return false;
    const old = try s.gpa.dupe(u8, s.b.items[x.at..x.to]);
    errdefer s.gpa.free(old);
    try s.blocks.ensureUnusedCapacity(s.gpa, t.blocks.items.len);
    try s.inPlace(i, t.b.items);
    const y = &s.blocks.items[i];
    y.src = old;
    y.open = true;
    for (t.blocks.items, 1..) |z, n| { // the steps in it, each to be opened by itself
        var c = z;
        c.at += y.at;
        c.to += y.at;
        s.blocks.insertAssumeCapacity(i + n, c);
    }
    t.blocks.items.len = 0;
    return true;
}

pub fn fold(s: *Screen, id: u32) !void {
    const i = s.step(id) orelse return;
    const x = &s.blocks.items[i];
    if (!x.open) return;
    const src = x.src;
    defer s.gpa.free(src);
    x.src = &.{};
    x.open = false;
    try s.inPlace(i, src);
}

/// The rows over it stay where they are.
pub fn inPlace(s: *Screen, i: usize, new: []const u8) !void {
    const n = s.rows.items.len;
    var keep: ?u32 = if (n == 0) null else s.rows.items[@min(n - 1, @as(usize, @intCast(@max(s.at, 0))))].from;
    const from = s.blocks.items[i].at;
    try s.swap(i, new, &keep);
    try s.wrap(from);
    s.mark = null;
    const top = for (s.rows.items, 0..) |r, k| {
        if (r.to >= keep orelse 0) break k;
    } else 0;
    s.base = @min(s.base, top);
    s.top = if (top >= s.total() -| s.high) null else top;
}

/// The same words, whatever their colours and rows.
pub fn alike(s: *Screen, a: []const u8, b: []const u8) !bool {
    var two: [2]std.ArrayList(u8) = @splat(.empty);
    defer for (&two) |*l| l.deinit(s.gpa);
    for ([_][]const u8{ a, b }, &two) |t, *l| {
        var k: usize = 0;
        while (k < t.len) {
            const j = k + if (t[k] == 0x1b) seq(t[k..]) else 1;
            if (t[k] > ' ') if (t[k] != 0x1b) try l.append(s.gpa, t[k]);
            k = j;
        }
    }
    return std.mem.eql(u8, two[0].items, two[1].items);
}

/// The colours that go on over the end of a line.
pub fn pay(s: *Screen) !void {
    if (s.owed) try s.b.appendSlice(s.gpa, s.style.items);
    s.owed = false;
}
