//! Recorded places where the model went round again, replayed with made-up names.
const std = @import("std");
const t = @import("coder_test.zig");
const testing = std.testing;
const io = testing.io;
const calls = t.calls;
const says = t.says;

fn long(a: std.mem.Allocator, g: *t.Rig, name: []const u8) !void {
    var s: std.ArrayList(u8) = .empty;
    for (1..3001) |i| try s.print(a, "value_{d} = compute_the_thing(previous, {d})\n", .{ i, i });
    try g.tmp.dir.writeFile(io, .{ .sub_path = name, .data = s.items });
}

fn last(g: *t.Rig) []const u8 {
    const m = g.c.convo.msgs.items;
    var i = m.len;
    while (i > 0) : (i -= 1) if (m[i - 1].role == .tool) return m[i - 1].content;
    return "";
}

test "friction: a cut read asked again gets a line, and the text again once the first is gone or the file changed" {
    const read = comptime calls(&.{.{ "read_file", "{\\\"path\\\":\\\"shapes.py\\\"}" }});
    const look = comptime calls(&.{.{ "search", "{\\\"pattern\\\":\\\"value_7 \\\"}" }});
    var g: t.Rig = undefined;
    try g.init(&.{ read, look, read, says("ok"), read, says("ok"), read, says("ok") });
    defer g.deinit();
    try long(g.ar.allocator(), &g, "shapes.py");
    try g.c.send("look");
    try t.has(last(&g), "shapes.py, lines 1-");
    try t.has(last(&g), ": the same as your read above, which you still have; the file has not changed.\n[more: read_file shapes.py:");
    try testing.expect(last(&g).len < 300);
    for (g.c.convo.msgs.items) |*m| if (m.role == .tool and m.content.len > 1000) {
        m.near = "shapes.py, lines 1-9 of 3000:\n[taken out]";
    };
    try g.c.send("again"); // trim.zig took the first one out of what is sent
    try testing.expect(last(&g).len > 1000);
    try g.tmp.dir.writeFile(io, .{ .sub_path = "shapes.py", .data = "short = 1\n" });
    try g.c.send("and now");
    try t.has(last(&g), "short = 1");
}
