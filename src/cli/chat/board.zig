//! A screen of rows in the place of the question panel, for a list that has groups: headings,
//! rows with columns, rows that unfold. What is typed searches all of it, the folded rows, too.
//! It knows nothing of what stands in it: whoever opens it gets the number of the chosen row
//! (models.zig, providers.zig).
const std = @import("std");
const panel = @import("panel.zig");
const keys = @import("keys.zig");
const text = @import("text.zig");
const theme = @import("theme.zig");
const wrap = @import("wrap.zig");
const Allocator = std.mem.Allocator;

pub const Row = struct {
    kind: enum {
        heading, // names a group; the mark passes it by
        group, // names one, too, and can be chosen
        item,
        fold, // shows and hides the items of its number
        gap, // an empty line
    } = .item,
    name: []const u8 = "",
    note: []const u8 = "", // after the name, dim
    long: []const u8 = "", // the same with more words, where there is room for them
    cols: [3][]const u8 = @splat(""), // at the right edge: the last two go first when it is narrow
    fold: u32 = 0, // the same number for a fold and the rows it hides
    words: []const u8 = "", // searched as well, and not shown
    from: []const u8 = "", // stands as the note among the found ones: there are no groups then
};

pub const widest = 96; // past it the columns drift away from the names

pub const Board = struct {
    gpa: Allocator,
    title: []const u8,
    rows: []const Row,
    say: []const u8 = "", // a line over all: what came of the last step
    about: []const u8 = "", // and one that explains, dim
    enter: []const u8 = "enter picks",
    leave: []const u8 = "esc closes",
    searches: bool = true,
    cur: usize = 0, // in `rows`
    open: std.ArrayList(u32) = .empty, // the folds that show their rows
    moved: bool = false, // the user has pressed something
    /// Looks before each drawing whether there is news (`renew`): what is asked for while the
    /// screen stands comes in by itself.
    live: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque, *Board) anyerror!void } = null,
    query: std.ArrayList(u8) = .empty,
    seen: std.ArrayList(usize) = .empty, // the rows that show, in their order
    top: usize = 0, // of them, the first on screen
    lines: [128]usize = undefined, // of the last drawing: which row stands on a line (none: maxInt)
    drawn: usize = 0,

    /// `cur`: the row the mark begins at, or the first after it that can be chosen.
    pub fn init(gpa: Allocator, title: []const u8, rows: []const Row, cur: usize) !Board {
        var b: Board = .{ .gpa = gpa, .title = title, .rows = rows, .cur = cur };
        errdefer b.deinit();
        if (cur < rows.len and rows[cur].kind == .item and rows[cur].fold != 0) try b.open.append(gpa, rows[cur].fold);
        try b.look();
        if (!b.can(b.cur)) b.first();
        return b;
    }

    pub fn deinit(b: *Board) void {
        b.query.deinit(b.gpa);
        b.seen.deinit(b.gpa);
        b.open.deinit(b.gpa);
    }

    /// Other rows in place of these; the mark goes to `cur`, what was typed and unfolded stays.
    pub fn renew(b: *Board, rows: []const Row, cur: usize) !void {
        b.rows = rows;
        b.cur = cur;
        try b.look();
        if (!b.can(b.cur)) b.first();
    }

    fn hidden(b: *const Board, x: *const Row) bool {
        return x.kind == .item and x.fold != 0 and std.mem.indexOfScalar(u32, b.open.items, x.fold) == null;
    }

    fn can(b: *const Board, i: usize) bool {
        if (i >= b.rows.len or std.mem.indexOfScalar(usize, b.seen.items, i) == null) return false;
        return switch (b.rows[i].kind) {
            .heading, .gap => false,
            else => true,
        };
    }

    fn first(b: *Board) void {
        for (b.seen.items) |i| if (b.can(i) and (b.rows[i].kind != .group or b.asked().len > 0)) {
            b.cur = i;
            return;
        };
        for (b.seen.items) |i| if (b.can(i)) {
            b.cur = i;
            return;
        };
        b.cur = b.rows.len; // nothing to choose
    }

    fn asked(b: *const Board) []const u8 {
        return std.mem.trim(u8, b.query.items, " ");
    }

    /// Which rows show. A search takes the names first: where a word of the name begins with what
    /// was typed, then where it stands inside of one, then the ids and the providers.
    fn look(b: *Board) !void {
        b.seen.clearRetainingCapacity();
        const q = b.asked();
        if (q.len == 0) {
            for (b.rows, 0..) |*r, i| if (!b.hidden(r)) try b.seen.append(b.gpa, i);
            return;
        }
        var best: u8 = 9;
        for (b.rows) |r| best = @min(best, rank(&r, q) orelse 9);
        for (0..8) |n| {
            // one or two letters stand in the middle of nearly everything
            if (q.len <= 2 and n > @max(best, 1)) break;
            for (b.rows, 0..) |r, i| if (rank(&r, q) == @as(u8, @intCast(n))) try b.seen.append(b.gpa, i);
        }
    }

    /// 0 the best; null: it is not that.
    fn rank(r: *const Row, q: []const u8) ?u8 {
        if (r.kind == .heading or r.kind == .gap or r.kind == .fold) return null;
        var worst: u8 = 0;
        var it = std.mem.tokenizeScalar(u8, q, ' ');
        while (it.next()) |w| worst = @max(worst, one(r, w, it.index == w.len) orelse return null);
        return worst;
    }

    fn one(r: *const Row, w: []const u8, ahead: bool) ?u8 {
        if (ahead and std.ascii.startsWithIgnoreCase(r.name, w)) return 0;
        if (begins(r.name, w)) return 1;
        if (begins(r.words, w)) return 2;
        if (begins(r.from, w)) return 3;
        if (std.ascii.findIgnoreCase(r.name, w) != null) return 4;
        if (std.ascii.findIgnoreCase(r.words, w) != null) return 5;
        if (std.ascii.findIgnoreCase(r.from, w) != null or begins(r.note, w)) return 6;
        return null;
    }

    /// A word of `s` begins with `w`.
    fn begins(s: []const u8, w: []const u8) bool {
        var from: usize = 0;
        while (std.ascii.findIgnoreCasePos(s, from, w)) |i| : (from = i + 1) if (i == 0 or !std.ascii.isAlphanumeric(s[i - 1])) return true;
        return false;
    }

    pub fn key(b: *Board, p: *panel.Panel, k: keys.Key) !void {
        b.moved = true;
        switch (k) {
            .interrupt => p.state = .closed,
            .escape => if (b.query.items.len > 0) {
                b.query.clearRetainingCapacity();
                try b.found();
            } else {
                p.state = .closed;
            },
            .up => b.step(-1),
            .down => b.step(1),
            .page_up => for (0..10) |_| b.move(-1, false),
            .page_down => for (0..10) |_| b.move(1, false),
            .enter => try b.take(p),
            .char => if (b.searches and b.query.items.len < 100 and !(k.char.b[0] == ' ' and b.query.items.len == 0)) {
                try b.query.appendSlice(b.gpa, k.bytes());
                try b.found();
            },
            .backspace => {
                b.query.items.len = text.prev(b.query.items, b.query.items.len);
                try b.found();
            },
            .kill_start, .kill_word => {
                b.query.clearRetainingCapacity();
                try b.found();
            },
            else => {},
        }
    }

    /// As if `q` had been typed.
    pub fn search(b: *Board, q: []const u8) !void {
        try b.query.appendSlice(b.gpa, q);
        try b.found();
    }

    fn found(b: *Board) !void {
        try b.look();
        b.top = 0;
        b.first();
    }

    fn step(b: *Board, by: i2) void {
        b.move(by, true);
    }

    fn move(b: *Board, by: i2, round: bool) void {
        const n = b.seen.items.len;
        const at = std.mem.indexOfScalar(usize, b.seen.items, b.cur) orelse return;
        var i = at;
        for (0..n) |_| {
            if (by > 0 and i + 1 == n or by < 0 and i == 0) {
                if (!round) return;
                i = if (by > 0) 0 else n - 1;
            } else i = if (by > 0) i + 1 else i - 1;
            if (b.can(b.seen.items[i])) {
                b.cur = b.seen.items[i];
                return;
            }
        }
    }

    fn take(b: *Board, p: *panel.Panel) !void {
        if (!b.can(b.cur)) return;
        if (b.rows[b.cur].kind == .fold) {
            const f = b.rows[b.cur].fold;
            if (std.mem.indexOfScalar(u32, b.open.items, f)) |i| _ = b.open.swapRemove(i) else try b.open.append(b.gpa, f);
            return b.look();
        }
        p.state = .done;
    }

    /// Line `y` of the last drawing was clicked: the mark goes to its row. True: it was there
    /// already, which takes it (as in every panel).
    pub fn click(b: *Board, y: usize) bool {
        if (y >= b.drawn or !b.can(b.lines[y])) return false;
        defer b.cur = b.lines[y];
        b.moved = true;
        return b.cur == b.lines[y];
    }

    /// The wheel over it: a row up (less than 0) or down, and it stops at the ends.
    pub fn turn(b: *Board, by: isize) void {
        b.moved = true;
        b.move(if (by < 0) -1 else 1, false);
    }

    /// What was chosen, in `rows`.
    pub fn chosen(b: *const Board, p: *const panel.Panel) ?usize {
        return if (p.state == .done and b.cur < b.rows.len) b.cur else null;
    }

    // ---- drawing ----

    const lead = 4; // a group's name stands at 2
    const col_w = [3]usize{ 7, 10, 10 };

    pub fn draw(b: *Board, w: *std.Io.Writer, width: usize, high: usize, color: bool) !panel.Panel.Drawn {
        if (b.live) |l| l.f(l.ctx, b) catch {};
        const W = @min(width -| 1, widest);
        const dim = if (color) theme.dim else "";
        const bold = if (color) theme.bold else "";
        const off = if (color) theme.reset else "";
        var out: panel.Panel.Drawn = .{};
        var cut: [600]u8 = undefined;
        var y: usize = 0;
        // the title, and the search at the right
        const q = b.query.items;
        var nb: [40]u8 = undefined;
        const n = if (b.asked().len > 0) b.seen.items.len else 0;
        const hits = if (q.len == 0) "" else if (n == 0) "   nothing has that" else std.fmt.bufPrint(&nb, "   {d} found", .{n}) catch "";
        try w.print("  {s}{f}{s}", .{ bold, text.safe(b.title), off });
        if (b.searches) {
            const right = if (q.len == 0) "type to search" else q;
            const at = @max(text.width(b.title) + 5, W -| (text.width(right) + text.width(hits)));
            try w.splatByteAll(' ', at - text.width(b.title) - 2);
            try w.print("{s}{f}{s}{s}{s}{s}", .{ if (q.len == 0) dim else "", text.safe(right), off, dim, hits, off });
            if (q.len > 0) out.cursor = .{ .row = 0, .col = at + text.width(right) };
        }
        try b.line(w, &y, none);
        for ([_][]const u8{ b.say, b.about }, [_][]const u8{ "", dim }) |s, paint| if (s.len > 0) {
            var rows2: [3][]const u8 = undefined;
            for (rows2[0..@min(3, wrap.tail(s, W -| 2, &rows2))]) |l| {
                try w.print("  {s}{f}{s}", .{ paint, text.safe(l), off });
                try b.line(w, &y, none);
            }
        };
        try b.line(w, &y, none);
        // as many rows as fit, the marked one among them
        const room = @max(1, high -| (y + 2));
        const at = std.mem.indexOfScalar(usize, b.seen.items, b.cur) orelse 0;
        const all = b.seen.items.len;
        if (at < b.top) b.top = if (at > 0 and at < room) 0 else at;
        if (at >= b.top + room) b.top = at + 1 - room;
        b.top = @min(b.top, all -| room);
        const searching = b.asked().len > 0;
        for (b.seen.items[b.top..@min(all, b.top + room)]) |i| {
            const r = &b.rows[i];
            const on = i == b.cur;
            if (r.kind != .gap) try b.row(w, r, on, searching, W, .{ .dim = dim, .bold = bold, .off = off });
            try b.line(w, &y, i);
        }
        try b.line(w, &y, none);
        const under = all -| (b.top + room);
        const more = if (under > 0) std.fmt.bufPrint(&nb, "   {d} more below", .{under}) catch "" else if (b.top > 0) "   more above" else "";
        const hint = try std.fmt.bufPrint(&cut, "{s}   {s}{s}", .{ b.enter, if (q.len > 0) "esc ends the search" else b.leave, more });
        var c2: [300]u8 = undefined;
        try w.print("  {s}{s}{s}", .{ dim, wrap.truncate(&c2, hint, W -| 2), off });
        try b.line(w, &y, none);
        b.drawn = @min(y, b.lines.len);
        return out;
    }

    const none = std.math.maxInt(usize);

    fn line(b: *Board, w: *std.Io.Writer, y: *usize, i: usize) !void {
        try w.writeByte('\n');
        if (y.* < b.lines.len) b.lines[y.*] = i;
        y.* += 1;
    }

    const Look = struct { dim: []const u8, bold: []const u8, off: []const u8 };

    fn row(_: *const Board, w: *std.Io.Writer, r: *const Row, on: bool, searching: bool, W: usize, c: Look) !void {
        var cut: [400]u8 = undefined;
        const top = (r.kind == .heading or r.kind == .group) and !searching;
        const paint = if (on or top) c.bold else if (r.kind == .fold) c.dim else "";
        try w.print("{s}{s}{s} ", .{ c.bold, if (on) theme.pick else " ", c.off });
        const from: usize = if (top) 2 else lead;
        if (!top) try w.writeAll("  ");
        // the columns that find room, from the left
        var take_n: usize = 0;
        var right: usize = 0;
        for (r.cols, col_w, 0..) |x, cw, i| {
            if (W < ([_]usize{ 44, 72, 72 })[i]) break;
            right += cw;
            if (x.len > 0) take_n = i + 1;
        }
        const alone = r.cols[0].len == 0 and r.long.len == 0; // nothing to stand in line with
        const name_w = if (top) W -| from else if (alone and text.width(r.name) > 30) @min(text.width(r.name) + 2, W -| (from + text.width(r.note) + 2)) else @min(if (W < 72) @as(usize, 26) else 30, W -| (from + right + 1));
        const name = wrap.truncate(&cut, r.name, if (r.note.len + r.long.len == 0 and r.cols[0].len == 0) W -| from else name_w);
        try w.print("{s}{f}{s}", .{ paint, text.safe(name), c.off });
        var x = from + text.width(name);
        const note = if (searching and r.from.len > 0) r.from else r.note;
        if (top) { // at the right edge
            if (note.len == 0 or x + 12 > W) return;
            const s = wrap.truncate(&cut, if (r.long.len > 0 and text.width(r.long) + 3 <= W - x) r.long else note, W - x - 3);
            try w.splatByteAll(' ', W - (x + text.width(s)));
            return w.print("{s}{f}{s}", .{ c.dim, text.safe(s), c.off });
        }
        const edge = if (take_n > 0) W -| right else W;
        const at = from + name_w + 1;
        const long = if (!searching and r.long.len > 0 and at + text.width(r.long) + 1 <= edge) r.long else note;
        if (long.len > 0 and at + @min(text.width(long), 10) < edge) {
            try w.splatByteAll(' ', at -| x);
            const s = wrap.truncate(&cut, long, edge - at - 1);
            try w.print("{s}{f}{s}", .{ c.dim, text.safe(s), c.off });
            x = @max(x, at) + text.width(s);
        }
        if (take_n == 0) return;
        try w.splatByteAll(' ', edge -| x);
        try w.writeAll(c.dim);
        for (r.cols[0..take_n], col_w[0..take_n], 0..) |s, cw, i| {
            const pad = cw -| text.width(s);
            if (i == 0) try w.splatByteAll(' ', pad -| 2); // the first to the right, the others to the left
            try w.print("{f}", .{text.safe(s)});
            if (i + 1 < take_n) try w.splatByteAll(' ', if (i == 0) @min(pad, 2) else pad);
        }
        try w.writeAll(c.off);
    }
};

