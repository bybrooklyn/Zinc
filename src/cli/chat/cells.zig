//! A row of the screen as cells, so that only those that changed are written (dock.zig,
//! screen.zig): over ssh each byte travels, and a typed letter should cost one letter, not its
//! row. Nothing is erased before it is written over, so a slow line shows no flicker.
const std = @import("std");
const text = @import("text.zig");
const Allocator = std.mem.Allocator;

/// What stands for dim: our own grey, once the background is known (theme.zig). 0: the terminal's,
/// which many draw too faint to read.
pub var grey: u32 = 0;
/// And what stands for the live colour on a light ground, where a bright yellow is not to be seen.
pub var live: u32 = 0;
/// And for theme.hot; 0: the live colour, where there is no orange.
pub var hot: u32 = 0;

/// The colours and the like that are on. A colour: 0 the terminal's own, else its kind << 24.
pub const Style = struct {
    on: u16 = 0, // bit n: SGR n (1 bold, 2 dim ... 9 struck)
    fg: u32 = 0,
    bg: u32 = 0,
    ul: u32 = 0,

    const plain: u32 = 1 << 24; // the SGR number itself
    const table: u32 = 2 << 24; // ...;5;n
    const full: u32 = 3 << 24; // ...;2;r;g;b

    fn bit(n: u16) u16 {
        return @as(u16, 1) << @intCast(n);
    }

    /// The numbers between "ESC [" and "m". False: one of them is not known here.
    fn apply(s: *Style, p: []const u8) bool {
        var it = std.mem.splitScalar(u8, p, ';');
        while (it.next()) |x| {
            const n = num(x) orelse return false;
            switch (n) {
                0 => s.* = .{},
                1...5, 7...9 => s.on |= bit(n),
                22 => s.on &= ~(bit(1) | bit(2)),
                23...25, 27...29 => s.on &= ~bit(n - 20),
                30...37, 90...97 => s.fg = plain | n,
                40...47, 100...107 => s.bg = plain | n,
                39 => s.fg = 0,
                49 => s.bg = 0,
                59 => s.ul = 0,
                38, 48, 58 => {
                    var c: u32 = switch (num(it.next() orelse return false) orelse return false) {
                        5 => table,
                        2 => full,
                        else => return false,
                    };
                    if (c == full) for ([_]u5{ 16, 8 }) |by| {
                        c |= @as(u32, @min(num(it.next() orelse return false) orelse return false, 255)) << by;
                    };
                    c |= @min(num(it.next() orelse return false) orelse return false, 255);
                    (if (n == 38) &s.fg else if (n == 48) &s.bg else &s.ul).* = c;
                },
                else => return false,
            }
        }
        return true;
    }

    fn num(x: []const u8) ?u16 {
        return if (x.len == 0) 0 else std.fmt.parseInt(u16, x, 10) catch null;
    }

    /// Of a space only this shows.
    fn ofSpace(s: Style) Style {
        const line = bit(4) | bit(9);
        if (s.on & bit(7) != 0) return s;
        return .{ .on = s.on & line, .bg = s.bg, .ul = if (s.on & line != 0) s.ul else 0, .fg = if (s.on & line != 0) s.fg else 0 };
    }

    /// The sequences of `s` without their colours: bold, dim, underlined and the like stay.
    pub fn plainOf(gpa: Allocator, o: *std.ArrayList(u8), s: []const u8) !void {
        var i: usize = 0;
        while (i < s.len) {
            const at = std.mem.indexOfPos(u8, s, i, "\x1b[") orelse s.len;
            try o.appendSlice(gpa, s[i..at]);
            if (at == s.len) return;
            const z = for (s[at + 2 ..], at + 2..) |c, k| {
                if (c >= 0x40 and c <= 0x7e) break k;
            } else return;
            i = z + 1;
            var st: Style = .{};
            if (s[z] == 'm' and st.apply(s[at + 2 .. z])) {
                st = .{ .on = st.on };
                const off = std.mem.startsWith(u8, s[at + 2 .. z], "0") or z == at + 2;
                if (off or st.on != 0) try st.write(gpa, o, if (off) null else Style{});
                if (!off and st.on == 0 and std.mem.startsWith(u8, s[at + 2 .. z], "2")) try o.appendSlice(gpa, s[at .. z + 1]); // (22 to 29: one of them off)
            } else try o.appendSlice(gpa, s[at .. z + 1]);
        }
    }

    /// As it is sent: dim is a colour of ours, and beside another colour nothing.
    fn sent(s: Style) Style {
        var x = s;
        if (s.fg == table | 208) x.fg = if (hot != 0) hot else if (live != 0) live else plain | 93;
        if (live != 0 and s.fg == plain | 93) x.fg = live;
        if (grey == 0 or s.on & bit(2) == 0) return x;
        x.on &= ~bit(2);
        if (x.fg == 0) x.fg = grey;
        return x;
    }

    fn colour(gpa: Allocator, o: *std.ArrayList(u8), c: u32, base: u8) !void {
        const v: [3]u8 = .{ @truncate(c >> 16), @truncate(c >> 8), @truncate(c) };
        if (c == 0) return;
        if (c >= full) return o.print(gpa, ";{d};2;{d};{d};{d}", .{ base, v[0], v[1], v[2] });
        if (c >= table) return o.print(gpa, ";{d};5;{d}", .{ base, v[2] });
        try o.print(gpa, ";{d}", .{v[2]});
    }

    /// From `was` (null: not known) to this one.
    fn write(s: Style, gpa: Allocator, o: *std.ArrayList(u8), was: ?Style) !void {
        if (was) |w| if (std.meta.eql(w, s)) return;
        if (std.meta.eql(s, Style{})) return o.appendSlice(gpa, "\x1b[m");
        var from = was orelse Style{};
        const only = was != null and from.on & ~s.on == 0 and !(from.fg != 0 and s.fg == 0) and !(from.bg != 0 and s.bg == 0) and !(from.ul != 0 and s.ul == 0);
        if (!only) from = .{};
        const at = o.items.len;
        if (!only) try o.appendSlice(gpa, ";0");
        for (1..10) |n| if (s.on & ~from.on & bit(@intCast(n)) != 0) try o.print(gpa, ";{d}", .{n});
        if (s.fg != from.fg) try colour(gpa, o, s.fg, 38);
        if (s.bg != from.bg) try colour(gpa, o, s.bg, 48);
        if (s.ul != from.ul) try colour(gpa, o, s.ul, 58);
        try o.replaceRange(gpa, at, 1, "\x1b[");
        try o.append(gpa, 'm');
    }
};

