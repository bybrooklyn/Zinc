//! The pictures of answers: what they look like, and that none is ever broken, whatever the source is.
const std = @import("std");
const text = @import("../screen/text.zig");
const theme = @import("../screen/theme.zig");
const mermaid = @import("mermaid.zig");
const Allocator = std.mem.Allocator;

/// Fails when a row is wider than there is room, or is no text.
pub fn fits(a: Allocator, rows: []const []const u8, wide: usize) !void {
    for (rows) |r| {
        if (!std.unicode.utf8ValidateSlice(r)) return error.NotText;
        if (text.width(try plain(a, r)) > wide) return error.TooWide;
    }
}

/// ... or, in a graph, when a line ends in the open.
pub fn whole(a: Allocator, rows: []const []const u8, wide: usize) !void {
    try fits(a, rows, wide);
    var above: []const []const u8 = &.{};
    for (rows) |r| {
        const row = try cells(a, try plain(a, r));
        for (row, 0..) |c, x| {
            const next = if (x + 1 < row.len) row[x + 1] else " ";
            const over = if (x < above.len) above[x] else " ";
            // (words stand in a line with a space before them)
            const word = std.mem.eql(u8, next, " ") and x + 2 < row.len and !std.mem.eql(u8, row[x + 2], " ") and arms(row[x + 2]) == 0;
            if (arms(c) & right != 0 and !lines(next) and !word) return error.OpenRight;
            if (arms(c) & up != 0 and !lines(over)) return error.OpenUp;
        }
        for (above, 0..) |c, x| if (arms(c) & down != 0 and !lines(if (x < row.len) row[x] else " ")) return error.OpenDown;
        for (row, 0..) |c, x| if (x > 0 and arms(c) & left != 0 and !lines(row[x - 1]) and !std.mem.eql(u8, row[x - 1], " ")) return error.OpenLeft;
        above = row;
    }
    for (above) |c| if (arms(c) & down != 0) return error.OpenDown;
}

const up = 1;
const down = 2;
const left = 4;
const right = 8;

fn arms(c: []const u8) u8 {
    const all = [_]struct { []const u8, u8 }{
        .{ "│", up | down },
        .{ "┆", up | down },
        .{ "┃", up | down },
        .{ "─", left | right },
        .{ "┄", left | right },
        .{ "━", left | right },
        .{ "┌", down | right },
        .{ "╭", down | right },
        .{ "┐", down | left },
        .{ "╮", down | left },
        .{ "└", up | right },
        .{ "╰", up | right },
        .{ "┘", up | left },
        .{ "╯", up | left },
        .{ "├", up | down | right },
        .{ "┤", up | down | left },
        .{ "┬", down | left | right },
        .{ "┴", up | left | right },
        .{ "┼", up | down | left | right },
    };
    for (all) |x| if (std.mem.eql(u8, x[0], c)) return x[1];
    return 0;
}

fn lines(c: []const u8) bool {
    if (arms(c) != 0) return true;
    for ([_][]const u8{ "▶", "◀", "▲", "▼", "╌", "×", "●", "◉" }) |x| if (std.mem.eql(u8, x, c)) return true;
    return false;
}

fn cells(a: Allocator, s: []const u8) ![]const []const u8 {
    var o: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const j = text.next(s, i);
        const w = text.seqWidth(s[i..j]);
        if (w > 0) try o.append(a, s[i..j]);
        for (1..@max(w, 1)) |_| try o.append(a, "x"); // the second half of a wide one
        i = j;
    }
    return o.items;
}

pub fn plain(a: Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == 0x1b) i = std.mem.indexOfScalarPos(u8, s, i, 'm') orelse return error.NoEnd else try o.append(a, s[i]);
    }
    return o.items;
}

/// A flowchart nobody has seen before, the words that have to be in its picture, and which are joined.
pub const Some = struct { src: []const u8, words: []const []const u8, edges: []const [2]usize, groups: bool };

