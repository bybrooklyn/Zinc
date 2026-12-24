//! Every colour has its name in theme.zig and nowhere else a number, so that the look is one table.
const std = @import("std");

/// They hold colours as data: the terminal's own (cells.zig), and a picture's name in its cells.
const free = [_][]const u8{ "cli/chat/theme.zig", "cli/chat/cells.zig" };

test "theme: no colour is written by its number outside of theme.zig" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var src = std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true }) catch return error.SkipZigTest; // (run elsewhere)
    defer src.close(io);
    var it = try src.walk(a);
    defer it.deinit();
    var files: usize = 0;
    var bad: usize = 0;
    next: while (try it.next(io)) |x| {
        if (x.kind != .file or !std.mem.endsWith(u8, x.path, ".zig") or std.mem.endsWith(u8, x.path, "_test.zig")) continue;
        for (free) |f| if (std.mem.eql(u8, x.path, f)) continue :next;
        const all = try src.readFileAlloc(io, x.path, a, .limited(4 << 20));
        defer a.free(all);
        files += 1;
        const code = all[0 .. std.mem.indexOf(u8, all, "\ntest \"") orelse all.len];
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, code, i, "\\x1b[")) |at| {
            i = at + 5;
            const n = std.mem.indexOfNone(u8, code[i..], "0123456789;") orelse break;
            if (code[i + n] != 'm' or n == 0 or std.mem.eql(u8, code[i..][0..n], "0")) continue; // (all off is no colour)
            std.debug.print("src/{s}:{d}: \\x1b[{s}m has no name (theme.zig)\n", .{ x.path, std.mem.count(u8, code[0..at], "\n") + 1, code[i..][0..n] });
            bad += 1;
        }
    }
    try std.testing.expect(files > 100);
    try std.testing.expectEqual(@as(usize, 0), bad);
}