/// Show it; null: the user left.
pub fn show(b: *Board, to: anytype) ?usize {
    var p: panel.Panel = .init(b.gpa, "", &.{});
    defer p.deinit();
    p.board = b;
    p.own = true;
    to.f(to.ctx, &p);
    return b.chosen(&p);
}

pub const few = [_]Row{
    .{ .kind = .heading, .name = "On this computer" },
    .{ .name = "Qwen4 35B", .note = "starts when you pick it", .long = "free and private     starts when you pick it" },
    .{ .kind = .gap },
    .{ .kind = .group, .name = "Anthropic", .note = "key works   $1.21 today" },
    .{ .name = "Claude Opus 5.6", .note = "answers now", .cols = .{ "1M", "$4 in", "$20 out" }, .words = "claude-opus-5-6", .from = "Anthropic" },
    .{ .name = "Claude Haiku 5.5", .cols = .{ "1M", "$0.10", "$0.50" }, .words = "claude-haiku-5-5", .from = "Anthropic" },
    .{ .kind = .fold, .name = "1 older model", .fold = 1 },
    .{ .name = "Claude Opus 4.8", .cols = .{ "1M", "$5", "$25" }, .fold = 1, .words = "claude-opus-4-8", .from = "Anthropic" },
    .{ .kind = .gap },
    .{ .kind = .group, .name = "Connect another", .note = "OpenRouter, ChatGPT, Ollama and 35 more" },
};

