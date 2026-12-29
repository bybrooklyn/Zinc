//! How far Zinc's server is while it starts behind a chat (begin.zig): the numbers it writes, and
//! the bar in the last row, which moves evenly between them.
const std = @import("std");
const text = @import("text.zig");
const theme = @import("theme.zig");
const State = @import("../../../engine/memory_planner/loading.zig").State;

/// Written by the thread that waits for the server (launch.zig), read by the one that draws.
pub const Load = struct {
    kernels: std.atomic.Value(bool) = .init(false), // the card is being made ready
    done: std.atomic.Value(u64) = .init(0), // bytes
    total: std.atomic.Value(u64) = .init(0), // 0: not known yet
    pid: std.atomic.Value(i32) = .init(0), // the server that was started for it; 0: none, or not here
    quit: std.atomic.Value(bool) = .init(false), // it is not wanted any more

    /// (nothing read is no news: the file is new, or gone as the server stands)
    pub fn set(l: *Load, s: State) void {
        if (s.total > 0) {
            l.total.store(s.total, .monotonic);
            if (s.done > l.done.load(.monotonic)) l.done.store(@min(s.done, s.total), .monotonic);
        }
        if (s.kernels) l.kernels.store(true, .monotonic);
    }
};

/// What the bar shows: it follows the numbers, and never jumps, stands or goes back.
pub const Glide = struct {
    on: bool = false,
    at: f64 = 0, // bytes
    of: f64 = 0,
    when: i64 = 0,
    stage: []const u8 = "", // where there are no bytes to show

    /// The next picture. `l`: null, it stands (or will not): the bar runs to its end and goes.
    pub fn go(g: *Glide, now: i64, l: ?*const Load) void {
        const x = l orelse {
            if (g.of == 0 or g.at >= g.of * 0.995) g.on = false;
            return if (g.on) g.follow(now, g.of, 90);
        };
        if (!g.on) g.* = .{ .on = true, .when = now };
        g.of = @floatFromInt(x.total.load(.monotonic));
        const done: f64 = @floatFromInt(x.done.load(.monotonic));
        g.stage = if (g.of > 0 and done < g.of) "" else if (x.kernels.load(.monotonic)) prepares(@import("../../../engine/hardware/hal.zig").jitKept()) else if (g.of > 0) "" else "Starting";
        g.follow(now, done, 450);
    }

    /// Nearer by a part that depends on the time gone: the numbers come eight times a second, the
    /// pictures more often.
    fn follow(g: *Glide, now: i64, to: f64, ms: f64) void {
        const dt: f64 = @floatFromInt(std.math.clamp(now - g.when, 0, 250));
        g.when = now;
        g.at += @max(0, to - g.at) * (1 - @exp(-dt / ms));
    }

    /// "6.1 of 13 GB"; the first number keeps its width. "": there is none.
    pub fn numbers(g: *const Glide, b: *[32]u8) []const u8 {
        if (g.of == 0) return "";
        var t: [16]u8 = undefined;
        const of = std.fmt.bufPrint(&t, "{d:.0}", .{g.of / G}) catch return "";
        var n: [16]u8 = undefined;
        const at = std.fmt.bufPrint(&n, "{d:.1}", .{@min(g.at, g.of) / G}) catch return "";
        return std.fmt.bufPrint(b, "{[at]s: >[w]} of {[of]s} GB", .{ .at = at, .of = of, .w = of.len + 2 }) catch "";
    }

    /// The same for a sentence.
    pub fn words(g: *const Glide, b: *[96]u8, name: []const u8) []const u8 {
        var n: [32]u8 = undefined;
        const s = std.mem.trimStart(u8, g.numbers(&n), " ");
        if (g.stage.len == 0 and s.len > 0) return std.fmt.bufPrint(b, "{s} is still loading, {s}", .{ name, s }) catch "";
        return std.fmt.bufPrint(b, "{s} is still loading{s}", .{ name, if (std.mem.startsWith(u8, g.stage, "Prep")) ", the graphics card is made ready first" else "" }) catch "";
    }

    const most = 24;
    const least = 6;

    /// "Qwen4  ━━━━━━───   6.1 of 13 GB", in at most `have` columns; how many it took.
    /// `look`: the theme, or null without colours.
    pub fn draw(g: *const Glide, a: std.mem.Allocator, o: *std.ArrayList(u8), name: []const u8, look: ?*const theme.Theme, have: usize) !usize {
        const dim = if (look != null) theme.dim else "";
        const off = if (look != null) theme.reset else "";
        try o.print(a, "{s}{s}{s}", .{ if (look) |t| t.blue.seq() else "", name, off });
        var w = text.width(name);
        if (g.stage.len > 0) {
            var s = g.stage; // (what stands behind a comma goes first where there is no room)
            while (w + text.sep.len + s.len > have) s = s[0 .. std.mem.lastIndexOfScalar(u8, s, ',') orelse return w];
            try o.print(a, "{s}" ++ text.sep ++ "{s}{s}", .{ dim, s, off });
            return w + text.sep.len + s.len;
        }
        var b: [32]u8 = undefined;
        const s = g.numbers(&b);
        const cells = @min(most, have -| (w + 4 + s.len));
        if (cells >= least and g.of > 0) {
            try o.appendSlice(a, "  ");
            try bar(a, o, std.math.clamp(g.at / g.of, 0, 1) * @as(f64, @floatFromInt(cells)), cells, look);
            w += 2 + cells;
        }
        if (w + 2 + s.len > have) return w;
        try o.print(a, "{s}  {s}{s}", .{ dim, s, off });
        return w + 2 + s.len;
    }

    /// The cell at its end goes over from one blue into the other: where the terminal has the
    /// colours for it, no step can be seen.
    fn bar(a: std.mem.Allocator, o: *std.ArrayList(u8), full: f64, cells: usize, look: ?*const theme.Theme) !void {
        const n: usize = @intFromFloat(full);
        const t = look orelse {
            for (0..cells) |i| try o.appendSlice(a, if (i < n) "━" else "─");
            return;
        };
        try o.appendSlice(a, t.blue.seq());
        for (0..n) |_| try o.appendSlice(a, "━");
        var i = n;
        const part = @round((full - @as(f64, @floatFromInt(n))) * 16) / 16;
        if (i < cells and part > 0) if (t.full) if (rgb(t.line.seq())) |from| if (rgb(t.blue.seq())) |to| {
            var c: [3]u8 = undefined;
            for (from, to, &c) |x, y, *z| z.* = @intFromFloat(@round(x + (y - x) * part));
            try o.print(a, "\x1b[38;2;{d};{d};{d}m━", .{ c[0], c[1], c[2] });
            i += 1;
        };
        try o.print(a, "{s}{s}", .{ theme.reset, t.line.seq() });
        for (i..cells) |_| try o.appendSlice(a, "─");
        try o.appendSlice(a, theme.reset);
    }

    fn rgb(s: []const u8) ?[3]f64 {
        if (!std.mem.startsWith(u8, s, "\x1b[38;2;")) return null;
        var it = std.mem.splitScalar(u8, s["\x1b[38;2;".len .. s.len - 1], ';');
        var c: [3]f64 = undefined;
        for (&c) |*x| x.* = @floatFromInt(std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null);
        return c;
    }
};

