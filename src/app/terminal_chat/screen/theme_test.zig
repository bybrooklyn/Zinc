const std = @import("std");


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
