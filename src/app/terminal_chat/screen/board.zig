//! A list in the place of the question panel: a title, the rows, what there is to say of the marked
//! one under them, and the keys. A short one has numbers, and a number takes its row at once. In a
//! long one typing searches. It knows nothing of what stands in it: whoever opens it gets the
//! number of the chosen row (models.zig, providers.zig).
const std = @import("std");
const panel = @import("panel.zig");
const keys = @import("../typing/keys.zig");
const text = @import("text.zig");
const theme = @import("theme.zig");
const wrap = @import("wrap.zig");
const Allocator = std.mem.Allocator;

pub const Row = struct {
    name: []const u8,
    note: []const u8 = "", // after the names, grey
    words: []const u8 = "", // searched as well, and not shown
    next: bool = false, // leads from the short list to the long one
    head: bool = false, // a heading between the rows: shown, never taken, not searched
};

/// A piece of a line under the list: grey, or bold.
pub const Word = struct { s: []const u8, bold: bool = false };

/// What the rows can do besides being chosen. Each gets the number of the marked one.
pub const More = struct {
    ctx: *anyopaque,
    /// What there is to say of it, in so many columns.
    below: *const fn (*anyopaque, *Board, usize, usize) anyerror![]const []const Word,
    /// Left (false) and right.
    side: ?*const fn (*anyopaque, *Board, usize, bool) anyerror!void = null,
    tab: ?*const fn (*anyopaque, *Board, usize) anyerror!void = null,
    /// The rows of the other list (`short`), for one that has two.
    page: ?*const fn (*anyopaque, *Board) anyerror!void = null,
    /// Ctrl+A (`.home` in keys.zig): one more thing the screen can do.
    ctrl_a: ?*const fn (*anyopaque, *Board) anyerror!void = null,
};