pub fn some(a: Allocator, r: std.Random, most: usize) !Some {
    var words_: std.ArrayList([]const u8) = .empty;
    var edges: std.ArrayList([2]usize) = .empty;
    const words = [_][]const u8{ "read", "the", "cache", "is it there?", "write", "model", "run", "日本語", "a long name of a step", "ok", "x" };
    var o: std.ArrayList(u8) = .empty;
    try o.print(a, "{s} {s}\n", .{ if (r.boolean()) "graph" else "flowchart", ([_][]const u8{ "TD", "LR", "TB", "RL", "BT" })[r.uintLessThan(usize, 5)] });
    const n = r.intRangeAtMost(usize, 1, most);
    const groups = if (r.uintLessThan(u8, 3) == 0) r.intRangeAtMost(usize, 1, 3) else 0;
    for (0..n) |i| {
        if (groups > 0 and i % (n / (groups + 1) + 1) == 0) try o.print(a, "{s}subgraph g{d} [Part {d}]\n", .{ if (i > 0 and r.boolean()) "end\n" else "", i, i });
        const w = try std.fmt.allocPrint(a, "{s} N{d}", .{ words[r.uintLessThan(usize, words.len)], i });
        try words_.append(a, w);
        const b = ([_][2][]const u8{ .{ "[", "]" }, .{ "(", ")" }, .{ "{", "}" }, .{ "([", "])" }, .{ "[\"", "\"]" } })[r.uintLessThan(usize, 5)];
        try o.print(a, "n{d}{s}{s}{s}\n", .{ i, b[0], w, b[1] });
    }
    for (0..groups) |_| if (r.boolean()) try o.appendSlice(a, "end\n");
    for (0..r.uintLessThan(usize, n * 3 / 2 + 1)) |_| {
        const link = ([_][]const u8{ "-->", "---", "-.->", "==>", "<-->", "-->|yes|", "-- a word -->", "~~~" })[r.uintLessThan(usize, 8)];
        const e: [2]usize = .{ r.uintLessThan(usize, n), r.uintLessThan(usize, n) };
        try o.print(a, "n{d} {s} n{d}\n", .{ e[0], link, e[1] });
        if (link[0] != '~' and e[0] != e[1]) try edges.append(a, e);
    }
    return .{ .src = o.items, .words = words_.items, .edges = edges.items, .groups = groups > 0 };
}

/// That each of the words is there: their letters, as they may be wrapped.
pub fn holds(a: Allocator, rows: []const []const u8, words: []const []const u8) !void {
    var all: std.ArrayList(u8) = .empty;
    for (rows) |r| try all.appendSlice(a, try plain(a, r));
    for (words) |w| {
        var it = std.mem.tokenizeScalar(u8, w, ' ');
        while (it.next()) |x| if (std.mem.indexOf(u8, all.items, x) == null) return error.Lost;
    }
}

fn crosses(c: []const u8, across: bool) bool {
    return arms(c) == @as(u8, if (across) up | down else left | right);
}

