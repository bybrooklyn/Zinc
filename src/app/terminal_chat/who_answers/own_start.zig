//! Why Zinc's own server did not start, in its own words.
const std = @import("std");

/// "Qwen4 35B did not start: ..." with the server's own reason, `said`.
pub fn sentence(a: std.mem.Allocator, name: []const u8, said: []const u8) ![]const u8 {
    const no = "not started, ";
    const s = std.mem.trimEnd(u8, said, ". \n"); // (more is said behind it)
    if (std.mem.startsWith(u8, s, no)) return std.fmt.allocPrint(a, "{s} did not start, {s}.", .{ name, s[no.len..] });
    if (s.len > 0) return std.fmt.allocPrint(a, "{s} did not start: {s}.", .{ name, s });
    return std.fmt.allocPrint(a, "{s} did not start: no reason was reported. Its server log (serve.log) has the last lines.", .{name});
}
