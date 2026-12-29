//! The terminal's own progress bar (OSC 9;4): over the text in Ghostty and kitty, on the tab and in the
//! taskbar on Windows. How far Qwen4 is while it loads, that something goes on while a turn works, yellow
//! when a question waits, red when it stopped on an error. Only where it is known (kind.zig).
const std = @import("std");

pub const Look = union(enum) {
    none,
    share: u7, // per cent
    moves,
    waits,
    failed,
};

pub const leave = "\x1b]9;4;0;0\x1b\\";

/// Ghostty takes a bar away 15 s after the last word of it, kitty after 60: a program that is gone leaves
/// none behind. Said again in time also by a chat at rest, which looks every 10 s.
const again = 8_000;

pub const Bar = struct {
    on: bool = false,
    is: Look = .none, // as it stands there
    at: i64 = 0, // when it was said last
    trouble: bool = false, // it stopped on an error, and no key was pressed since

    /// What to write so that it shows `to`; null: nothing.
    pub fn news(b: *Bar, buf: *[32]u8, to: Look, now: i64) ?[]const u8 {
        if (!b.on) return null;
        if (std.meta.eql(to, b.is) and (to == .none or now - b.at < again)) return null;
        b.is = to;
        b.at = now;
        const state: u8, const part: u8 = switch (to) {
            .none => return leave,
            .share => |n| .{ 1, @min(n, 100) },
            .moves => .{ 3, 0 },
            .waits => .{ 4, 100 }, // (all of it: with nothing done yet it could not be seen)
            .failed => .{ 2, 100 },
        };
        return std.fmt.bufPrint(buf, "\x1b]9;4;{d};{d}\x1b\\", .{ state, part }) catch null;
    }

    /// Another program had the terminal: it is said anew.
    pub fn lost(b: *Bar) void {
        b.is = .none;
    }
};

test "the terminal's bar is written when it changes, and now and then, or the terminal takes it away" {
    const t = std.testing;
    var buf: [32]u8 = undefined;
    var b: Bar = .{};
    try t.expect(b.news(&buf, .moves, 0) == null); // an unknown terminal
    b.on = true;
    try t.expect(b.news(&buf, .none, 0) == null);
    try t.expectEqualStrings("\x1b]9;4;1;42\x1b\\", b.news(&buf, .{ .share = 42 }, 0).?);
    try t.expect(b.news(&buf, .{ .share = 42 }, 100) == null);
    try t.expectEqualStrings("\x1b]9;4;1;43\x1b\\", b.news(&buf, .{ .share = 43 }, 200).?);
    try t.expectEqualStrings("\x1b]9;4;3;0\x1b\\", b.news(&buf, .moves, 300).?);
    var n: usize = 0;
    var now: i64 = 300;
    var last: i64 = 300;
    while (now < 120_000) : (now += 80) if (b.news(&buf, .moves, now) != null) {
        try t.expect(now - last < 15_000);
        last = now;
        n += 1;
    };
    try t.expect(n > 7 and n < 20); // two minutes of work
    try t.expectEqualStrings("\x1b]9;4;4;100\x1b\\", b.news(&buf, .waits, now).?);
    try t.expectEqualStrings("\x1b]9;4;2;100\x1b\\", b.news(&buf, .failed, now).?);
    try t.expect(b.news(&buf, .failed, now + 10_000) != null); // (a chat at rest looks every 10 s)
    try t.expectEqualStrings(leave, b.news(&buf, .none, now).?);
    try t.expect(b.news(&buf, .none, now + 60_000) == null);
}