/// Reads a picture back: every edge has a way of lines from one box to the other, and no line leads to a
/// box that is not joined with those it comes from.
pub fn says(a: Allocator, rows: []const []const u8, n: usize, edges: []const [2]usize) !void {
    const grid = try a.alloc([]const []const u8, rows.len);
    var wide: usize = 0;
    for (grid, rows) |*g, r| {
        g.* = try cells(a, try plain(a, r));
        wide = @max(wide, g.len);
    }
    const at = struct {
        fn f(g: []const []const []const u8, x: usize, y: usize) []const u8 {
            return if (y < g.len and x < g[y].len) g[y][x] else " ";
        }
    }.f;
    // whose a cell is: 1 and up a node's border, `line` and up a piece of a line
    const line = 1 << 20;
    const own = try a.alloc(usize, wide * rows.len);
    @memset(own, 0);
    for (0..n) |i| {
        const name = try cells(a, try std.fmt.allocPrint(a, "N{d}", .{i}));
        const x0, const y0 = find: for (grid, 0..) |g, y| for (0..g.len) |x| {
            const same = for (name, 0..) |c, k| {
                if (!std.mem.eql(u8, at(grid, x + k, y), c)) break false;
            } else !std.ascii.isDigit(at(grid, x + name.len, y)[0]);
            if (!same) continue;
            break :find .{ x, y };
        } else continue else return error.Lost;
        var l = x0;
        while (arms(at(grid, l, y0)) & up == 0) l = std.math.sub(usize, l, 1) catch return error.NoBox;
        var r = x0;
        while (arms(at(grid, r, y0)) & up == 0) : (r += 1) if (r > wide) return error.NoBox;
        var t = y0;
        while (arms(at(grid, x0, t)) & left == 0) t = std.math.sub(usize, t, 1) catch return error.NoBox;
        var b = y0;
        while (arms(at(grid, x0, b)) & left == 0) : (b += 1) if (b > rows.len) return error.NoBox;
        for (l..r + 1) |x| for (t..b + 1) |y| {
            if (own[y * wide + x] != 0) return error.BoxOverBox;
            own[y * wide + x] = i + 1;
        };
    }
    // the pieces that hang together, and the boxes each touches
    var touched: std.ArrayList(std.DynamicBitSetUnmanaged) = .empty;
    for (0..rows.len) |y0| for (0..wide) |x0| {
        if (own[y0 * wide + x0] != 0 or !lines(at(grid, x0, y0))) continue;
        const id = line + touched.items.len;
        try touched.append(a, try .initEmpty(a, n));
        const set = &touched.items[touched.items.len - 1];
        var todo: std.ArrayList([2]usize) = .empty;
        try todo.append(a, .{ x0, y0 });
        own[y0 * wide + x0] = id;
        while (todo.pop()) |p| {
            const c = at(grid, p[0], p[1]);
            const head = arms(c) == 0; // of an arrow: on to the box, and back to its line
            for ([_]struct { u8, u8, isize, isize, []const u8, []const u8 }{ .{ up, down, 0, -1, "▲", "▼" }, .{ down, up, 0, 1, "▼", "▲" }, .{ left, right, -1, 0, "◀", "▶" }, .{ right, left, 1, 0, "▶", "◀" } }) |d| {
                if (if (head) !std.mem.eql(u8, c, d[4]) and !std.mem.eql(u8, c, d[5]) else arms(c) & d[0] == 0) continue;
                const x = std.math.cast(usize, @as(isize, @intCast(p[0])) + d[2]) orelse continue;
                const y = std.math.cast(usize, @as(isize, @intCast(p[1])) + d[3]) orelse continue;
                var xx = x;
                const o = at(grid, x, y);
                if (x >= wide or y >= rows.len) continue;
                // over the words that stand in a line
                if (d[2] != 0 and !lines(o)) while (xx > 0 and xx < wide and !lines(at(grid, xx, y))) {
                    xx = if (d[2] > 0) xx + 1 else xx - 1;
                };
                // and over one that only crosses
                var yy = y;
                while (xx < wide and yy < rows.len and crosses(at(grid, xx, yy), d[2] != 0) and (own[yy * wide + xx] == 0 or own[yy * wide + xx] >= line)) {
                    xx = std.math.cast(usize, @as(isize, @intCast(xx)) + d[2]) orelse break;
                    yy = std.math.cast(usize, @as(isize, @intCast(yy)) + d[3]) orelse break;
                }
                if (xx >= wide or yy >= rows.len) continue;
                const q = at(grid, xx, yy);
                const k = &own[yy * wide + xx];
                if (k.* > 0 and k.* < line) {
                    if (std.mem.eql(u8, c, d[4]) or arms(q) & d[1] != 0) set.set(k.* - 1);
                    continue;
                }
                const joins = arms(q) & d[1] != 0 or std.mem.eql(u8, q, d[4]) or std.mem.eql(u8, q, d[5]);
                if (k.* != 0 or !joins) continue;
                k.* = id;
                try todo.append(a, .{ xx, yy });
            }
        }
    };
    for (edges) |e| for (touched.items) |s| {
        if (s.isSet(e[0]) and s.isSet(e[1])) break;
    } else return error.EdgeLost;
    for (touched.items) |s| {
        var got: std.DynamicBitSetUnmanaged = try .initEmpty(a, n);
        got.set(s.findFirstSet() orelse return error.LoseLine);
        for (0..n) |_| for (edges) |e| {
            if (!s.isSet(e[0]) or !s.isSet(e[1])) continue;
            if (got.isSet(e[0])) got.set(e[1]);
            if (got.isSet(e[1])) got.set(e[0]);
        };
        if (!got.eql(s)) return error.EdgeInvented;
    }
}

