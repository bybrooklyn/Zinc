//! A new chat opens with the name, big: five rows that fill in from the left once (screen.zig
//! `wipe`), then one line with the model and the folder. A small or narrow window has the usual line.
const std = @import("std");
const Chat = @import("../repl.zig").Chat;
const Screen = @import("../screen/screen.zig").Screen;
const info = @import("../who_answers/remote_info.zig");
const theme = @import("../screen/theme.zig");
const text = @import("../screen/text.zig");
const wrap = @import("../screen/wrap.zig");

const art = [5][]const u8{
    "███████ ██ ██   ██  ██████",
    "    ██  ██ ███  ██ ██     ",
    "  ██    ██ ██ █ ██ ██     ",
    " ██     ██ ██  ███ ██     ",
    "███████ ██ ██   ██  ██████",
};
const wide = 26 + 2; // with the margin
const ms = 350; // to fill in

/// The columns that show, `t` ms after the first picture; all of them in the end.
pub fn shown(t: i64) usize {
    return if (t >= ms) Screen.filled else @intCast(@divTrunc(@max(t, 0) * wide, ms));
}

/// White to sand; darker shades of it on a light ground. An unknown ground keeps its own ink on top.
fn ink(th: *const theme.Theme, row: usize, b: *[24]u8) []const u8 {
    if (th.few) return "";
    const light = if (th.bg) |g| @as(u32, g[0]) + g[1] + g[2] > 384 else false;
    if (row == 0 and th.bg == null) return "";
    const rgb = ([2][5][3]u8{
        .{ .{ 255, 255, 255 }, .{ 243, 234, 210 }, .{ 230, 213, 168 }, .{ 217, 194, 143 }, .{ 184, 155, 94 } },
        .{ .{ 60, 50, 30 }, .{ 85, 68, 35 }, .{ 105, 84, 40 }, .{ 125, 100, 48 }, .{ 140, 114, 56 } },
    })[@intFromBool(light)][row];
    const near = ([2][5]u8{ .{ 231, 230, 187, 180, 137 }, .{ 236, 58, 94, 94, 137 } })[@intFromBool(light)][row];
    return (if (th.full) std.fmt.bufPrint(b, "\x1b[38;2;{d};{d};{d}m", .{ rgb[0], rgb[1], rgb[2] }) else std.fmt.bufPrint(b, "\x1b[38;5;{d}m", .{near})) catch "";
}

pub fn write(w: *std.Io.Writer, th: *const theme.Theme, color: bool, under: []const u8, cols: usize) !void {
    const dim, const off = if (color) .{ theme.dim, theme.reset } else .{ "", "" };
    try w.writeAll("\n" ++ Screen.block ++ "w\x07");
    for (art, 0..) |row, i| {
        var b: [24]u8 = undefined;
        try w.print("  {s}{s}{s}\n", .{ if (color) ink(th, i, &b) else "", row, off });
    }
    var cut: [700]u8 = undefined;
    try w.print("\n  {s}{f}{s}\n", .{ dim, text.safe(wrap.truncate(&cut, under, cols -| 4)), off });
}

/// "Qwen4, on this computer   ~/code/app"; the folder alone when nobody answers.
fn line(c: *Chat, b: *[640]u8) []const u8 {
    var w: std.Io.Writer = .fixed(b);
    if (c.eng == .remote) if (c.eng.remote.who) |who| {
        const name = if (who.label().len > 0) who.label() else who.ownName();
        if (c.eng.remote.far()) |x| {
            w.print("{f}", .{text.safe(name)}) catch {};
            if (!x.far()) w.writeAll(", on this computer") catch {} else w.print(", through {f}", .{text.safe(x.entry.name)}) catch {};
        } else if (c.eng.remote.port != 0 or c.own_start != .no) w.print("{f}, on {s}", .{ text.safe(name), @import("../who_answers/other_pc.zig").place(who) }) catch {};
    };
    if (c.coder) |k| {
        var p: [600]u8 = undefined;
        w.print("{s}{f}", .{ if (w.end > 0) "   " else "", text.safe(info.short(&p, k.project.root)) }) catch {};
    }
    return w.buffered();
}

/// False: not here (no screen of its own, a small window, a chat that goes on).
pub fn open(c: *Chat) !bool {
    const d = c.disp.crew.dock orelse return false;
    if (d.cols < wide + 4 or d.rows < 20 or c.convo.msgs.items.len > 0 or c.returns.len > 0) return false;
    var b: [640]u8 = undefined;
    try write(c.log, c.disp.th, c.disp.color, line(c, &b), d.cols);
    try c.log.flush();
    c.disp.last = .note;
    return true;
}

test "logo: it fills in under half a second, with the colours, one line under it" {
    const t = std.testing;
    var s: Screen = .{ .gpa = t.allocator, .width = 60 };
    defer s.deinit();
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const th: theme.Theme = .{ .full = true, .bg = .{ 0, 0, 0 } };
    try write(&out.writer, &th, true, "Qwen4, on this computer   ~/proj", 60);
    try t.expect(std.mem.indexOf(u8, out.written(), "38;2;184;155;94m") != null);
    var past: std.ArrayList(u8) = .empty;
    defer past.deinit(t.allocator);
    try s.add(out.written(), &past);
    try t.expectEqual(@as(usize, 0), s.wipe);
    try t.expect(shown(0) == 0 and shown(175) == 14 and shown(ms) == Screen.filled and ms < 500);
}
