//! A small terminal screen: what a program on a pty would be showing. Cursor, erase, scroll
//! region, alternate screen and colours; enough for what curses and hand-written games send.
const std = @import("std");
const text = @import("../../app/terminal_chat/screen/text.zig");

pub const max_cols = 200;
pub const max_rows = 60;

/// 0: the default; else `palette | n` or `direct | rgb`.
const Color = u32;
const palette: Color = 1 << 24;
const direct: Color = 2 << 24;

const Pen = struct { fg: Color = 0, bg: Color = 0, inverse: bool = false };

const Cell = struct {
    glyph: [12]u8 = undefined,
    len: u8 = 0, // 0: blank
    wide_rest: bool = false, // the second half of a wide character
    pen: Pen = .{},
};

const Cursor = struct { x: u16 = 0, y: u16 = 0, pending: bool = false, pen: Pen = .{} };

const State = enum { ground, esc, inter, csi, str, str_esc };

pub const Screen = struct {
    cols: u16,
    rows: u16,
    cells: []Cell, // both screens, main first
    alt: bool = false,
    left_alt: bool = false, // a full-screen program has given the screen back
    app_keys: bool = false, // arrows are to be sent as ESC O
    cur: Cursor = .{},
    saved: [2]Cursor = .{ .{}, .{} },
    main_cur: Cursor = .{}, // kept while ?1049 is on the other screen
    top: u16 = 0,
    bottom: u16, // of the scroll region, inclusive
    wrap: bool = true,
    drawing: [2]bool = .{ false, false }, // G0, G1 hold the line-drawing set
    shift: u1 = 0,

    state: State = .ground,
    inter: u8 = 0,
    private: u8 = 0,
    params: [16]u32 = undefined,
    nparams: u8 = 0,
    utf: [4]u8 = undefined,
    utf_len: u8 = 0,
    utf_need: u8 = 0,
    last: [4]u8 = undefined, // for REP
    last_len: u8 = 0,

    /// What the terminal says back (where the cursor is, what it is): the caller sends it in.
    reply: [64]u8 = undefined,
    reply_len: u8 = 0,

    pub fn init(a: std.mem.Allocator, cols: u16, rows: u16) !Screen {
        const w = std.math.clamp(cols, 2, max_cols);
        const h = std.math.clamp(rows, 2, max_rows);
        const cells = try a.alloc(Cell, @as(usize, w) * h * 2);
        @memset(cells, .{});
        return .{ .cols = w, .rows = h, .cells = cells, .bottom = h - 1 };
    }

    pub fn deinit(s: *Screen, a: std.mem.Allocator) void {
        a.free(s.cells);
    }

    fn line(s: *const Screen, y: u16) []Cell {
        const all = @as(usize, s.cols) * s.rows;
        return s.cells[@as(usize, @intFromBool(s.alt)) * all + @as(usize, y) * s.cols ..][0..s.cols];
    }

    pub fn feed(s: *Screen, bytes: []const u8) void {
        for (bytes) |b| s.byte(b);
    }

    /// What to send to the program, once.
    pub fn answer(s: *Screen) []const u8 {
        defer s.reply_len = 0;
        return s.reply[0..s.reply_len];
    }

    fn say(s: *Screen, comptime fmt: []const u8, v: anytype) void {
        const got = std.fmt.bufPrint(s.reply[s.reply_len..], fmt, v) catch return;
        s.reply_len += @intCast(got.len);
    }

    fn byte(s: *Screen, b: u8) void {
        if (s.utf_need > 0) {
            if (b & 0xc0 == 0x80) {
                s.utf[s.utf_len] = b;
                s.utf_len += 1;
                if (s.utf_len == s.utf_need) {
                    s.utf_need = 0;
                    s.put(s.utf[0..s.utf_len]);
                }
                return;
            }
            s.utf_need = 0; // cut short: the byte stands for itself
        }
        if (s.state == .str) { // a title, a clipboard: not shown
            if (b == 0x1b) s.state = .str_esc else if (b == 7 or b == 0x18 or b == 0x1a) s.state = .ground;
            return;
        }
        if (s.state == .str_esc) { // ESC \ ends it; any other sequence does too, and counts
            if (b == '\\') {
                s.state = .ground;
                return;
            }
            s.state = .esc;
        }
        if (b < 0x20) return s.control(b);
        switch (s.state) {
            .ground => {
                if (b < 0x7f) return s.put(&.{b});
                if (b < 0xc2 or b > 0xf4) return;
                s.utf[0] = b;
                s.utf_len = 1;
                s.utf_need = if (b < 0xe0) 2 else if (b < 0xf0) 3 else 4;
            },
            .esc => s.escape(b),
            .inter => {
                if (b < 0x30) return;
                s.state = .ground;
                if (s.inter == '(') s.drawing[0] = b == '0';
                if (s.inter == ')') s.drawing[1] = b == '0';
            },
            .csi => s.control_sequence(b),
            .str, .str_esc => unreachable,
        }
    }

    fn control(s: *Screen, b: u8) void {
        switch (b) {
            0x1b => s.state = .esc,
            0x18, 0x1a => s.state = .ground,
            '\r' => {
                s.cur.x = 0;
                s.cur.pending = false;
            },
            // down only: the column stays (a program in raw mode shows what that does)
            '\n', 0x0b, 0x0c => s.down(),
            8 => {
                s.cur.x -|= 1;
                s.cur.pending = false;
            },
            '\t' => {
                s.cur.x = @min(s.cols - 1, (s.cur.x / 8 + 1) * 8);
                s.cur.pending = false;
            },
            0x0e => s.shift = 1,
            0x0f => s.shift = 0,
            else => {},
        }
    }

    fn escape(s: *Screen, b: u8) void {
        s.state = .ground;
        switch (b) {
            '[' => {
                s.state = .csi;
                s.private = 0;
                s.inter = 0;
                s.nparams = 0;
                s.params = @splat(0);
            },
            ']', 'P', '_', '^', 'X' => s.state = .str,
            0x20...0x2f => {
                s.state = .inter;
                s.inter = b;
            },
            '7' => s.saved[@intFromBool(s.alt)] = s.cur,
            '8' => s.restore(),
            'D' => s.down(),
            'E' => {
                s.cur.x = 0;
                s.down();
            },
            'M' => {
                s.cur.pending = false;
                if (s.cur.y == s.top) s.scrollDown(s.top, 1) else s.cur.y -|= 1;
            },
            'c' => {
                @memset(s.cells, .{});
                s.* = .{ .cols = s.cols, .rows = s.rows, .cells = s.cells, .bottom = s.rows - 1 };
            },
            else => {},
        }
    }

    fn restore(s: *Screen) void {
        s.cur = s.saved[@intFromBool(s.alt)];
    }

    fn down(s: *Screen) void {
        s.cur.pending = false;
        if (s.cur.y == s.bottom) s.scrollUp(s.top, 1) else if (s.cur.y + 1 < s.rows) s.cur.y += 1;
    }

    fn blank(s: *const Screen) Cell {
        return .{ .pen = .{ .bg = s.cur.pen.bg } };
    }

    fn clear(s: *Screen, y: u16, from: u16, to: u16) void { // [from, to)
        @memset(s.line(y)[from..@min(to, s.cols)], s.blank());
    }

    /// Lines `from`..bottom move up by `n`.
    fn scrollUp(s: *Screen, from: u16, n: u32) void {
        const span = s.bottom + 1 - from;
        const by: u16 = @intCast(@min(n, span));
        var y = from;
        while (y + by <= s.bottom) : (y += 1) @memcpy(s.line(y), s.line(y + by));
        while (y <= s.bottom) : (y += 1) s.clear(y, 0, s.cols);
    }

    fn scrollDown(s: *Screen, from: u16, n: u32) void {
        const span = s.bottom + 1 - from;
        const by: u16 = @intCast(@min(n, span));
        var y = s.bottom + 1;
        while (y > from + by) {
            y -= 1;
            @memcpy(s.line(y), s.line(y - by));
        }
        while (y > from) {
            y -= 1;
            s.clear(y, 0, s.cols);
        }
    }

    fn put(s: *Screen, bytes: []const u8) void {
        var g = bytes;
        if (s.drawing[s.shift] and g.len == 1) g = switch (g[0]) {
            'j' => "┘",
            'k' => "┐",
            'l' => "┌",
            'm' => "└",
            'n' => "┼",
            'q' => "─",
            't' => "├",
            'u' => "┤",
            'v' => "┴",
            'w' => "┬",
            'x' => "│",
            'a' => "▒",
            '`' => "◆",
            '~' => "·",
            else => g,
        };
        if (g.len > 1 and g[0] == 0xc2 and g[1] < 0xa0) return; // C1 controls
        const w: u16 = @intCast(text.seqWidth(g));
        if (w == 0) { // joins the character before it
            var x = if (s.cur.pending) s.cur.x + 1 else s.cur.x;
            if (x == 0) return;
            x -= 1;
            const row = s.line(s.cur.y);
            if (row[x].wide_rest and x > 0) x -= 1;
            const c = &row[x];
            if (c.len > 0 and c.len + g.len <= c.glyph.len) {
                @memcpy(c.glyph[c.len..][0..g.len], g);
                c.len += @intCast(g.len);
            }
            return;
        }
        if (s.cur.pending or (w == 2 and s.cur.x + 1 >= s.cols and s.wrap)) {
            s.cur.x = 0;
            s.down();
        }
        if (w == 2 and s.cur.x + 1 >= s.cols) s.cur.x = s.cols - 2;
        const row = s.line(s.cur.y);
        const x = s.cur.x;
        // writing over one half of a wide character takes the other with it
        if (row[x].wide_rest and x > 0) row[x - 1] = .{ .pen = row[x - 1].pen };
        if (x + w < s.cols and row[x + w].wide_rest) row[x + w] = .{ .pen = row[x + w].pen };
        var c: Cell = .{ .pen = s.cur.pen };
        if (!(g.len == 1 and g[0] == ' ')) {
            @memcpy(c.glyph[0..g.len], g);
            c.len = @intCast(g.len);
        }
        row[x] = c;
        if (w == 2) row[x + 1] = .{ .pen = s.cur.pen, .wide_rest = true };
        @memcpy(s.last[0..bytes.len], bytes);
        s.last_len = @intCast(bytes.len);
        if (x + w >= s.cols) {
            s.cur.x = s.cols - 1;
            s.cur.pending = s.wrap;
        } else s.cur.x = x + w;
    }

    fn control_sequence(s: *Screen, b: u8) void {
        switch (b) {
            '0'...'9' => {
                if (s.nparams == 0) s.nparams = 1;
                const p = &s.params[s.nparams - 1];
                p.* = @min(p.* *| 10 +| (b - '0'), 0xffffff);
            },
            ';', ':' => {
                if (s.nparams == 0) s.nparams = 1;
                if (s.nparams < s.params.len) s.nparams += 1;
            },
            '<', '=', '>', '?' => s.private = b,
            0x20...0x2f => s.inter = b,
            0x40...0x7e => {
                s.state = .ground;
                s.command(b);
            },
            else => {},
        }
    }

    fn param(s: *const Screen, i: usize, default: u16) u16 {
        const v = if (i < s.nparams) s.params[i] else 0;
        return if (v == 0) default else @intCast(@min(v, 0x7fff));
    }

    fn command(s: *Screen, b: u8) void {
        if (s.inter != 0) return; // cursor shape and the like
        if (s.private != 0) {
            if (s.private == '?' and (b == 'h' or b == 'l')) {
                for (s.params[0..s.nparams]) |p| s.mode(p, b == 'h');
            }
            return;
        }
        const n = s.param(0, 1);
        switch (b) {
            'A' => s.move(s.cur.x, s.cur.y -| n),
            'B', 'e' => s.move(s.cur.x, s.cur.y +| n),
            'C', 'a' => s.move(s.cur.x +| n, s.cur.y),
            'D' => s.move(s.cur.x -| n, s.cur.y),
            'E' => s.move(0, s.cur.y +| n),
            'F' => s.move(0, s.cur.y -| n),
            'G', '`' => s.move(n - 1, s.cur.y),
            'd' => s.move(s.cur.x, n - 1),
            'H', 'f' => s.move(s.param(1, 1) - 1, n - 1),
            'J' => {
                const how = s.param(0, 0);
                if (how == 0) {
                    s.clear(s.cur.y, s.cur.x, s.cols);
                    for (s.cur.y + 1..s.rows) |y| s.clear(@intCast(y), 0, s.cols);
                } else if (how == 1) {
                    for (0..s.cur.y) |y| s.clear(@intCast(y), 0, s.cols);
                    s.clear(s.cur.y, 0, s.cur.x + 1);
                } else for (0..s.rows) |y| s.clear(@intCast(y), 0, s.cols);
            },
            'K' => switch (s.param(0, 0)) {
                0 => s.clear(s.cur.y, s.cur.x, s.cols),
                1 => s.clear(s.cur.y, 0, s.cur.x + 1),
                else => s.clear(s.cur.y, 0, s.cols),
            },
            'X' => s.clear(s.cur.y, s.cur.x, @intCast(@min(@as(u32, s.cur.x) + n, s.cols))),
            '@', 'P' => {
                const row = s.line(s.cur.y)[s.cur.x..];
                const by = @min(n, row.len);
                if (b == 'P') {
                    std.mem.copyForwards(Cell, row[0 .. row.len - by], row[by..]);
                    @memset(row[row.len - by ..], s.blank());
                } else {
                    std.mem.copyBackwards(Cell, row[by..], row[0 .. row.len - by]);
                    @memset(row[0..by], s.blank());
                }
            },
            'L', 'M' => if (s.cur.y >= s.top and s.cur.y <= s.bottom) {
                if (b == 'L') s.scrollDown(s.cur.y, n) else s.scrollUp(s.cur.y, n);
                s.cur.x = 0;
                s.cur.pending = false;
            },
            'S' => s.scrollUp(s.top, n),
            'T' => s.scrollDown(s.top, n),
            'b' => if (s.last_len > 0) {
                var k: [4]u8 = s.last;
                const len = s.last_len;
                for (0..@min(n, @as(u32, s.cols) * s.rows)) |_| s.put(k[0..len]);
            },
            'r' => {
                const top = s.param(0, 1) - 1;
                const bottom = @min(s.param(1, s.rows), s.rows) - 1;
                if (top < bottom) {
                    s.top = top;
                    s.bottom = bottom;
                    s.move(0, 0);
                }
            },
            's' => s.saved[@intFromBool(s.alt)] = s.cur,
            'u' => s.restore(),
            'm' => s.colour(),
            'n' => if (s.param(0, 0) == 6) s.say("\x1b[{d};{d}R", .{ s.cur.y + 1, s.cur.x + 1 }) else if (s.param(0, 0) == 5) s.say("\x1b[0n", .{}),
            'c' => s.say("\x1b[?1;2c", .{}),
            else => {},
        }
    }

    fn move(s: *Screen, x: u16, y: u16) void {
        s.cur.x = @min(x, s.cols - 1);
        s.cur.y = @min(y, s.rows - 1);
        s.cur.pending = false;
    }

    fn mode(s: *Screen, p: u32, on: bool) void {
        switch (p) {
            1 => s.app_keys = on,
            7 => s.wrap = on,
            47, 1047, 1049 => if (on != s.alt) {
                if (on) {
                    if (p == 1049) s.main_cur = s.cur;
                    s.alt = true;
                    for (0..s.rows) |y| s.clear(@intCast(y), 0, s.cols);
                } else {
                    s.alt = false;
                    s.left_alt = true;
                    if (p == 1049) s.cur = s.main_cur;
                }
                s.top = 0;
                s.bottom = s.rows - 1;
            },
            1048 => if (on) {
                s.saved[@intFromBool(s.alt)] = s.cur;
            } else s.restore(),
            else => {},
        }
    }

    fn colour(s: *Screen) void {
        const pen = &s.cur.pen;
        if (s.nparams == 0) pen.* = .{};
        var i: usize = 0;
        while (i < s.nparams) : (i += 1) {
            const p = s.params[i];
            switch (p) {
                0 => pen.* = .{},
                7 => pen.inverse = true,
                27 => pen.inverse = false,
                30...37 => pen.fg = palette | (p - 30),
                39 => pen.fg = 0,
                40...47 => pen.bg = palette | (p - 40),
                49 => pen.bg = 0,
                90...97 => pen.fg = palette | (p - 90 + 8),
                100...107 => pen.bg = palette | (p - 100 + 8),
                38, 48 => {
                    const rest = s.params[i + 1 .. s.nparams];
                    var c: Color = 0;
                    if (rest.len >= 2 and rest[0] == 5) {
                        c = palette | (rest[1] & 255);
                        i += 2;
                    } else if (rest.len >= 4 and rest[0] == 2) {
                        c = direct | (rest[1] & 255) << 16 | (rest[2] & 255) << 8 | (rest[3] & 255);
                        i += 4;
                    } else break;
                    if (p == 38) pen.fg = c else pen.bg = c;
                },
                else => {},
            }
        }
    }

    /// The rows with something on them, as "row|text"; a row left out is blank. With
    /// `colours`, what is not in the default colour is named after the row, by column.
    /// A screen without one character is said to be that, with a picture of its colours if
    /// they differ.
    pub fn render(s: *const Screen, a: std.mem.Allocator, out: *std.ArrayList(u8), colours: bool) !void {
        var ink = false;
        var first: ?Color = null;
        var mixed = false;
        var unseen: usize = 0; // blanks given a text colour: nothing of it shows
        var painted: usize = 0; // blanks with a background
        for (0..s.rows) |y| for (s.line(@intCast(y)), 0..) |c, x| {
            if (c.len > 0) ink = true;
            const g = ground(c.pen);
            if (first == null) first = g else if (first.? != g) mixed = true;
            if (c.len == 0 and !c.wide_rest) {
                const row = s.line(@intCast(y));
                // (a space inside highlighted words is not a thing drawn)
                const worded = (x > 0 and row[x - 1].len > 0 and ground(row[x - 1].pen) == g) or (x + 1 < row.len and row[x + 1].len > 0 and ground(row[x + 1].pen) == g);
                if (g != 0) painted += @intFromBool(!worded) else if (c.pen.fg != 0) unseen += 1;
                if (g != 0 and c.pen.fg != 0 and !c.pen.inverse) unseen += 1;
            }
        };
        if (!ink) {
            if (mixed) return s.picture(a, out);
            try out.appendSlice(a, "(the screen is empty: no character on it");
            if (first.? != 0) try out.print(a, ", every cell {s}", .{hues[hue(first.?)].name});
            if (unseen > 0) try out.print(a, "; {d} cells have a text colour, which a space does not show", .{unseen});
            return out.appendSlice(a, ")\n");
        }
        for (0..s.rows) |y| {
            const row = s.line(@intCast(y));
            var end: usize = row.len;
            while (end > 0 and row[end - 1].len == 0 and !row[end - 1].wide_rest and !(colours and styled(row[end - 1].pen, false))) end -= 1;
            if (end == 0) continue;
            try out.print(a, "{d:>2}|", .{y + 1});
            for (row[0..end]) |c| {
                if (c.wide_rest) continue;
                try out.appendSlice(a, if (c.len == 0) " " else c.glyph[0..c.len]);
            }
            // (a row of coloured blanks has no text: its colours are all it shows)
            if (colours) try spans(a, out, row[0..end]);
            try out.append(a, '\n');
        }
        if (!mixed or painted == 0) return;
        // a few words on a painted screen: what is painted is the thing to see
        if (painted * 4 >= @as(usize, s.cols) * s.rows) return s.picture(a, out);
        if (!colours) try out.print(a, "({d} blank cells have a background colour: add colors to see where)\n", .{painted});
    }

    /// A letter a cell for its background, of a big screen every second one.
    fn picture(s: *const Screen, a: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        const dx: usize = if (s.cols > 80) 3 else if (s.cols > 40) 2 else 1;
        const dy: usize = if (s.rows > 30) 2 else 1;
        var used: [hues.len]bool = @splat(false);
        var rows: std.ArrayList(u8) = .empty;
        defer rows.deinit(a);
        var y: usize = 0;
        while (y < s.rows) : (y += dy) {
            var x: usize = 0;
            while (x < s.cols) : (x += dx) {
                const h = hue(ground(s.line(@intCast(y))[x].pen));
                used[h] = true;
                try rows.append(a, hues[h].letter);
            }
            try rows.append(a, '\n');
        }
        try out.appendSlice(a, "(background colours; a letter here is ");
        try out.print(a, "{d}x{d} cells:", .{ dx, dy });
        for (hues, used) |h, u| if (u) try out.print(a, " {c} {s}", .{ h.letter, h.name });
        try out.appendSlice(a, ")\n");
        try out.appendSlice(a, rows.items);
    }
};

