//! For tests that fail only on other machines: a release build's error trace names no line, so the claim does.
const std = @import("std");

pub fn expect(at: std.builtin.SourceLocation, ok: bool) !void {
    if (ok) return;
    std.debug.print("{s}:{d}: this does not hold\n", .{ at.file, at.line });
    return error.TestUnexpectedResult;
}