fn drawn(wide: usize, src: []const u8, want: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const rows = try mermaid.draw(a, src, wide, &.{}) orelse return error.NoPicture;
    var o: std.ArrayList(u8) = .empty;
    for (rows, 0..) |r, i| {
        if (i > 0) try o.append(a, '\n');
        try o.appendSlice(a, try plain(a, r));
    }
    try std.testing.expectEqualStrings(want, o.items);
}

test "mermaid: a flowchart goes down, and what runs back has its own way" {
    try drawn(60,
        \\graph TD
        \\    A[Order comes in] --> B{In stock?}
        \\    B -->|yes| C[Send it]
        \\    B -->|no| D[Order more]
        \\    D --> B
    ,
        \\      ┌────────────────┐
        \\      │ Order comes in │
        \\      └────────┬───────┘
        \\               ▼
        \\         ╭───────────╮
        \\         │ In stock? │
        \\         ╰─────┬─────╯
        \\               │    ▲
        \\               │    ╰─────╮
        \\     ╭─────────┴─────╮    │
        \\     │ yes           │ no │
        \\     ▼               ▼    │
        \\┌─────────┐   ┌───────────┴┐
        \\│ Send it │   │ Order more │
        \\└─────────┘   └────────────┘
    );
}

test "mermaid: a flowchart from left to right joins what goes to one place" {
    try drawn(70,
        \\flowchart LR
        \\    A[Browser] --> B(Proxy)
        \\    B --> C[Web 1] & D[Web 2]
        \\    C & D -.-> E[(Data)]
    ,
        \\                           ┌───────┐
        \\                        ╭─▶│ Web 1 ├┄╮
        \\┌─────────┐   ╭───────╮ │  └───────┘ ┆  ╭──────╮
        \\│ Browser ├──▶│ Proxy ├─┤            ├┄▶│ Data │
        \\└─────────┘   ╰───────╯ │  ┌───────┐ ┆  ╰──────╯
        \\                        ╰─▶│ Web 2 ├┄╯
        \\                           └───────┘
    );
}

test "mermaid: groups have a frame with their name" {
    try drawn(60,
        \\graph TD
        \\    subgraph one [Client]
        \\        A[App]
        \\    end
        \\    subgraph Server
        \\        B[API] --> C[(Data)]
        \\    end
        \\    A --> B
    ,
        \\    ╭ Client ┄╮
        \\    ┆ ┌─────┐ ┆
        \\    ┆ │ App │ ┆
        \\    ┆ └──┬──┘ ┆
        \\    ╰┄┄┄┄│┄┄┄┄╯
        \\╭ Server │┄┄┄┄┄┄┄┄╮
        \\┆        ▼        ┆
        \\┆     ┌─────┐     ┆
        \\┆     │ API │     ┆
        \\┆     └──┬──┘     ┆
        \\┆        ▼        ┆
        \\┆    ╭──────╮     ┆
        \\┆    │ Data │     ┆
        \\┆    ╰──────╯     ┆
        \\╰┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄╯
    );
}

