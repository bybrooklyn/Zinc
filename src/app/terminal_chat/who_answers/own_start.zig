//! Why Zinc's own server did not start, in its own words.
const std = @import("std");

/// "Qwen4 35B did not start: ..." with the server's own reason, `said`.
pub fn sentence(a: std.mem.Allocator, name: []const u8, said: []const u8) ![]const u8 {
    const no = "not started, ";
    const s = std.mem.trimEnd(u8, said, ". \n"); // (more is said behind it)
    if (std.mem.startsWith(u8, s, no)) return std.fmt.allocPrint(a, "{s} did not start, {s}.", .{ name, s[no.len..] });
    if (s.len > 0) return std.fmt.allocPrint(a, "{s} did not start: {s}.", .{ name, s });
    return std.fmt.allocPrint(a, "{s} did not start. zn doctor looks for the reason.", .{name});
}

test "own_start: why it did not start is one sentence" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    try t.expectEqualStrings("Qwen4 did not start, so that your Mac does not have to swap.", try sentence(ar.allocator(), "Qwen4", "not started, so that your Mac does not have to swap"));
    try t.expectEqualStrings("Qwen4 did not start: port 8080 is taken.", try sentence(ar.allocator(), "Qwen4", "port 8080 is taken"));
    try t.expectEqualStrings("Qwen4 did not start. zn doctor looks for the reason.", try sentence(ar.allocator(), "Qwen4", ""));
}