const G = 1 << 30;
const preparing = "Preparing the graphics card, once after an update, about half a minute";
const preparing_each = "Preparing the graphics card, half a minute at each start, as CUDA_CACHE_DISABLE or CUDA_CACHE_MAXSIZE is set";

fn prepares(kept: bool) []const u8 {
    return if (kept) preparing else preparing_each;
}

test "loading: the bar follows the server's numbers evenly, never jumps and never goes back" {
    const t = std.testing;
    var l: Load = .{};
    var g: Glide = .{};
    g.go(0, &l);
    try t.expect(g.on);
    try t.expectEqualStrings("Starting", g.stage);
    // 13 GB in 20 s, told eight times a second, with a second in which nothing comes; 25 pictures a second
    var now: i64 = 0;
    var was: f64 = 0;
    var most: f64 = 0;
    while (now < 20_000) : (now += 40) {
        if (@mod(now, 120) == 0 and (now < 8000 or now > 9000)) l.set(.{ .done = @intCast(@divTrunc(@as(i64, 13 * G) * now, 20_000)), .total = 13 * G });
        l.set(.{}); // (a look at the file while it is written)
        g.go(now, &l);
        try t.expect(g.at >= was);
        if (now > 200 and (now < 9000 or now > 10_500)) most = @max(most, g.at - was);
        was = g.at;
    }
    const even = 13.0 * G / 500.0; // one picture's share
    try t.expect(most < 1.4 * even);
    // it stands: the bar runs to its end within half a second, and is gone
    const from = now;
    while (g.on and now < from + 2000) : (now += 40) g.go(now, null);
    try t.expect(!g.on and g.at > 12.9 * G and now - from < 700);
}