const Rig = struct {
    b: Board,
    p: panel.Panel,
    out: std.Io.Writer.Allocating,

    fn init(r: *Rig, cur: usize) !void {
        const a = std.testing.allocator;
        r.* = .{ .b = try .init(a, "Models", &few, cur), .p = .init(a, "", &.{}), .out = .init(a) };
        r.p.board = &r.b;
    }
    fn deinit(r: *Rig) void {
        r.b.deinit();
        r.p.deinit();
        r.out.deinit();
    }
    fn press(r: *Rig, s: []const u8) !void {
        var ps: keys.Parser = .{};
        for (s) |c| if (ps.feed(c)) |k| try r.p.key(k);
    }
    fn drawn(r: *Rig, width: usize, high: usize) ![]const u8 {
        r.out.clearRetainingCapacity();
        _ = try r.p.draw(&r.out.writer, width, high, false);
        return r.out.written();
    }
};

test "a board: groups, columns, and what goes first when it is narrow" {
    var r: Rig = undefined;
    try r.init(4);
    defer r.deinit();
    try std.testing.expectEqualStrings(
        \\  Models                                                       type to search
        \\
        \\  On this computer
        \\    Qwen4 35B                      starts when you pick it
        \\
        \\  Anthropic                                           key works   $1.21 today
        \\›   Claude Opus 5.6                answers now       1M  $4 in     $20 out
        \\    Claude Haiku 5.5                                 1M  $0.10     $0.50
        \\    1 older model
        \\
        \\  Connect another                     OpenRouter, ChatGPT, Ollama and 35 more
        \\
        \\  enter picks   esc closes
        \\
    , try r.drawn(78, 30));
    const small = try r.drawn(60, 30);
    try std.testing.expect(std.mem.indexOf(u8, small, "$") == std.mem.indexOf(u8, small, "$1.21") and std.mem.indexOf(u8, small, "1M") != null);
    var it = std.mem.splitScalar(u8, small, '\n');
    while (it.next()) |l| try std.testing.expect(text.width(l) <= 59);
    try std.testing.expect(std.mem.indexOf(u8, try r.drawn(43, 30), "1M") == null);
    try std.testing.expect(std.mem.indexOf(u8, try r.drawn(100, 30), "free and private     starts when you pick it") != null);
    // a low window keeps the mark in it, and says that there is more
    const low = try r.drawn(78, 8);
    try std.testing.expect(std.mem.count(u8, low, "\n") <= 8 and std.mem.indexOf(u8, low, "Claude Opus 5.6") != null and std.mem.indexOf(u8, low, "more below") != null);
}

