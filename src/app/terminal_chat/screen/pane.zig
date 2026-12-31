//! A subagent's work, or what a job prints, as a view of its own: drawn as the chat draws its own
//! (display.zig), whether somebody looks or not, and shown in the chat's place (Dock.turnTo).
const std = @import("std");
const dock_zig = @import("dock.zig");
const Dock = dock_zig.Dock;
const Display = @import("display.zig").Display;
const text = @import("text.zig");
const theme = @import("theme.zig");

pub const Pane = struct {
    gpa: std.mem.Allocator,
    dock: *Dock,
    sheet: dock_zig.Sheet,
    disp: Display,
    w: std.Io.Writer,
    buf: [1024]u8 = undefined,
    peek: @import("../../../agent_tools/shell/shell.zig").Peek = .{}, // what its own command prints

    const most = 1 << 20; // bytes of its text, and of what its steps said

    /// `like`: the chat's own.
    pub fn create(gpa: std.mem.Allocator, dock: *Dock, like: *const Display) !*Pane {
        const p = try gpa.create(Pane);
        p.* = .{
            .gpa = gpa,
            .dock = dock,
            .sheet = .{ .scr = .{ .gpa = gpa, .th = like.th, .width = dock.cols, .max = most } },
            .w = .{ .vtable = &.{ .drain = drain, .flush = flush }, .buffer = &p.buf },
            .disp = .{ .out = &p.w, .io = like.io, .color = like.color, .width = like.width, .tty = like.tty, .show_thinking = like.show_thinking, .docked = true, .flows = true, .th = like.th, .files = like.files, .peek = &p.peek, .steps_most = most, .gpa = gpa },
        };
        return p;
    }

    /// (Nobody writes to it any more, and it is not what shows.)
    pub fn destroy(p: *Pane) void {
        p.disp.deinit();
        p.sheet.deinit();
        p.gpa.destroy(p);
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const p: *Pane = @alignCast(@fieldParentPtr("w", w));
        p.dock.lock();
        defer p.dock.unlock();
        p.sheet.keep(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |s| {
            p.sheet.keep(s);
            n += s.len;
        }
        for (0..splat) |_| p.sheet.keep(data[data.len - 1]);
        p.dock.takeSheet(&p.sheet, false);
        return n + splat * data[data.len - 1].len;
    }

    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const p: *Pane = @alignCast(@fieldParentPtr("w", w));
        p.dock.lock();
        defer p.dock.unlock();
        p.sheet.keep(w.buffered());
        w.end = 0;
        p.dock.takeSheet(&p.sheet, true);
    }

    /// It is over: what went wrong, and how long it took, as under an answer in the chat.
    pub fn over(p: *Pane, wrong: []const u8, ms: i64) !void {
        const d = &p.disp;
        if (wrong.len > 0) {
            d.lock.lockUncancelable(d.io);
            defer d.lock.unlock(d.io);
            try d.gap(.note);
            try d.out.print("{f}{s}{s}no answer{s}" ++ text.sep ++ "{s}{f}{s}\n", .{ flow(false), d.dotted(d.alone), if (d.color) theme.bad else "", if (d.color) theme.reset else "", if (d.color) theme.dim else "", text.safe(wrong[0 .. std.mem.indexOfScalar(u8, wrong, '\n') orelse wrong.len]), if (d.color) theme.reset else "" });
        }
        var b: [96]u8 = undefined;
        try d.finished(@import("stats.zig").brief(&b, ms, "", .{}));
    }

    /// The command of a job, all of it.
    pub fn command(p: *Pane, s: []const u8) !void {
        const d = &p.disp;
        try d.gap(.step);
        var it = std.mem.splitScalar(u8, std.mem.trim(u8, s, "\n"), '\n');
        while (it.next()) |l| try d.out.print("{f}  {f}\n", .{ flow(true), text.safe(l) });
        d.tall = true; // (an empty line behind it)
        try d.gap(.step);
        try d.out.flush();
    }

    /// What it printed, whole lines. (A progress bar writes over its line: the last of it counts.)
    pub fn printed(p: *Pane, s: []const u8) !void {
        const d = &p.disp;
        var it = std.mem.splitScalar(u8, s, '\n');
        while (it.next()) |x| {
            if (it.peek() == null and x.len == 0) break;
            const l = std.mem.trimEnd(u8, x, "\r");
            try d.out.print("{f}  {s}{f}{s}\n", .{ flow(true), if (d.color) theme.dim else "", text.safe(l[if (std.mem.lastIndexOfScalar(u8, l, '\r')) |i| i + 1 else 0..]), if (d.color) theme.reset else "" });
        }
        d.last = .step;
        d.tall = true;
        try d.out.flush();
    }

    fn flow(cut: bool) @import("screen.zig").Flow {
        return .{ .own = 2, .hang = 2, .cut = cut };
    }
};