test "loading: what the row says, wide and narrow, and at each stage" {
    const t = std.testing;
    const T = struct {
        fn row(g: Glide, have: usize, want: []const u8) !void {
            for ([_]?*const theme.Theme{ null, &theme.from(.{ 0, 0, 0 }, true), &theme.from(.{ 255, 255, 255 }, false) }) |look| {
                var o: std.ArrayList(u8) = .empty;
                defer o.deinit(std.testing.allocator);
                const w = try g.draw(std.testing.allocator, &o, "Qwen4", look, have);
                var b: [600]u8 = undefined;
                const plain = @import("live.zig").strip(&b, o.items);
                try std.testing.expectEqualStrings(want, plain);
                try std.testing.expectEqual(text.width(plain), w);
                try std.testing.expect(w <= have);
            }
        }
    };
    const half: Glide = .{ .at = 6.5 * G, .of = 13 * G };
    try T.row(half, 100, "Qwen4  ━━━━━━━━━━━━────────────   6.5 of 13 GB");
    try T.row(half, 32, "Qwen4  ━━━━━─────   6.5 of 13 GB");
    try T.row(half, 24, "Qwen4   6.5 of 13 GB");
    try T.row(half, 12, "Qwen4");
    try T.row(.{ .at = 13 * G, .of = 13 * G }, 100, "Qwen4  ━━━━━━━━━━━━━━━━━━━━━━━━  13.0 of 13 GB");
    try T.row(.{ .stage = "Starting" }, 100, "Qwen4   Starting");
    try T.row(.{ .stage = preparing }, 80, "Qwen4   Preparing the graphics card, once after an update, about half a minute");
    try T.row(.{ .stage = preparing }, 60, "Qwen4   Preparing the graphics card, once after an update");
    try T.row(.{ .stage = preparing }, 40, "Qwen4   Preparing the graphics card");
    try T.row(.{ .stage = prepares(false) }, 80, "Qwen4   Preparing the graphics card, half a minute at each start");
    try t.expectEqualStrings(preparing, prepares(true));
    var b: [96]u8 = undefined;
    try t.expectEqualStrings("Qwen4 is still loading, 6.5 of 13 GB", half.words(&b, "Qwen4"));
    try t.expectEqualStrings("Qwen4 is still loading", (Glide{ .stage = "Starting" }).words(&b, "Qwen4"));
    // in 24-bit colour the cell at the end is between the two blues
    const dark = theme.from(.{ 0, 0, 0 }, true);
    for ([_]f64{ 6.5, 6.75 }, [_]usize{ 3, 4 }) |at, colours| { // the name, the full cells, (the one between,) the empty ones
        var o: std.ArrayList(u8) = .empty;
        defer o.deinit(t.allocator);
        _ = try (Glide{ .at = at * G, .of = 13 * G }).draw(t.allocator, &o, "Qwen4", &dark, 100);
        try t.expectEqual(colours, std.mem.count(u8, o.items, "\x1b[38;2;"));
    }
}

test "loading: the numbers of the launcher only go up, and nothing read changes nothing" {
    const t = std.testing;
    var l: Load = .{};
    for ([_]State{ .{ .done = 5, .total = 9 }, .{}, .{ .done = 3, .total = 9 }, .{ .kernels = true } }) |s| l.set(s);
    try t.expect(l.done.load(.monotonic) == 5 and l.total.load(.monotonic) == 9 and l.kernels.load(.monotonic));
}