test "mermaid: a sequence with an answer, a loop, a note and a call to oneself" {
    try drawn(60,
        \\sequenceDiagram
        \\    participant A as App
        \\    participant S as Server
        \\    A->>+S: Log in
        \\    S->>S: Check
        \\    loop every minute
        \\        A->>S: Still here
        \\    end
        \\    S-->>-A: Token
        \\    Note over A,S: Over TLS
    ,
        \\┌─────┐    ┌────────┐
        \\│ App │    │ Server │
        \\└──┬──┘    └────┬───┘
        \\   │   Log in   │
        \\   ├───────────▶│
        \\   │            ├──╮ Check
        \\   │            ├◀─╯
        \\   │            │
        \\╌╌ loop every minute ╌╌╌╌╌╌╌╌
        \\   │ Still here │
        \\   ├───────────▶│
        \\╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
        \\   │   Token    │
        \\   │◀┄┄┄┄┄┄┄┄┄┄┄┤
        \\╭────────────────╮
        \\│    Over TLS    │
        \\╰────────────────╯
        \\   │            │
    );
}

test "mermaid: states, with where they begin and end" {
    try drawn(60,
        \\stateDiagram-v2
        \\    [*] --> Idle
        \\    Idle --> Busy : work
        \\    Busy --> Idle : done
        \\    Busy --> [*]
    ,
        \\     ●
        \\     ▼
        \\ ╭──────╮
        \\ │ Idle │
        \\ ╰───┬──╯
        \\     │ ▲
        \\work │ │ done
        \\     ▼ │
        \\ ╭─────┴╮
        \\ │ Busy │
        \\ ╰───┬──╯
        \\     ▼
        \\     ◉
    );
}

test "mermaid: bars lie, each with its number" {
    try drawn(50,
        \\xychart-beta
        \\    title "Speed"
        \\    x-axis [Zinc, "llama.cpp"]
        \\    y-axis "tokens per second" 0 --> 100
        \\    bar [80, 41.5]
    ,
        \\Speed   tokens per second
        \\
        \\     Zinc │██████████████████████████████████ 80
        \\          │
        \\llama.cpp │█████████████████▋ 41.5
    );
}

test "mermaid: horizontal bars have their names on the left and numbers at the ends" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const show = struct {
        fn f(gpa: Allocator, src: []const u8) ![]const u8 {
            const rows = try mermaid.draw(gpa, src, 50, &.{}) orelse return error.NoPicture;
            var o: std.ArrayList(u8) = .empty;
            for (rows, 0..) |r, i| {
                if (i > 0) try o.append(gpa, '\n');
                try o.appendSlice(gpa, try plain(gpa, r));
            }
            return o.items;
        }
    }.f;
    const vertical = try show(a, "xychart-beta\ntitle \"Speed\"\nx-axis [Zinc, \"llama.cpp\"]\ny-axis \"tokens per second\" 0 --> 100\nbar [80, 41.5]\n");
    // the mermaid way round (values on x, names on y), and the axes as a vertical chart's
    for ([_][]const u8{
        "xychart-beta horizontal\ntitle \"Speed\"\nx-axis \"tokens per second\" 0 --> 100\ny-axis [Zinc, \"llama.cpp\"]\nbar [80, 41.5]\n",
        "xychart-beta horizontal\ntitle \"Speed\"\nx-axis [Zinc, \"llama.cpp\"]\ny-axis \"tokens per second\" 0 --> 100\nbar [80, 41.5]\n",
    }) |src| {
        const got = try show(a, src);
        try std.testing.expectEqualStrings(vertical, got);
        var it = std.mem.splitScalar(u8, got, '\n');
        while (it.next()) |line| {
            const bar = std.mem.indexOf(u8, line, "█") orelse continue;
            try std.testing.expect(std.mem.indexOfAny(u8, line[0..bar], "Zl") != null);
            const t = std.mem.trimEnd(u8, line, " ");
            try std.testing.expect(std.mem.endsWith(u8, t, "80") or std.mem.endsWith(u8, t, "41.5"));
        }
    }
}