/// What a row holds in one column: `s[from..to]`, nothing for a blank.
const Cell = struct {
    from: u32 = 0,
    to: u32 = 0,
    style: Style = .{},
    w: u8 = 1, // 0: the second half of the wide one before it
    sure: bool = true, // each terminal gives it this width

    fn of(c: Cell, s: []const u8) []const u8 {
        return if (c.from == c.to) " " else s[c.from..c.to];
    }

    fn blank(c: Cell, s: []const u8) bool {
        return c.w == 1 and std.mem.eql(u8, c.of(s), " ");
    }

    fn look(c: Cell, s: []const u8) Style {
        return if (c.blank(s)) c.style.ofSpace() else c.style;
    }

    fn same(a: Cell, as: []const u8, b: Cell, bs: []const u8) bool {
        if (a.w != b.w) return false;
        return a.w == 0 or (std.mem.eql(u8, a.of(as), b.of(bs)) and std.meta.eql(a.look(as), b.look(bs)));
    }
};

const max = 512; // columns; a wider window gets whole rows

/// Text and colours into cells. False: something else is in it (a picture, a link).
fn read(s: []const u8, out: []Cell) bool {
    @memset(out, .{});
    var st: Style = .{};
    var x: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            if (i + 1 >= s.len or s[i + 1] != '[') return false;
            const z = for (s[i + 2 ..], i + 2..) |c, k| {
                if (c >= 0x40 and c <= 0x7e) break k;
            } else return false;
            const p = s[i + 2 .. z];
            if (s[z] == 'm') {
                if (!st.apply(p)) return false;
            } else if (s[z] == 'X') { // erased: the cursor stays
                const n = @max(1, Style.num(p) orelse return false);
                for (out[@min(x, out.len)..@min(x + n, out.len)]) |*c| c.* = .{ .style = .{ .bg = st.bg } };
            } else return false;
            i = z + 1;
            continue;
        }
        if (s[i] < 0x20 or s[i] == 0x7f) return false;
        const j = text.next(s, i);
        const w = text.seqWidth(s[i..j]);
        if (std.mem.startsWith(u8, s[i..j], "\u{10eeee}")) return false; // a picture's place (pictures.zig)
        if (w == 0) { // onto the one before
            var k = x;
            while (k > 0 and out[k - 1].w == 0) k -= 1;
            if (k == 0 or out[k - 1].to != i) return false;
            out[k - 1].to = @intCast(j);
            out[k - 1].sure = false;
        } else {
            if (x + w > out.len) return false;
            out[x] = .{ .from = @intCast(i), .to = @intCast(j), .style = st, .w = @intCast(w), .sure = sure(s[i..j]) };
            if (w == 2) out[x + 1] = .{ .w = 0 };
            x += w;
        }
        i = j;
    }
    return true;
}