pub const Board = struct {
    gpa: Allocator,
    title: []const u8,
    rows: []const Row = &.{},
    say: []const u8 = "", // under the title: what came of the last step
    hint: []const u8 = "", // of a long list, until something is typed
    enter: []const u8 = "enter takes it",
    leave: []const u8 = "esc closes",
    short: bool = false,
    numbers: usize = 0, // of a short list: so many rows have one
    cur: usize = 0, // in `rows`
    moved: bool = false, // the user has pressed something
    tabbed: bool = false, // Tab took the marked row: the board closes so the screen can open it
    /// Looks before each drawing whether there is news (`renew`): what is asked for while the
    /// list stands comes in by itself.
    live: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque, *Board) anyerror!void } = null,
    more: ?More = null,
    query: std.ArrayList(u8) = .empty,
    seen: std.ArrayList(usize) = .empty, // the rows that show, in their order
    top: usize = 0, // of them, the first on screen
    tall: usize = 0, // the most rows so far, and the most lines under them: nothing jumps
    deep: usize = 0,
    wide: usize = 0, // the longest name that was on screen: the notes stand after it
    lines: [128]usize = undefined, // of the last drawing: which row stands on a line (none: maxInt)
    drawn: usize = 0,

    pub fn deinit(b: *Board) void {
        b.query.deinit(b.gpa);
        b.seen.deinit(b.gpa);
    }

    /// Other rows in place of these; the mark goes to `cur`, what was typed stays.
    pub fn renew(b: *Board, rows: []const Row, cur: usize) !void {
        b.rows = rows;
        b.cur = cur;
        try b.look();
        if (!b.shows(cur)) b.first();
    }

    pub fn shows(b: *const Board, i: usize) bool {
        return std.mem.indexOfScalar(usize, b.seen.items, i) != null;
    }

    fn first(b: *Board) void {
        b.cur = if (b.seen.items.len > 0) b.seen.items[0] else b.rows.len; // (nothing to choose)
    }

    /// Which rows show. A search takes the names first: where a word of the name begins with what
    /// was typed, then where it stands inside of one, then the ids and the notes.
    fn look(b: *Board) !void {
        b.seen.clearRetainingCapacity();
        const q = std.mem.trim(u8, b.query.items, " ");
        if (q.len == 0) {
            for (b.rows, 0..) |r, i| if (!r.head) try b.seen.append(b.gpa, i);
            return;
        }
        var best: u8 = 9;
        for (b.rows) |*r| if (!r.head) {
            best = @min(best, rank(r, q) orelse 9);
        };
        for (0..7) |n| {
            // one or two letters stand in the middle of nearly everything
            if (q.len <= 2 and n > @max(best, 1)) break;
            for (b.rows, 0..) |*r, i| if (!r.head and rank(r, q) == @as(u8, @intCast(n))) try b.seen.append(b.gpa, i);
        }
    }

    /// 0 the best; null: it is not that.
    fn rank(r: *const Row, q: []const u8) ?u8 {
        var worst: u8 = 0;
        var it = std.mem.tokenizeScalar(u8, q, ' ');
        while (it.next()) |w| worst = @max(worst, one(r, w, it.index == w.len) orelse return null);
        return worst;
    }

    fn one(r: *const Row, w: []const u8, ahead: bool) ?u8 {
        if (ahead and std.ascii.startsWithIgnoreCase(r.name, w)) return 0;
        if (begins(r.name, w)) return 1;
        if (begins(r.words, w)) return 2;
        if (begins(r.note, w)) return 3;
        if (std.ascii.findIgnoreCase(r.name, w) != null) return 4;
        if (std.ascii.findIgnoreCase(r.words, w) != null) return 5;
        if (std.ascii.findIgnoreCase(r.note, w) != null) return 6;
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
        const on = b.shows(b.cur);
        switch (k) {
            .interrupt => p.state = .closed,
            .escape => if (b.query.items.len > 0) {
                b.query.clearRetainingCapacity();
                try b.found();
            } else if (!b.short and b.more != null and b.more.?.page != null) {
                try b.flip();
            } else {
                p.state = .closed;
            },
            .up => b.move(-1, true),
            .down => b.move(1, true),
            .page_up => for (0..5) |_| b.move(-1, false),
            .page_down => for (0..5) |_| b.move(1, false),
            .enter => if (on) {
                if (b.rows[b.cur].next) try b.flip() else p.state = .done;
            },
            .left, .right => if (b.more) |m| if (m.side) |f| if (on) try f(m.ctx, b, b.cur, k == .right),
            .tab => if (b.more) |m| if (m.tab) |f| if (on) {
                try f(m.ctx, b, b.cur);
                if (b.tabbed) p.state = .done;
            },
            .home => if (b.more) |m| if (m.ctrl_a) |f| try f(m.ctx, b), // Ctrl+A
            .char => {
                const c = k.char.b[0];
                if (b.short) {
                    if (c >= '1' and c <= '9') {
                        const i = c - '1';
                        if (i < b.numbers) {
                            b.cur = i;
                            p.state = .done;
                        }
                        return;
                    }
                    if (c == ' ') return;
                    try b.flip(); // (whoever types a name looks for it among all)
                }
                if (b.query.items.len < 100 and !(c == ' ' and b.query.items.len == 0)) try b.search(k.bytes());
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

    /// From the short list to the long one, and back.
    fn flip(b: *Board) !void {
        const m = b.more orelse return;
        const f = m.page orelse return;
        b.short = !b.short;
        b.say = "";
        b.top = 0;
        b.tall = 0;
        b.wide = 0;
        b.moved = false;
        try f(m.ctx, b);
    }

    /// As if `q` had been typed.
    pub fn search(b: *Board, q: []const u8) !void {
        try b.query.appendSlice(b.gpa, q);
        try b.found();
    }

    fn found(b: *Board) !void {
        try b.look();
        b.top = 0;
        b.wide = 0;
        b.first();
    }

    fn move(b: *Board, by: i2, round: bool) void {
        const n = b.seen.items.len;
        const at = std.mem.indexOfScalar(usize, b.seen.items, b.cur) orelse return;
        const i = if (by > 0) (if (at + 1 < n) at + 1 else if (round) 0 else at) else if (at > 0) at - 1 else if (round) n - 1 else at;
        b.cur = b.seen.items[i];
    }

    /// Line `y` of the last drawing was clicked: the mark goes to its row. True: it was there
    /// already, which takes it (as in every panel).
    pub fn click(b: *Board, y: usize) bool {
        if (y >= b.drawn or !b.shows(b.lines[y])) return false;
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

    const widest = 104; // longer lines are hard to read
    const most = 7; // rows at once; a line under the title takes the place of one
    const field = "Search  "; // of a long list: what is typed goes behind it

    /// A long list takes up to a third of a high window; a short one ten lines, headings included.
    fn tallest(b: *const Board, high: usize) usize {
        return if (b.short) 10 else std.math.clamp(high / 3, most, 14);
    }

    pub fn draw(b: *Board, w: *std.Io.Writer, width: usize, high: usize, color: bool) !panel.Panel.Drawn {
        if (b.live) |l| l.f(l.ctx, b) catch {};
        const W = @min(width -| 1, widest);
        const c: Look = if (color) .{ .dim = theme.dim, .bold = theme.bold, .off = theme.reset } else .{};
        var out: panel.Panel.Drawn = .{};
        var cut: [400]u8 = undefined;
        var y: usize = 0;
        try w.print("  {s}{f}{s}", .{ c.bold, text.safe(b.title), c.off });
        if (b.short and b.hint.len > 0) { // (a short list has no search line: the hint stands by the title)
            const pad = (W -| 2) -| (text.width(b.title) + text.width(b.hint));
            if (pad > 0) {
                try w.splatByteAll(' ', pad);
                try w.print("{s}{f}{s}", .{ c.dim, text.safe(b.hint), c.off });
            }
        }
        try b.line(w, &y, none);
        if (b.say.len > 0) {
            var rows: [3][]const u8 = undefined;
            for (rows[0..@min(3, wrap.tail(b.say, W -| 2, &rows))]) |l| {
                try w.print("  {f}", .{text.safe(l)});
                try b.line(w, &y, none);
            }
        }
        if (!b.short) {
            const q = b.query.items;
            const from = 2 + field.len;
            const s = wrap.truncate(&cut, if (q.len > 0) q else b.hint, W -| from);
            // (the cursor stands in it from the start: it is there to be typed in)
            out.cursor = .{ .row = y, .col = from + if (q.len > 0) text.width(s) else 0 };
            try w.print("  {s}{s}{s}{s}{f}{s}", .{ c.bold, field, c.off, if (q.len > 0) "" else c.dim, text.safe(s), if (q.len > 0) "" else c.off });
            var nb: [64]u8 = undefined;
            const found_ = if (q.len == 0) "" else if (b.seen.items.len == 0) "   nothing has that" else try std.fmt.bufPrint(&nb, "   {d} of {d}", .{ b.seen.items.len, b.rows.len });
            if (from + text.width(s) + found_.len <= W) try w.print("{s}{s}{s}", .{ c.dim, found_, c.off });
            try b.line(w, &y, none);
        }
        const head = y - 1;
        try b.line(w, &y, none);
        // What is said of the marked row stays in sight: in a low window the list scrolls, and only
        // where that would leave it less than four rows the last lines go.
        const said: []const []const Word = if (b.more) |m| if (b.shows(b.cur)) try m.below(m.ctx, b, b.cur, W) else &.{} else &.{};
        b.deep = @max(b.deep, said.len);
        const free = high -| (y + 2);
        const fits = @min(b.deep + 1, free -| 4);
        const under = if (fits < 2) 0 else fits;
        const room = @max(1, @min(free - under, @max(4, b.tallest(high) -| head)));
        // as many rows as fit, the marked one among them
        const all = b.seen.items.len;
        const at = std.mem.indexOfScalar(usize, b.seen.items, b.cur) orelse 0;
        if (at < b.top) b.top = at;
        if (at >= b.top + room) b.top = at + 1 - room;
        b.top = @min(b.top, all -| room);
        const from: usize = if (b.short) 5 else 2;
        var vis: [32]usize = undefined;
        var n = b.collect(b.top, room, &vis);
        if (std.mem.indexOfScalar(usize, vis[0..n], b.cur) == null and all > 0) { // (headings took the room)
            b.top = at;
            n = b.collect(b.top, room, &vis);
        }
        for (vis[0..n]) |i| if (!b.rows[i].head) {
            b.wide = @max(b.wide, @min(text.width(b.rows[i].name), 32, W / 2));
        };
        var wide = b.wide;
        var need: usize = 0;
        for (vis[0..n]) |i| if (!b.rows[i].head) {
            need = @max(need, text.width(b.rows[i].note));
        };
        // (a note that would be cut gives up standing in its column: the words matter more)
        if (need > 0) wide = @min(wide, W -| from -| 3 -| need);
        const notes = from + wide + 3;
        b.tall = @min(@max(b.tall, n), room);
        for (vis[0..n]) |i| {
            if (b.rows[i].head) try b.heading(w, i, c) else try b.row(w, i, from, notes, W, c);
            try b.line(w, &y, i);
        }
        for (n..b.tall) |_| try b.line(w, &y, none);
        if (under > 0) {
            try b.line(w, &y, none);
            for (0..under - 1) |i| {
                if (i < said.len) try words(w, said[i], W, c);
                try b.line(w, &y, none);
            }
        }
        try b.line(w, &y, none);
        const whole = 2 + text.width(b.enter) + 3 + text.width(b.leave) <= W;
        var c2: [300]u8 = undefined;
        const hint = try std.fmt.bufPrint(&cut, "{s}{s}{s}", .{ if (whole) b.enter else "", if (whole) "   " else "", b.leave });
        try w.print("  {s}{s}{s}", .{ c.dim, wrap.truncate(&c2, hint, W -| 2), c.off });
        try b.line(w, &y, none);
        b.drawn = @min(y, b.lines.len);
        return out;
    }

    const none = std.math.maxInt(usize);

    /// The rows that stand on screen from seen-row `top`: headings before them count, so the
    /// lines never pass `room`.
    fn collect(b: *const Board, top: usize, room: usize, vis: []usize) usize {
        var at_row: usize = if (top > 0 and top <= b.seen.items.len) b.seen.items[top - 1] + 1 else 0;
        var want = top;
        var n: usize = 0;
        while (at_row < b.rows.len and n < @min(room, vis.len)) : (at_row += 1) {
            if (b.rows[at_row].head) {
                vis[n] = at_row;
                n += 1;
            } else if (want < b.seen.items.len and b.seen.items[want] == at_row) {
                vis[n] = at_row;
                n += 1;
                want += 1;
            }
        }
        return n;
    }

    fn heading(b: *const Board, w: *std.Io.Writer, i: usize, c: Look) !void {
        try w.print("  {s}{f}{s}", .{ c.dim, text.safe(b.rows[i].name), c.off });
    }

    fn line(b: *Board, w: *std.Io.Writer, y: *usize, i: usize) !void {
        try w.writeByte('\n');
        if (y.* < b.lines.len) b.lines[y.*] = i;
        y.* += 1;
    }

    const Look = struct { dim: []const u8 = "", bold: []const u8 = "", off: []const u8 = "" };

    fn row(b: *const Board, w: *std.Io.Writer, i: usize, from: usize, notes: usize, W: usize, c: Look) !void {
        const r = &b.rows[i];
        const on = i == b.cur;
        var cut: [400]u8 = undefined;
        try w.print("{s}{s}{s} ", .{ c.bold, if (on) theme.pick else " ", c.off });
        if (i < b.numbers) try w.print("{s}{d}{s}  ", .{ if (on) c.bold else c.dim, i + 1, c.off }) else try w.splatByteAll(' ', from - 2);
        const name = wrap.truncate(&cut, r.name, (W -| from) -| @as(usize, if (r.note.len > 0) 14 else 0));
        try w.print("{s}{f}{s}", .{ if (on) c.bold else "", text.safe(name), if (on) c.off else "" });
        const x = from + text.width(name);
        const at = @max(notes, x + 2);
        if (r.note.len == 0 or at + 8 > W) return;
        try w.splatByteAll(' ', at - x);
        try w.print("{s}{f}{s}", .{ c.dim, text.safe(wrap.truncate(&cut, r.note, W - at)), c.off });
    }

    fn words(w: *std.Io.Writer, l: []const Word, W: usize, c: Look) !void {
        var cut: [400]u8 = undefined;
        try w.writeAll("  ");
        var x: usize = 2;
        for (l) |y| {
            const s = wrap.truncate(&cut, y.s, W -| x);
            try w.print("{s}{f}{s}", .{ if (y.bold) c.bold else c.dim, text.safe(s), c.off });
            x += text.width(s);
        }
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

const Rig = struct {
    b: Board,
    p: panel.Panel,
    out: std.Io.Writer.Allocating,
    n: usize = 0, // what the keys did

    const few = [_]Row{ .{ .name = "Claude Opus 5.6", .note = "Anthropic" }, .{ .name = "Qwen4 35B", .note = "this computer" }, .{ .name = "More models", .next = true } };
    const all = [_]Row{
        .{ .name = "Claude Opus 5.6", .note = "Anthropic", .words = "claude-opus-5-6" }, .{ .name = "Claude Haiku 5.5", .note = "Anthropic", .words = "claude-haiku-5-5" },
        .{ .name = "Claude Opus 4.8", .note = "Anthropic", .words = "claude-opus-4-8" }, .{ .name = "glm-5.2", .note = "Ollama Cloud", .words = "glm-5.2:cloud" },
        .{ .name = "gemma4:31b", .note = "Ollama Cloud" },                               .{ .name = "gemma4:12b", .note = "this computer" },
        .{ .name = "Qwen4 35B", .note = "this computer" },                               .{ .name = "Another provider", .note = "OpenRouter, ChatGPT, OpenAI and 32 more" },
    };

    fn init(r: *Rig, short: bool) !void {
        const a = std.testing.allocator;
        r.* = .{ .b = .{ .gpa = a, .title = "Models", .short = short }, .p = .init(a, "", &.{}), .out = .init(a) };
        r.p.board = &r.b;
        r.b.more = .{ .ctx = r, .below = below, .side = side, .tab = tab, .page = page };
        try page(r, &r.b);
    }
    fn deinit(r: *Rig) void {
        r.b.deinit();
        r.p.deinit();
        r.out.deinit();
    }
    fn page(_: *anyopaque, b: *Board) anyerror!void {
        b.hint = "type a name, 7 in all";
        b.leave = if (b.short) "esc closes" else "esc back";
        b.numbers = if (b.short) 2 else 0;
        try b.renew(if (b.short) &few else &all, 0);
    }
    fn below(_: *anyopaque, b: *Board, i: usize, _: usize) anyerror![]const []const Word {
        const l = comptime [_][]const Word{ &.{ .{ .s = "Thinking   low  " }, .{ .s = "high", .bold = true } }, &.{.{ .s = "1M tokens" }} };
        return if (std.mem.startsWith(u8, b.rows[i].name, "Claude")) &l else &.{};
    }
    fn side(x: *anyopaque, _: *Board, _: usize, up: bool) anyerror!void {
        const r: *Rig = @ptrCast(@alignCast(x));
        r.n += if (up) 1 else 10;
    }
    fn tab(x: *anyopaque, _: *Board, _: usize) anyerror!void {
        const r: *Rig = @ptrCast(@alignCast(x));
        r.n += 100;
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

const t = std.testing;

test "a board: a short list has numbers, a long one a search, and what is said of the marked row stands under both" {
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try t.expectEqualStrings(
        "  Models" ++ @as([48]u8, @splat(' ')) ++ "type a name, 7 in all\n" ++
        \\
        \\› 1  Claude Opus 5.6   Anthropic
        \\  2  Qwen4 35B         this computer
        \\     More models
        \\
        \\  Thinking   low  high
        \\  1M tokens
        \\
        \\  enter takes it   esc closes
        \\
    , try r.drawn(78, 21));
    try r.press("\x1b[B\x1b[B"); // nothing is said of this one, and all stands where it stood
    try t.expectEqual(10, std.mem.count(u8, try r.drawn(78, 21), "\n"));
    try r.press("\r");
    try t.expect(r.p.state == .open);
    try t.expectEqualStrings(
        \\  Models
        \\  Search  type a name, 7 in all
        \\
        \\› Claude Opus 5.6    Anthropic
        \\  Claude Haiku 5.5   Anthropic
        \\  Claude Opus 4.8    Anthropic
        \\  glm-5.2            Ollama Cloud
        \\  gemma4:31b         Ollama Cloud
        \\  gemma4:12b         this computer
        \\
        \\  Thinking   low  high
        \\  1M tokens
        \\
        \\  enter takes it   esc back
        \\
    , try r.drawn(78, 21));
    try t.expect(std.mem.indexOf(u8, try r.drawn(78, 30), "  Another provider") != null); // (a higher window has more of them)
    r.b.tall = 0;
    try r.press("\x1b[A"); // round to the last: the list scrolls
    const end = try r.drawn(78, 21);
    try t.expect(std.mem.indexOf(u8, end, "› Another provider   OpenRouter, ChatGPT, OpenAI and 32 more\n") != null and std.mem.indexOf(u8, end, "Haiku") == null);
    for ([_]usize{ 60, 43, 30 }) |n| {
        var it = std.mem.splitScalar(u8, try r.drawn(n, 21), '\n');
        while (it.next()) |l| try t.expect(text.width(l) < n);
    }
    try r.press("\x1b[H\x1b[A\x1b[B\x1b[C\x1b[C\x1b[D\t");
    try t.expectEqual(112, r.n);
    try r.p.key(.escape); // back to the short one, then out
    try t.expect(r.p.state == .open and r.b.short);
    try r.p.key(.escape);
    try t.expect(r.p.state == .closed and r.b.chosen(&r.p) == null);
}

test "a board: a number takes its row at once, and only one that is there" {
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.press("3 7");
    try t.expect(r.p.state == .open);
    try r.press("2");
    try t.expectEqual(1, r.b.chosen(&r.p).?);
}

test "a board: in a low window the list scrolls and the last lines go, the marked row stays" {
    var r: Rig = undefined;
    try r.init(false);
    defer r.deinit();
    try r.press("\x1b[B\x1b[B");
    for ([_]usize{ 13, 10, 8, 5 }) |high| {
        const s = try r.drawn(78, high);
        try t.expect(std.mem.count(u8, s, "\n") <= @max(high, 6) and std.mem.indexOf(u8, s, "› Claude Opus 4.8") != null);
        try t.expectEqual(high == 13, std.mem.indexOf(u8, s, "1M tokens") != null);
    }
}

test "a board: a click marks a row and a second takes it, the wheel stops at the ends" {
    var r: Rig = undefined;
    try r.init(false);
    defer r.deinit();
    const d = try r.p.draw(&r.out.writer, 78, 21, false);
    for ([_]usize{ 0, 1, 2, 9, 200 }) |y| try t.expect(!r.p.click(&d, y, 5)); // the title, a gap, below it
    try t.expectEqual(0, r.b.cur);
    try t.expect(!r.p.click(&d, 6, 5) and r.b.cur == 3);
    for (0..9) |_| r.p.turn(-1);
    try t.expectEqual(0, r.b.cur); // (not round to the last)
    r.b.cur = 3;
    try t.expect(r.p.click(&d, 6, 5) and r.p.state == .open);
    try r.press("\r"); // (what the click sends then, loop.zig)
    try t.expectEqual(3, r.b.chosen(&r.p).?);
}

test "a board: a search takes the names first, beginnings before middles, then where it runs" {
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.press("o"); // from the short list, too
    try t.expect(!r.b.short);
    try t.expect(std.mem.indexOf(u8, try r.drawn(78, 30), "Haiku") == null); // ("Anthropic" has one in the middle, and so has nearly everything)
    const rows = std.mem.count(u8, r.out.written(), "\n");
    try r.press("pus");
    const s = try r.drawn(78, 30);
    try t.expect(std.mem.startsWith(u8, s, "  Models\n  Search  opus   2 of 8\n\n› Claude Opus 5.6   Anthropic\n  Claude Opus 4.8   Anthropic\n\n"));
    try t.expectEqual(rows, std.mem.count(u8, s, "\n")); // (nothing jumps)
    try r.press("\x15cloud");
    try t.expect(std.mem.indexOf(u8, try r.drawn(78, 30), "› glm-5.2      Ollama Cloud\n  gemma4:31b   Ollama Cloud\n\n") != null); // (and near their names)
    try r.press("\x15opus 4\r");
    try t.expectEqual(2, r.b.chosen(&r.p).?);
    r.p.state = .open;
    try r.press("zz\r"); // nothing to take
    try t.expect(r.p.state == .open and std.mem.indexOf(u8, try r.drawn(78, 30), "opus 4zz   nothing has that") != null);
    try r.p.key(.escape); // the search ends, then the list
    try t.expect(r.p.state == .open and r.b.query.items.len == 0 and !r.b.short and r.b.cur == 0);
}

test "a board: headings stand between the rows and are never the mark; Ctrl+A is its own key" {
    const a = t.allocator;
    const S = struct {
        added: bool = false,
        fn below(ctx: *anyopaque, b: *Board, i: usize, _: usize) anyerror![]const []const Word {
            _ = ctx;
            _ = i;
            _ = b;
            return &.{};
        }
        fn add(ctx: *anyopaque, b: *Board) anyerror!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.added = true;
            b.short = false;
            try b.renew(&.{.{ .name = "B" }}, 0);
        }
    };
    const rows = [_]Row{
        .{ .name = "RECENT", .head = true },
        .{ .name = "Model A" },
        .{ .name = "YOURS", .head = true },
        .{ .name = "Provider P" },
        .{ .name = "Not set up" },
    };
    var s: S = .{};
    var b: Board = .{ .gpa = a, .title = "Models", .short = true, .hint = "type to search" };
    defer b.deinit();
    b.more = .{ .ctx = &s, .below = S.below, .ctrl_a = S.add };
    try b.renew(&rows, 1);
    var p: panel.Panel = .init(a, "", &.{});
    defer p.deinit();
    p.board = &b;
    p.own = true;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const press = struct {
        fn f(pp: *panel.Panel, typed: []const u8) !void {
            var ps: keys.Parser = .{};
            for (typed) |c| if (ps.feed(c)) |k| try pp.key(k);
        }
    }.f;
    _ = try p.draw(&out.writer, 78, 21, false);
    try t.expect(std.mem.indexOf(u8, out.written(), "  RECENT\n") != null);
    try t.expect(std.mem.indexOf(u8, out.written(), "  YOURS\n") != null);
    try t.expect(std.mem.indexOf(u8, out.written(), "type to search") != null);
    try press(&p, "\x1b[B"); // past the heading, on Provider P
    try t.expectEqualStrings("Provider P", b.rows[b.cur].name);
    try press(&p, "\x1b[B\x1b[A\x1b[A"); // to Not set up, and back past the heading to Model A
    try t.expectEqualStrings("Model A", b.rows[b.cur].name);
    try press(&p, "\x1b[B\x1b[B\r"); // enter takes Not set up
    try t.expectEqual(@as(?usize, 4), b.chosen(&p));
    p.state = .open;
    try press(&p, "\x01"); // Ctrl+A
    try t.expect(s.added and !b.short);
    try press(&p, "recent"); // a heading is not searched for
    out.clearRetainingCapacity();
    _ = try p.draw(&out.writer, 78, 21, false);
    try t.expect(std.mem.indexOf(u8, out.written(), "RECENT") == null);
}