test "mermaid: lines have their own marks and strokes, and every number under its name" {
    try drawn(50,
        \\xychart-beta
        \\    x-axis [Mon, Tue, Wed, Thu]
        \\    y-axis "ms"
        \\    line "p50" [20, 14, 18, 8]
        \\    line "p95" [40, 30, 32, 22]
    ,
        \\ms
        \\
        \\    40 ┤◆┄┄╮   ·   ·   ·   ·   ·   ·   ·   ·   ·
        \\       │   ╰┄┄┄╮
        \\       │       ╰┄┄┄╮            ╭┄◆╮
        \\    30 ┤   ·   ·   ╰┄◆┄┄┄┄┄┄┄┄┄┄╯  ╰┄┄┄╮   ·   ·
        \\       │                               ╰┄┄┄┄╮
        \\       │                                    ╰┄┄◆
        \\    20 ┤●───╮  ·   ·   ·   ·   ·   ·   ·   ·   ·
        \\       │    ╰──────╮     ╭────────●───╮
        \\       │           ╰─●───╯            ╰────╮
        \\    10 ┤   ·   ·   ·   ·   ·   ·   ·   ·   ╰───╮
        \\       │                                       ●
        \\       │
        \\     0 └────────────────────────────────────────
        \\       Mon          Tue          Wed          Thu
        \\
        \\● p50  20           14           18            8
        \\◆ p95  40           30           32           22
    );
}

test "mermaid: a pie says how much of the whole" {
    try drawn(50,
        \\pie title Time
        \\    "Reading" : 30
        \\    "Writing" : 10
    ,
        \\Time
        \\
        \\Reading │████████████████████████████████  75%  30
        \\        │
        \\Writing │██████████▋  25%  10
    );
}

test "mermaid: bars of two series are made of two things, and one below zero goes left" {
    try drawn(40,
        \\xychart-beta
        \\    x-axis [a, b]
        \\    bar "old" [4, -2]
        \\    bar "new" [2, 1500]
    ,
        \\  a     │
        \\old     │▏ 4
        \\new     │▏ 2
        \\        │
        \\  b     │
        \\old -2 █│
        \\new     │▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓ 1,500
    );
}

test "mermaid: a plan over its days" {
    try drawn(70,
        \\gantt
        \\    title Plan
        \\    dateFormat YYYY-MM-DD
        \\    section Build
        \\    Parser :done, p, 2025-12-29, 3d
        \\    Tests :after p, 2d
        \\    Release :milestone, 2026-01-04, 0d
    ,
        \\Plan
        \\
        \\Build
        \\  Parser   ━━━━━━━━━━━━━━━━━━━━                      29 Dec to 31 Dec
        \\  Tests                        ━━━━━━━━━━━━━         1 Jan to 2 Jan
        \\  Release                                         ◆  4 Jan
    );
}

test "mermaid: a timeline" {
    try drawn(40,
        \\timeline
        \\    title History
        \\    2024 : First version : A name
        \\    2025 : Harness
    ,
        \\History
        \\
        \\2024  ●  First version
        \\      │  A name
        \\2025  ●  Harness
    );
}

test "mermaid: a mind map" {
    try drawn(40,
        \\mindmap
        \\  root((Zinc))
        \\    Engine
        \\      CUDA
        \\      Metal
        \\    Harness
    ,
        \\Zinc
        \\├─ Engine
        \\│  ├─ CUDA
        \\│  ╰─ Metal
        \\╰─ Harness
    );
}