/// Characters every terminal gives the width we give them. Of the others (emoji, marks that
/// join) none is counted on: what comes after one in its row is written with it, at its own column.
fn sure(s: []const u8) bool {
    if (s.len != text.seqLen(s[0])) return false; // with marks, or joined
    const cp = std.unicode.utf8Decode(s) catch return false;
    return switch (cp) {
        0x20...0x7e, 0xa0...0xac, 0xae...0x2ff, 0x370...0x482, 0x48a...0x52f => true,
        0x2010...0x2027, 0x2030...0x205e, 0x2190...0x2193, 0x2500...0x25fc, 0x2800...0x28ff => true,
        0x3001...0x3029, 0x3041...0x3096, 0x30a1...0x30fa, 0x4e00...0x9fff, 0xac00...0xd7a3, 0xff01...0xff5e => true,
        else => false,
    };
}

/// Writes rows, and knows which colours are on at the end of `o`, and where the cursor stands.
pub const Pen = struct {
    style: ?Style = null, // null: not known
    at: ?[2]usize = null, // row and column, from 1; null: not known
    mono: bool = false, // NO_COLOR: bold, dim and the like, and no colours

    /// Row `y` (from 1) from `old` (null: not known what stands there) to `new`.
    pub fn row(p: *Pen, gpa: Allocator, o: *std.ArrayList(u8), y: usize, old: ?[]const u8, new: []const u8, cols: usize) !void {
        var ab: [max]Cell = undefined;
        var bb: [max]Cell = undefined;
        if (cols > max or !read(new, bb[0..cols])) {
            try o.print(gpa, "\x1b[{d};1H\x1b[m\x1b[K{s}\x1b[m", .{ y, new });
            p.* = .{ .style = .{}, .mono = p.mono };
            return;
        }
        if (p.mono) for (bb[0..cols]) |*c| {
            c.style = .{ .on = c.style.on };
        };
        const b = bb[0..cols];
        const a = ab[0..cols];
        const s = old orelse "";
        const known = old != null and read(s, a);
        if (p.mono and known) for (a) |*c| {
            c.style = .{ .on = c.style.on };
        };
        // up to where something stands; from where on no column is sure
        var end = cols;
        while (end > 0 and b[end - 1].blank(new) and std.meta.eql(b[end - 1].look(new), Style{})) end -= 1;
        var firm: usize = cols;
        if (known) {
            for (a, b, 0..) |m, n, i| if (!m.sure or !n.sure) {
                firm = i;
                break;
            };
            const after = for (a[firm..], b[firm..]) |m, n| {
                if (!m.same(s, n, new)) break true;
            } else false;
            if (!after) firm = cols;
        }
        const T = struct {
            fn differs(k: bool, m: []const Cell, ms: []const u8, n: []const Cell, ns: []const u8, f: usize, i: usize) bool {
                return !k or i >= f or !m[i].same(ms, n[i], ns);
            }
        };
        var x: usize = 0;
        var here = false; // the cursor is in this row
        while (x < cols) {
            if (!T.differs(known, a, s, b, new, firm, x)) {
                x += 1;
                continue;
            }
            var to = x + 1; // over a gap that costs no more than a jump
            var k = to;
            while (k < cols and k < to + 6) : (k += 1) if (T.differs(known, a, s, b, new, firm, k)) {
                to = k + 1;
            };
            if (here) try o.print(gpa, "\x1b[{d}G", .{x + 1}) else try o.print(gpa, "\x1b[{d};{d}H", .{ y, x + 1 });
            here = true;
            p.at = if (to < cols) .{ y, @min(to, end) + 1 } else null;
            try p.cells(gpa, o, new, b, x, @min(to, end));
            if (to > end) {
                try p.set(gpa, o, .{});
                try o.appendSlice(gpa, "\x1b[K");
                return;
            }
            x = to;
        }
    }

    fn cells(p: *Pen, gpa: Allocator, o: *std.ArrayList(u8), s: []const u8, b: []const Cell, from: usize, to: usize) !void {
        var x = from;
        while (x < to) {
            const c = b[x];
            if (c.w == 0) { // (its first half stood there already)
                x += 1;
                continue;
            }
            const st = c.look(s);
            try p.set(gpa, o, st);
            var n: usize = 0;
            while (x + n < to and b[x + n].blank(s) and std.meta.eql(b[x + n].look(s), st)) n += 1;
            if (n >= 10 and st.on == 0) { // (a line or reversed colours do not show in erased cells)
                try o.print(gpa, "\x1b[{d}X", .{n});
                x += n;
                if (x < b.len) try o.print(gpa, "\x1b[{d}C", .{n});
                continue;
            }
            try o.appendSlice(gpa, c.of(s));
            x += c.w;
            if (!c.sure) if (x < to) try o.print(gpa, "\x1b[{d}G", .{x + 1}) else {
                p.at = null;
            };
        }
    }

    fn set(p: *Pen, gpa: Allocator, o: *std.ArrayList(u8), st: Style) !void {
        const x = if (p.mono) st else st.sent();
        try x.write(gpa, o, p.style);
        p.style = x;
    }

    /// No colours, for what is written past the pen.
    pub fn off(p: *Pen, gpa: Allocator, o: *std.ArrayList(u8)) !void {
        try p.set(gpa, o, .{});
    }
};