/// What a blank cell shows.
fn ground(p: Pen) Color {
    if (!p.inverse) return p.bg;
    return if (p.fg != 0) p.fg else palette | 7;
}

const hues = [_]struct { letter: u8, name: []const u8 }{
    .{ .letter = '.', .name = "uncoloured" }, .{ .letter = 'k', .name = "black" },   .{ .letter = 'a', .name = "grey" },
    .{ .letter = 'w', .name = "white" },      .{ .letter = 'r', .name = "red" },     .{ .letter = 'o', .name = "orange" },
    .{ .letter = 'y', .name = "yellow" },     .{ .letter = 'g', .name = "green" },   .{ .letter = 'c', .name = "cyan" },
    .{ .letter = 'b', .name = "blue" },       .{ .letter = 'm', .name = "magenta" },
};

/// Which of `hues`.
fn hue(c: Color) usize {
    if (c == 0) return 0;
    const v = c & 0xffffff;
    var rgb: [3]u32 = undefined;
    if (c >= direct) {
        rgb = .{ v >> 16, v >> 8 & 255, v & 255 };
    } else if (v < 16) { // the terminal's own sixteen, by name
        return ([_]usize{ 1, 4, 7, 6, 9, 10, 8, 3 })[v & 7];
    } else if (v < 232) {
        const levels = [_]u32{ 0, 95, 135, 175, 215, 255 };
        rgb = .{ levels[(v - 16) / 36], levels[(v - 16) / 6 % 6], levels[(v - 16) % 6] };
    } else rgb = @splat(8 + (v - 232) * 10);
    const r, const g, const b = rgb;
    const hi = @max(r, g, b);
    const lo = @min(r, g, b);
    if (hi < 50) return 1;
    if (hi - lo < hi / 4) return if (hi > 200) 3 else 2;
    if (hi == r) {
        if (b > g and b - lo > (hi - lo) / 2) return 10;
        const part = (g -| lo) * 100 / (hi - lo);
        return if (part < 25) 4 else if (part < 70) 5 else 6;
    }
    if (hi == g) return if (b * 4 > g * 3) 8 else 7;
    return if (g * 4 > b * 3) 8 else if (r * 4 > b * 3) 10 else 9;
}