test "pane: a subagent's work is drawn as the chat's, and shows in its place" {
    const a = std.testing.allocator;
    var d: Dock = .{ .gpa = a, .io = std.testing.io, .fd = -1, .cols = 60, .rows = 20, .scr = .{ .gpa = a, .width = 60 } };
    defer d.free();
    d.w = .{ .vtable = &.{ .drain = undefined, .flush = undefined }, .buffer = &d.buf };
    var past: std.ArrayList(u8) = .empty;
    try d.scr.?.add("the chat's own words\n", &past);
    const like: Display = .{ .out = &d.w, .io = d.io, .color = true, .gpa = a };
    const p = try Pane.create(a, &d, &like);
    defer p.destroy();
    const x = &p.disp;
    try x.said("Look at a.zig.\nReport every problem.");
    x.begin();
    const s = x.sink();
    try s.thinking(s.ctx, "hm");
    try s.text(s.ctx, "I read it first.\n");
    try x.end();
    try s.tool.?(s.ctx, "{\"name\":\"read_file\",\"arguments\":{\"path\":\"a.zig\"}}", "Read a.zig, 3 lines", "", true, 1);
    try s.tool.?(s.ctx, "{\"name\":\"edit_file\",\"arguments\":{\"path\":\"a.zig\"}}", "Changed a.zig at line 3", "@@ -3,1 +3,1 @@\n-one\n+two\n", true, 1);
    try p.over("The model stopped.\nmore", 31_000);
    var b: [4096]u8 = undefined;
    const Live = @import("live.zig");
    const got = Live.strip(&b, p.sheet.scr.b.items);
    errdefer std.debug.print("{s}\n", .{got});
    var at: usize = 0;
    for ([_][]const u8{ "› Look at a.zig.\n  Report every problem.\n", "\n● I read it first.\n  Read 1 file\n", "● Changed a.zig   +1 -1\n", "two", "\n\n● no answer   The model stopped.\n", "\n  took 31s\n" }) |t| at = (std.mem.indexOfPos(u8, got, at, t) orelse return error.TestUnexpectedResult) + t.len;
    // in the chat's place, and the chat again; what comes meanwhile is in both
    const T = struct {
        fn shows(k: *Dock, t: []const u8) bool {
            k.o.clearRetainingCapacity();
            k.show(.{ .mode = "auto", .alone = k.over != null, .whose = if (k.over != null) "Audit a.zig" else "" });
            return std.mem.indexOf(u8, k.o.items, t) != null;
        }
    };
    try std.testing.expect(T.shows(&d, "own words"));
    d.turnTo(&p.sheet);
    try std.testing.expect(T.shows(&d, "31s") and d.hidden and std.mem.indexOf(u8, d.o.items, "own words") == null);
    try std.testing.expect(std.mem.indexOf(u8, d.was.get(d.was.n - 1), "Audit a.zig") != null and std.mem.indexOf(u8, d.was.get(d.was.n - 2), "────") != null);
    try std.testing.expect(d.inPlace(d.h - 1) and d.inLine("", d.h - 2, 3) == null);
    d.turnTo(null);
    try std.testing.expect(T.shows(&d, "own words") and !d.hidden);
    // a job: its command, and whole lines of what it prints
    const j = try Pane.create(a, &d, &like);
    defer j.destroy();
    try j.command("make -j4\necho done");
    try j.printed("one\n10%\r50%\r\n");
    try j.printed("two\n");
    try j.disp.finished("4s");
    try std.testing.expectEqualStrings("  make -j4\n  echo done\n\n  one\n  50%\n  two\n\n  4s\n", Live.strip(&b, j.sheet.scr.b.items));
}
