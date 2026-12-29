//! json_fast.zig against std.json: the same value from the same text, and the same text back.
const std = @import("std");
const fuzz = @import("../../../tests/broken_input/fuzz.zig");
const fast = @import("json_fast.zig");
const Value = std.json.Value;

fn one(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const v = std.json.parseFromSliceLeaky(Value, a, in, .{});
    for ([_]anyerror!Value{ fast.parse(a, in), fast.view(a, in) }) |x| {
        if (x) |w| {
            const want = v catch return error.Invariant; // std refuses it
            if (!std.mem.eql(u8, try std.json.Stringify.valueAlloc(a, want, .{}), try std.json.Stringify.valueAlloc(a, w, .{}))) return error.Invariant;
        } else |_| if (v) |_| return error.Invariant else |_| {}
    }
    var out: std.Io.Writer.Allocating = .init(a);
    try fast.string(&out.writer, in);
    if (!std.mem.eql(u8, out.written(), try std.json.Stringify.valueAlloc(a, in, .{}))) return error.Invariant;
    if (v) |x| {
        out.clearRetainingCapacity();
        try fast.value(&out.writer, x);
        if (!std.mem.eql(u8, out.written(), try std.json.Stringify.valueAlloc(a, x, .{}))) return error.Invariant;
    } else |_| {}
    _ = @import("json_deep.zig").arguments(in);
}

test "fuzz: json_fast says what std.json says" {
    const words = [_][]const u8{ "\"", "\\", "\\u00e9", "\\ud83d\\ude00", "\\ud83d", "\\udc00", "\\u0000", "\\n", "\\x", "-", "0", "-0", "01", "1e5", "1E+999", "1.", ".5", "123456789012345678", "1234567890123456789", "99999999999999999999", "true", "nul", "{", "}", "[", "]", ",", ":", "{\"a\":1,\"a\":2}", " ", "\t", "\n", "\x00", "\x1f", "\x7f", "\xff", "\xc3", "\u{e9}", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" };
    const seeds = [_][]const u8{
        "{\"id\":\"x\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"a long text with \\\"quotes\\\" and \\u00e9 and \u{e9} that goes past one vector and one more\"},\"finish_reason\":null}],\"n\":-12.5e3,\"ok\":true}",
        "[1,-2,0,3.25,\"\",\"\\\\\",{},[],null,false]",
    };
    try fuzz.run("json_fast", &seeds, .{ .iters = 1500, .json = true, .words = &words }, {}, one);
}
