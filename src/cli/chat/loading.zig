//! While `zn chat` waits for the server it started: how far the model is, in place, and the keys
//! typed meanwhile are kept for the line.
const std = @import("std");
const libc = @import("../../sys/pc.zig").c;
const shutdown = @import("../../sys/shutdown.zig");
const term = @import("term.zig");
const text = @import("text.zig");
const theme = @import("theme.zig");
const State = @import("../../engine/loading.zig").State;
const win = @import("builtin").os.tag == .windows;

/// What was typed before the chat's own line was there (loop.zig takes it).
pub var typed: std.ArrayList(u8) = .empty;

pub const Screen = struct {
    out: *std.Io.Writer,
    raw: bool = false,
    drawn: bool = false,

    /// Null: no terminal that can do it.
    pub fn start(out: *std.Io.Writer) ?Screen {
        if (win or !term.editable(0) or !term.editable(1) or libc.getenv("NO_COLOR") != null) return null;
        var s: Screen = .{ .out = out };
        const saved = shutdown.tcget(0) catch return null;
        var t = saved;
        t.lflag.ICANON = false;
        t.lflag.ECHO = false;
        t.lflag.ISIG = false; // Ctrl+C comes as a key: the terminal is put back first
        shutdown.tcset(0, t) catch return null;
        shutdown.trackTerm(0, saved);
        s.raw = true;
        return s;
    }

    pub fn stop(s: *Screen) void {
        if (s.drawn) s.out.writeAll("\r\x1b[2A\x1b[J\x1b[?25h") catch {};
        s.out.flush() catch {};
        s.drawn = false;
        if (s.raw) shutdown.restoreTerm();
        s.raw = false;
    }

    pub fn show(s: *Screen, st: State, secs: f64) void {
        s.keys();
        if (!s.drawn) s.out.writeAll("\x1b[?25l\n  " ++ theme.strong ++ "Zinc" ++ theme.reset ++ "\n") catch return;
        s.drawn = true;
        s.out.writeAll("\r") catch return;
        row(s.out, st, secs, term.width(1)) catch return;
        s.out.writeAll("\x1b[K") catch return;
        s.out.flush() catch {};
    }

    fn keys(s: *Screen) void {
        var b: [256]u8 = undefined;
        while (true) {
            var eof = false;
            const n = term.readSome(0, &b, 0, &eof);
            if (n == 0) return;
            if (std.mem.indexOfScalar(u8, b[0..n], 3) != null) {
                s.stop();
                std.process.exit(130);
            }
            typed.appendSlice(std.heap.page_allocator, b[0..n]) catch {};
        }
    }
};

fn row(w: *std.Io.Writer, st: State, secs: f64, cols: usize) !void {
    const what = if (st.total > 0 and st.done < st.total) "Loading the model" else if (st.kernels) "Preparing the graphics card, only this once" else if (st.total > 0) "Almost ready" else "Loading the model";
    try w.print("  {s}", .{what});
    if (st.total > 0 and st.done < st.total and cols > 60) {
        const bar = 24;
        const n: usize = @intCast(@divTrunc(@as(u128, st.done) * bar, st.total));
        try w.writeAll("   " ++ theme.accent);
        for (0..n) |_| try w.writeAll("━");
        try w.writeAll(theme.reset ++ theme.dim);
        for (n..bar) |_| try w.writeAll("─");
        try w.print("   {d:.1} of {d:.0} GB", .{ gb(st.done), gb(st.total) });
    } else try w.writeAll(theme.dim);
    try w.print(text.sep ++ "{d:.0}s" ++ theme.reset, .{secs});
}

fn gb(n: u64) f64 {
    return @as(f64, @floatFromInt(n)) / 1e9;
}

test "loading: what the row says at each stage" {
    const T = struct { State, []const u8 };
    for ([_]T{
        .{ .{}, "  Loading the model   3s" },
        .{ .{ .done = 6_100_000_000, .total = 13_900_000_000 }, "  Loading the model   ━━━━━━━━━━──────────────   6.1 of 14 GB   3s" },
        .{ .{ .kernels = true, .done = 5, .total = 5 }, "  Preparing the graphics card, only this once   3s" },
        .{ .{ .done = 5, .total = 5 }, "  Almost ready   3s" },
    }) |t| {
        var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer aw.deinit();
        try row(&aw.writer, t[0], 3.2, 100);
        var b: [400]u8 = undefined;
        try std.testing.expectEqualStrings(t[1], @import("live.zig").strip(&b, aw.written()));
    }
}