/// A terminal's window as the sequences leave it, for the tests.
pub const Fake = struct {
    pub const Seen = struct { s: []const u8 = " ", style: Style = .{}, half: bool = false };
    a: Allocator,
    cols: usize,
    g: []Seen,
    x: usize = 0,
    y: usize = 0,
    st: Style = .{},
    low: usize,
    high: usize = 0, // the first row that scrolls

    pub fn init(a: Allocator, cols: usize, rows: usize) !Fake {
        const g = try a.alloc(Seen, cols * rows);
        @memset(g, .{});
        return .{ .a = a, .cols = cols, .g = g, .low = rows };
    }

    pub fn row(f: *const Fake, y: usize) []Seen {
        return f.g[y * f.cols ..][0..f.cols];
    }

    /// Its text, without the blanks at the end.
    pub fn line(f: *const Fake, y: usize) ![]const u8 {
        var o: std.ArrayList(u8) = .empty;
        for (f.row(y)) |c| if (!c.half) try o.appendSlice(f.a, c.s);
        return std.mem.trimEnd(u8, o.items, " ");
    }

    pub fn feed(f: *Fake, o_: []const u8) !void {
        const o = try f.a.dupe(u8, o_); // (the cells point into it)
        var i: usize = 0;
        while (i < o.len) {
            if (o[i] != 0x1b) {
                const j = text.next(o, i);
                const w = text.seqWidth(o[i..j]);
                if (w == 0) {
                    const c = &f.row(f.y)[f.x - 1 - @intFromBool(f.row(f.y)[f.x - 1].half)];
                    c.s = try std.mem.concat(f.a, u8, &.{ c.s, o[i..j] });
                } else {
                    if (f.x + w > f.cols) return error.PastTheEnd;
                    f.cut(f.x);
                    f.cut(f.x + w - 1);
                    f.row(f.y)[f.x] = .{ .s = o[i..j], .style = f.st };
                    if (w == 2) f.row(f.y)[f.x + 1] = .{ .half = true };
                    f.x += w;
                }
                i = j;
                continue;
            }
            if (o[i + 1] != '[') return error.Unknown;
            const z = for (o[i + 2 ..], i + 2..) |c, k| {
                if (c >= 0x40 and c <= 0x7e) break k;
            } else return error.Unknown;
            const p = o[i + 2 .. z];
            i = z + 1;
            const semi = std.mem.indexOfScalar(u8, p, ';') orelse p.len;
            const n = @max(1, Style.num(p[0..semi]) orelse 1);
            const m = if (semi < p.len) @max(1, Style.num(p[semi + 1 ..]) orelse 1) else 1;
            const rows = f.g.len / f.cols;
            switch (o[z]) {
                'm' => if (!f.st.apply(p)) return error.Unknown,
                'H' => {
                    f.y = n - 1;
                    f.x = m - 1;
                },
                'G' => f.x = n - 1,
                'C' => f.x = @min(f.x + n, f.cols - 1),
                'K' => f.wipe(@min(f.x, f.cols - 1), f.cols), // (past the last column it takes that one)
                'X' => f.wipe(f.x, @min(f.x + n, f.cols)),
                'J' => @memset(f.g, .{}),
                'r' => {
                    f.high = if (p.len == 0) 0 else n - 1;
                    f.low = if (p.len == 0) rows else m;
                    f.x = 0;
                    f.y = 0;
                },
                'S' => for (0..n) |_| {
                    std.mem.copyForwards(Seen, f.g[f.high * f.cols .. (f.low - 1) * f.cols], f.g[(f.high + 1) * f.cols .. f.low * f.cols]);
                    @memset(f.row(f.low - 1), .{ .style = .{ .bg = f.st.bg } });
                },
                'T' => for (0..n) |_| {
                    std.mem.copyBackwards(Seen, f.g[(f.high + 1) * f.cols .. f.low * f.cols], f.g[f.high * f.cols .. (f.low - 1) * f.cols]);
                    @memset(f.row(f.high), .{ .style = .{ .bg = f.st.bg } });
                },
                'h', 'l' => {},
                else => return error.Unknown,
            }
        }
    }

    /// Half of a wide character is written over: the other goes.
    fn cut(f: *Fake, x: usize) void {
        const r = f.row(f.y);
        if (r[x].half) r[x - 1] = .{ .style = r[x - 1].style };
        if (x + 1 < f.cols and r[x + 1].half) r[x + 1] = .{};
    }

    fn wipe(f: *Fake, from: usize, to: usize) void {
        if (from < to and f.row(f.y)[from].half) f.cut(from);
        for (f.row(f.y)[from..to]) |*c| c.* = .{ .style = .{ .bg = f.st.bg } };
    }

    /// The same picture, whatever way it was drawn.
    pub fn same(f: *const Fake, g: *const Fake) bool {
        for (f.g, g.g) |a, b| {
            if (a.half != b.half or !std.mem.eql(u8, a.s, b.s)) return false;
            const sp = std.mem.eql(u8, a.s, " ");
            if (!a.half and !std.meta.eql(if (sp) a.style.ofSpace() else a.style, if (sp) b.style.ofSpace() else b.style)) return false;
        }
        return true;
    }
};