test "mermaid: what a model gets wrong is put right" {
    try drawn(60,
        \\graph TD;
        \\    A[Reads "a (b)"] --> B{ok?;
        \\    B -- yes -> C["Run it"]
        \\    B => D
        \\    D[Stop] → A
        \\    C --> 
        \\    style A fill:#f9f
    ,
        \\ ┌───────────────┐
        \\ │ Reads "a (b)" │
        \\ └───────┬───────┘
        \\         │      ▲
        \\         ▼      │
        \\      ╭─────╮   │
        \\      │ ok? │   │
        \\      ╰──┬──╯   │
        \\         │      ╰───╮
        \\     ╭───┴━━━━━━━━╮ │
        \\     │ yes        ┃ │
        \\     ▼            ▼ │
        \\┌────────┐    ┌─────┴┐
        \\│ Run it │    │ Stop │
        \\└────────┘    └──────┘
    );
}

test "mermaid: where it does not fit it is a list" {
    try drawn(20,
        \\graph LR
        \\    A[A step with a long name] --> B[Another one] --> C[The end]
        \\    B -->|again| A
        \\    X --> A
        \\    X --> B
        \\    X --> C
    ,
        \\A step with a long
        \\  name → Another one
        \\Another one → The
        \\  end
        \\Another one → A
        \\  step with a long
        \\  name   again
        \\X → A step with a
        \\  long name
        \\X → Another one
        \\X → The end
    );
}

test "mermaid: an edge to itself stands in its box" {
    try drawn(40,
        \\graph TD
        \\    A[Wait] -->|not yet| A
        \\    A --> B[Go]
    ,
        \\┌───────────┐
        \\│   Wait    │
        \\│ ↻ not yet │
        \\└─────┬─────┘
        \\      ▼
        \\   ┌────┐
        \\   │ Go │
        \\   └────┘
    );
}

test "mermaid: what is not known, too much or has no numbers stays the text that it is" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, "graph TD\n");
    for (0..10_000) |i| try many.print(a, "a{d}-->b{d}\n", .{ i, i });
    const long = try a.alloc(u8, mermaid.most + 1);
    @memset(long, 'x');
    @memcpy(long[0..9], "graph TD\n");
    for ([_][]const u8{ "", "\n\n", "graph TD", "hello", "erDiagram\n A ||--o{ B : has", "gitGraph\n commit", "xychart-beta\n bar [a, b]", "xychart-beta\n bar [1, 2", "pie\n", "gantt\n A :b, c", "sequenceDiagram", many.items, long }, 0..) |s, i| {
        const got = try mermaid.draw(a, s, 80, &.{});
        if ((got == null) != (i != 7)) { // (a bracket that is not closed is no harm)
            std.debug.print("{d}: {s}\n", .{ i, s[0..@min(s.len, 60)] });
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(try mermaid.draw(a, "graph TD\n A-->B", 9, &.{}) == null);
    try std.testing.expectEqualStrings("a flowchart", mermaid.coming("graph TD").?);
    try std.testing.expect(mermaid.coming("graph") != null and mermaid.coming("erDiagram") == null);
}

test "mermaid: whatever the graph is, each edge has its way, none leads elsewhere and nothing is lost" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var prng: std.Random.DefaultPrng = .init(1225);
    const r = prng.random();
    var pictures: usize = 0;
    for (0..1500) |k| {
        _ = ar.reset(.retain_capacity);
        const a = ar.allocator();
        const g = try some(a, r, if (k % 50 == 0) 40 else 12);
        const wide = r.intRangeAtMost(usize, 16, 160);
        errdefer std.debug.print("at {d} columns:\n{s}\n", .{ wide, g.src });
        const rows = try mermaid.draw(a, g.src, wide, &.{}) orelse continue;
        try fits(a, rows, wide);
        const list = for (rows) |l| {
            if (std.mem.indexOf(u8, l, "┌") != null or std.mem.indexOf(u8, l, "╭") != null) break false;
        } else true;
        if (list) continue;
        errdefer for (rows) |l| std.debug.print("{s}\n", .{l});
        pictures += 1;
        try whole(a, rows, wide);
        try holds(a, rows, g.words);
        if (!g.groups) try says(a, rows, g.words.len, g.edges);
    }
    try std.testing.expect(pictures > 700);
}

