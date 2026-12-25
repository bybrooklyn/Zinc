//! Why Zinc's own server did not start, in its own words.
const std = @import("std");
const Who = @import("who.zig").Who;

/// Why it did not start, as the server said it last: ready to stand behind "Qwen4 did not start".
pub fn why(a: std.mem.Allocator, w: *Who) []const u8 {
    const p = std.fmt.allocPrint(a, "{s}/serve.log", .{w.data}) catch return "";
    return reason(std.Io.Dir.cwd().readFileAlloc(w.io, p, a, .limited(4 << 20)) catch "");
}

/// "Qwen4 35B did not start: ..." with the server's own reason, `said`.
pub fn sentence(a: std.mem.Allocator, name: []const u8, said: []const u8) ![]const u8 {
    const no = "not started, ";
    if (std.mem.startsWith(u8, said, no)) return std.fmt.allocPrint(a, "{s} did not start, {s}", .{ name, said[no.len..] });
    if (said.len > 0) return std.fmt.allocPrint(a, "{s} did not start: {s}", .{ name, said });
    return std.fmt.allocPrint(a, "{s} did not start. zn doctor looks for the reason.", .{name});
}

pub fn reason(log: []const u8) []const u8 {
    var last: []const u8 = "";
    var it = std.mem.tokenizeAny(u8, log, "\r\n");
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t");
        if (l.len > 0 and raw[0] != ' ' and !std.mem.startsWith(u8, l, "zn-serve: starting")) last = l;
    }
    for ([_][]const u8{ "zn serve: ", "zn: ", "error: " }) |x| if (std.mem.startsWith(u8, last, x)) {
        last = last[x.len..];
    };
    return last;
}

test "own_start: the reason is the server's last word, and none when it said nothing" {
    const t = std.testing;
    try t.expectEqualStrings("not started, so that your Mac does not have to swap: 3.7 GB of memory is free", reason("zn-serve: starting /x/zn [serve] [--port] [8080]\nzn: not started, so that your Mac does not have to swap: 3.7 GB of memory is free\n\n"));
    try t.expectEqualStrings("package '/m' is not verified", reason("zn-serve: starting /x/zn\nzn serve: package '/m' is not verified"));
    try t.expectEqualStrings("", reason("zn-serve: starting /x/zn [serve]\n"));
    try t.expectEqualStrings("There is no model yet.", reason("zn-serve: starting /x/zn\nThere is no model yet.\n  zn setup    get it\n  zn doctor   check this computer\n")); // (what to do about it stands under it)
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    try t.expectEqualStrings("Qwen4 did not start, so that your Mac does not have to swap", try sentence(ar.allocator(), "Qwen4", "not started, so that your Mac does not have to swap"));
    try t.expectEqualStrings("Qwen4 did not start: port 8080 is taken", try sentence(ar.allocator(), "Qwen4", "port 8080 is taken"));
}