test "a board: the arrows pass headings by, a row unfolds, a click marks one and a second takes it" {
    var r: Rig = undefined;
    try r.init(0);
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 1), r.b.cur);
    try r.press("\x1b[B\x1b[B\x1b[B\x1b[B"); // Anthropic, two models, the fold
    try std.testing.expectEqual(@as(usize, 6), r.b.cur);
    try r.press("\r");
    try std.testing.expect(r.p.state == .open and std.mem.indexOf(u8, try r.drawn(78, 30), "Opus 4.8") != null);
    try r.press("\x1b[B\x1b[B\x1b[B"); // the old one, the last, and round to the first
    try std.testing.expectEqual(@as(usize, 1), r.b.cur);
    const d = try r.p.draw(&r.out.writer, 78, 30, false);
    for ([_]usize{ 0, 1, 200 }) |y| try std.testing.expect(!r.p.click(&d, y, 5)); // the title, a gap, below it
    try std.testing.expectEqual(@as(usize, 1), r.b.cur);
    try std.testing.expect(!r.p.click(&d, 6, 5) and r.b.cur == 4);
    r.p.turn(-1);
    try std.testing.expectEqual(@as(usize, 3), r.b.cur);
    for (0..9) |_| r.p.turn(-1);
    try std.testing.expectEqual(@as(usize, 1), r.b.cur); // (not round to the last)
    r.b.cur = 4;
    try std.testing.expect(r.p.click(&d, 6, 5) and r.p.state == .open);
    try r.press("\r"); // (what the click sends then, loop.zig)
    try std.testing.expectEqual(@as(?usize, 4), r.b.chosen(&r.p));
}