test "mermaid: a source that is damaged anywhere breaks nothing" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var prng: std.Random.DefaultPrng = .init(26);
    const r = prng.random();
    const all = [_][]const u8{
        "sequenceDiagram\nparticipant A as Ann\nautonumber\nA->>+B: Hi<br/>there\nalt ok\nB--xA: no\nelse\nB->>B: think\nend\nNote over A,B: yes\n",
        "xychart-beta\ntitle \"T\"\nx-axis [a, \"b c\", d]\ny-axis \"ms\" 0 --> 10\nbar [1, 2.5, 3]\nline \"x\" [3, -2, 1e3]\n",
        "xychart-beta horizontal\ntitle \"T\"\nx-axis \"ms\" 0 --> 10\ny-axis [a, \"b c\", d]\nbar [1, 2.5, 3]\nline \"x\" [3, -2, 1e3]\n",
        "pie showData title P\n\"a\" : 1\n\"b\" : 2.5\n",
        "gantt\ntitle G\ndateFormat YYYY-MM-DD\nsection S\nA :done, a1, 2025-12-25, 3d\nB :after a1, 12h\nC :milestone, 2026-01-01, 0d\nD :10:30, 11:45\n",
        "timeline\ntitle H\nsection S\n2001 : a : b\n : c\n2002 : d\n",
        "mindmap\n  root((r))\n    a[A]\n      b\n    c\n",
        "stateDiagram-v2\n[*] --> A\nstate \"Long one\" as B\nA --> B : go\nstate C {\nD --> E\n}\nB --> [*]\nnote right of A\ntext\nend note\n",
        "---\ntitle: T\n---\n%%{init: {}}%%\ngraph LR\nsubgraph s [S t]\nA[\"a (b)\"] & B{b} -->|x| C((c))\nend\nC -. y .-> D[(d)]:::k ==> A\nclassDef k fill:#fff\n",
    };
    const bits = [_][]const u8{ "-->", "|", "\n", "\n\n", "[", "]", "\"", "(", ")", "}", ":", ",", "日本", "<br>", "end\n", "subgraph x\n", "99999999999999999999", "-1e300", "%%", ";", "\t", "2025-02-31" };
    for (0..3000) |_| {
        _ = ar.reset(.retain_capacity);
        const a = ar.allocator();
        var s: std.ArrayList(u8) = .empty;
        try s.appendSlice(a, all[r.uintLessThan(usize, all.len)]);
        for (0..r.intRangeAtMost(usize, 1, 8)) |_| {
            const i = r.uintLessThan(usize, s.items.len + 1);
            const n = @min(s.items.len - i, r.uintLessThan(usize, 14));
            switch (r.uintLessThan(u8, 4)) {
                0 => try s.replaceRange(a, i, n, ""),
                1 => try s.insertSlice(a, i, try a.dupe(u8, s.items[i..][0..n])),
                2 => try s.insertSlice(a, i, bits[r.uintLessThan(usize, bits.len)]),
                else => if (r.uintLessThan(u8, 4) == 0) {
                    s.items.len = i;
                },
            }
        }
        if (!std.unicode.utf8ValidateSlice(s.items)) continue; // (render.zig drops what is no text)
        const wide = r.intRangeAtMost(usize, 1, 120);
        errdefer std.debug.print("at {d} columns:\n{s}\n", .{ wide, s.items });
        if (try mermaid.draw(a, s.items, wide, &.{})) |rows| try fits(a, rows, wide);
    }
}

test "mermaid: what the last one says to itself, or a note at it, is there when a later message moves it" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const th: theme.Theme = .{};
    for ([_][]const u8{ "B->>B: check the token", "Note over B: check the token", "Note right of B: check the token" }) |x| {
        errdefer std.debug.print("{s}\n", .{x});
        const src = try std.fmt.allocPrint(a, "sequenceDiagram\nA->>B: hi\n{s}\nA->>B: a much longer message that needs space\n", .{x});
        const rows = (try mermaid.draw(a, src, 80, &th)) orelse return error.TestNoPicture;
        try fits(a, rows, 80);
        const all = try std.mem.join(a, "\n", rows);
        try std.testing.expect(std.mem.indexOf(u8, try plain(a, all), "check the token") != null);
    }
}