test "cells: a typed letter is written alone, a row that lost its end is erased there" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]struct { ?[]const u8, []const u8, []const u8 }{
        .{ "\x1b[2m›\x1b[0m hell", "\x1b[2m›\x1b[0m hello", "\x1b[7;7H\x1b[mo" },
        .{ "\x1b[2m›\x1b[0m hello", "\x1b[2m›\x1b[0m hell", "\x1b[7;7H\x1b[m\x1b[K" },
        .{ "same \x1b[1mrow\x1b[0m", "\x1b[0msame \x1b[1mrow\x1b[0;2m", "" },
        .{ null, "ab", "\x1b[7;1H\x1b[mab\x1b[K" },
        .{ "⠋ Reading           3s", "⠙ Reading           4s", "\x1b[7;1H\x1b[m⠙\x1b[21G4" },
        .{ "", "0123456789012345678901234", "\x1b[7;1H\x1b[m0123456789012345678901234" }, // the last column stays
        .{ "👍 a b", "👍 a c", "\x1b[7;1H\x1b[m👍\x1b[3G a c\x1b[K" }, // how wide is it there?
        .{ null, "⚠️ e\u{301}!", "\x1b[7;1H\x1b[m⚠️\x1b[3G e\u{301}\x1b[5G!\x1b[K" },
        .{ "x", "\x1b]8;;u\x07x", "\x1b[7;1H\x1b[m\x1b[K\x1b]8;;u\x07x\x1b[m" },
    }) |c| {
        var o: std.ArrayList(u8) = .empty;
        var p: Pen = .{};
        try p.row(a, &o, 7, c[0], c[1], 25);
        try std.testing.expectEqualStrings(c[2], o.items);
    }
}