test "a board: a search takes the names first, beginnings before middles, and finds what is folded" {
    var r: Rig = undefined;
    try r.init(0);
    defer r.deinit();
    try r.press("t"); // "Anthropic" has one in the middle, and so has nearly everything
    try std.testing.expect(std.mem.indexOf(u8, try r.drawn(78, 30), "Claude") == null);
    try r.press("\x7fopus");
    const s = try r.drawn(78, 30);
    try std.testing.expect(std.mem.indexOf(u8, s, "2 found") != null and std.mem.indexOf(u8, s, "Opus 4.8") != null and std.mem.indexOf(u8, s, "Haiku") == null and std.mem.indexOf(u8, s, "Anthropic") != null);
    try r.press(" 4\r");
    try std.testing.expectEqual(@as(?usize, 7), r.b.chosen(&r.p));
    r.p.state = .open;
    try r.press("zz\r"); // nothing to take
    try std.testing.expect(r.p.state == .open and std.mem.indexOf(u8, try r.drawn(78, 30), "nothing has that") != null);
    try r.p.key(.escape); // the search ends, then the screen
    try std.testing.expect(r.p.state == .open and r.b.query.items.len == 0 and r.b.cur == 1);
    try r.p.key(.escape);
    try std.testing.expect(r.p.state == .closed and r.b.chosen(&r.p) == null);
}
