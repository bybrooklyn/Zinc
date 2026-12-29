//! Every colour has its name in theme.zig and nowhere else a number, so that the look is one table.
const std = @import("std");

/// They hold colours as data: the terminal's own (cells.zig), and a picture's name in its cells.
const free = [_][]const u8{ "app/terminal_chat/screen/theme.zig", "app/terminal_chat/screen/cells.zig" };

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
        for (free) |f| if (std.mem.endsWith(u8, f, std.fs.path.basename(x.path))) continue :next;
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

test "theme: a chat that is told to end as it begins leaves none of the terminal's answers for the shell" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: no pty
    const T = @import("../../../operating_systems/shutdown_test.zig");
    const shutdown = @import("../../../operating_systems/shutdown.zig");
    const term = @import("term.zig");
    const theme = @import("theme.zig");
    const c = std.c;
    const p = T.Pty.open() orelse return error.SkipZigTest;
    defer p.close();
    const pid = c.fork();
    if (pid == 0) {
        _ = c.dup2(p.s, 0);
        const S = struct {
            fn soon() void {
                std.Io.sleep(std.testing.io, .fromMilliseconds(40), .awake) catch {};
                shutdown.request();
            }
        };
        const th = std.Thread.spawn(.{}, S.soon, .{}) catch c._exit(2);
        var out: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
        var raw = term.Raw.enter(0, &out.writer) catch c._exit(2);
        var keys: std.ArrayList(u8) = .empty;
        const t = theme.ask(std.heap.page_allocator, &out.writer, &keys);
        if (t.bg == null or term.moreInput(0)) c._exit(3);
        th.join();
        const n = out.written().len; // and asked nothing at all once it is known
        _ = theme.ask(std.heap.page_allocator, &out.writer, &keys);
        if (out.written().len != n) c._exit(4);
        raw.leave();
        c._exit(0);
    }
    try std.testing.expect(pid > 0);
    std.Io.sleep(std.testing.io, .fromMilliseconds(150), .awake) catch {};
    const answer = "\x1b]11;rgb:1515/1616/1b1b\x1b\\\x1b[?62;c";
    _ = c.write(p.m, answer, answer.len);
    try std.testing.expectEqual(@as(?u8, 0), T.waitExit(pid, 4000));
}
