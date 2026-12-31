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

test "loading: the numbers of the launcher only go up, and nothing read changes nothing" {
    const t = std.testing;
    var l: Load = .{};
    for ([_]State{ .{ .done = 5, .total = 9 }, .{}, .{ .done = 3, .total = 9 }, .{ .kernels = true } }) |s| l.set(s);
    try t.expect(l.done.load(.monotonic) == 5 and l.total.load(.monotonic) == 9 and l.kernels.load(.monotonic));
}