test "cells: without colours the rest of a style stays" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var o: std.ArrayList(u8) = .empty;
    var p: Pen = .{ .mono = true };
    try p.row(a, &o, 1, null, "\x1b[31mred\x1b[0m \x1b[1;36mbold\x1b[0;48;5;236m\x1b[9X tone", 20);
    try std.testing.expectEqualStrings("\x1b[1;1H\x1b[mred \x1b[1mbold\x1b[m tone\x1b[K", o.items);
    o.clearRetainingCapacity();
    try Style.plainOf(a, &o, "a\x1b[1;36mb\x1b[0m\x1b[31mc\x1b[2md\x1b[22me\x1b[3X\x1b[0;2mf\x1b[mg");
    try std.testing.expectEqualStrings("a\x1b[1mb\x1b[mc\x1b[2md\x1b[22me\x1b[3X\x1b[0;2mf\x1b[mg", o.items);
}

test "cells: whatever changed, the screen is the one that whole rows give" {
    var r: std.Random.DefaultPrng = .init(7);
    const q = r.random();
    const bits = [_][]const u8{ "a", "b", " ", "  ", "word", "日", "─", "👍", "e\u{301}", "⚠️", "👨‍👩‍👧", "…", "\x1b[0m", "\x1b[1m", "\x1b[2m", "\x1b[22m", "\x1b[31m", "\x1b[0;36m", "\x1b[48;2;1;2;3m", "\x1b[38;5;200m", "\x1b[7m", "\x1b[27m", "\x1b[4m", "\x1b[9X", "\x1b[39m", "              " };
    for (0..400) |_| {
        var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        const cols = 24;
        var one: Fake = try .init(a, cols, 2);
        var p: Pen = .{};
        var was: ?[]const u8 = null;
        for (0..12) |_| {
            // the row before with something else in it, or another one
            var s: std.ArrayList(u8) = .empty;
            var w: usize = 0;
            for (0..q.uintLessThan(usize, 12)) |_| {
                const b = bits[q.uintLessThan(usize, bits.len)];
                const bw = if (b[0] == 0x1b) 0 else text.width(b);
                if (w + bw > cols) break;
                w += bw;
                try s.appendSlice(a, b);
            }
            if (was) |x| if (q.boolean() and text.width(x) == x.len and w + x.len <= cols) try s.insertSlice(a, 0, x);
            var o: std.ArrayList(u8) = .empty;
            try p.row(a, &o, 1, was, s.items, cols);
            try one.feed(o.items);
            was = s.items;
            var two: Fake = try .init(a, cols, 2);
            try two.feed(s.items);
            if (!one.same(&two)) {
                std.debug.print("{f}\nby {f}\n", .{ std.ascii.hexEscape(s.items, .lower), std.ascii.hexEscape(o.items, .lower) });
                return error.TestUnexpectedResult;
            }
        }
    }
}