/// Whether a cell's colours show: on a blank one only the background does.
fn styled(p: Pen, ink: bool) bool {
    return p.inverse or p.bg != 0 or (ink and p.fg != 0);
}

const max_spans = 8;

fn spans(a: std.mem.Allocator, out: *std.ArrayList(u8), row: []const Cell) !void {
    var n: usize = 0;
    var x: usize = 0;
    while (x < row.len) {
        const p = row[x].pen;
        var ink = row[x].len > 0;
        var z = x + 1;
        while (z < row.len and std.meta.eql(row[z].pen, p)) : (z += 1) ink = ink or row[z].len > 0;
        defer x = z;
        if (!styled(p, ink)) continue;
        try out.appendSlice(a, if (n == 0) "  {" else ", ");
        n += 1;
        if (n > max_spans) {
            try out.appendSlice(a, "...");
            break;
        }
        try out.print(a, "{d}-{d}", .{ x + 1, z });
        if (p.fg != 0) try name(a, out, " ", p.fg);
        if (p.bg != 0) try name(a, out, " on ", p.bg);
        if (p.inverse) try out.appendSlice(a, " inverse");
    }
    if (n > 0) try out.append(a, '}');
}

fn name(a: std.mem.Allocator, out: *std.ArrayList(u8), lead: []const u8, c: Color) !void {
    const names = [_][]const u8{ "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white" };
    try out.appendSlice(a, lead);
    const v = c & 0xffffff;
    if (c >= direct) {
        try out.print(a, "#{x:0>6}", .{v});
    } else if (v < 8) {
        try out.appendSlice(a, names[v]);
    } else if (v < 16) {
        try out.print(a, "bright-{s}", .{names[v - 8]});
    } else try out.print(a, "color{d}", .{v});
}

test {
    _ = @import("vt_test.zig");
}
