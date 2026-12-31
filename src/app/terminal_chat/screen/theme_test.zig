const std = @import("std");
const theme = @import("theme.zig");

test "theme: a chat that is told to end as it begins leaves none of the terminal's answers for the shell" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: no pty
    const T = @import("../../../operating_systems/shutdown_test.zig");
    const shutdown = @import("../../../operating_systems/shutdown.zig");
    const term = @import("term.zig");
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

test "chat theme: a code word can be read in both colour depths, and has no tone with 16 colours or no background" {
    const T = struct {
        fn light(c: [3]u8) f64 {
            var s: f64 = 0;
            for (c, [_]f64{ 0.2126, 0.7152, 0.0722 }) |x, k| {
                const v = @as(f64, @floatFromInt(x)) / 255;
                s += k * if (v <= 0.03928) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
            }
            return s;
        }
    };
    for ([_][3]u8{ .{ 0, 0, 0 }, .{ 40, 42, 54 }, .{ 255, 255, 255 }, .{ 250, 248, 240 } }) |bg| for ([_]bool{ true, false }) |full| {
        var t = theme.from(bg, full);
        var it = std.mem.splitBackwardsScalar(u8, std.mem.trimEnd(u8, t.code_word.seq(), "m"), ';');
        var c: [3]u8 = undefined;
        if (full) {
            for ([_]usize{ 2, 1, 0 }) |k| c[k] = try std.fmt.parseInt(u8, it.next().?, 10);
        } else { // the 6x6x6 cube from 16: 0, then 95 and steps of 40
            const n = try std.fmt.parseInt(u8, it.next().?, 10) - 16;
            for (&c, [_]u8{ n / 36, n / 6 % 6, n % 6 }) |*o, v| o.* = if (v == 0) 0 else 55 + 40 * v;
        }
        const a = T.light(c);
        const b = T.light(bg);
        try std.testing.expect((@max(a, b) + 0.05) / (@min(a, b) + 0.05) >= 4.5);
        t.limit(true);
        try std.testing.expectEqualStrings("", t.code_word.seq());
    };
    try std.testing.expectEqualStrings("", (theme.Theme{}).code_word.seq());
}
