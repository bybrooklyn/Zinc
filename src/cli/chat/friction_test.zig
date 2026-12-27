//! Recorded places where the model went round again, replayed with made-up names.
const std = @import("std");
const t = @import("coder_test.zig");
const Project = @import("../../tools/project.zig").Project;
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

const write = calls(&.{.{ "write_file", "{\\\"path\\\":\\\"shapes.js\\\",\\\"content\\\":\\\"new text\\\\n\\\"}" }});
const read_js = calls(&.{.{ "read_file", "{\\\"path\\\":\\\"shapes.js\\\"}" }});
const path_only = calls(&.{.{ "write_file", "{\\\"path\\\":\\\"shapes.js\\\"}" }});

test "friction: a refused write_file is written by its path after the file was read, once" {
    var g: t.Rig = undefined;
    try g.init(&.{ write, path_only, read_js, path_only, path_only, says("ok") });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "shapes.js", .data = "old text\n" });
    g.answers = &.{"y"};
    try g.c.send("rewrite it");
    try testing.expectEqualStrings("new text\n", try g.file("shapes.js"));
    const seen = g.s.seen.items;
    try t.has(seen[1], "shapes.js exists, and is not yours. For a script of your own take another name, or /tmp. To change it use edit_file; to replace it, read all of it, then write_file with only the path writes the text you just sent.");
    try t.has(seen[2], "Not written yet: read all of shapes.js first, then write_file with only the path.");
    try t.has(seen[4], "Wrote shapes.js, 1 line.");
    try t.has(seen[5], "content is missing");
    try t.has(g.out.written(), "- old text");
}

test "friction: the kept text goes at the next message" {
    var g: t.Rig = undefined;
    try g.init(&.{ write, says("ok"), read_js, path_only, says("ok") });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "shapes.js", .data = "old text\n" });
    try g.c.send("one");
    try g.c.send("two");
    try t.has(last(&g), "content is missing");
    try testing.expectEqualStrings("old text\n", try g.file("shapes.js"));
}

test "friction: the kept text goes when the file is edited instead" {
    const edit = comptime calls(&.{.{ "edit_file", "{\\\"path\\\":\\\"shapes.js\\\",\\\"old\\\":\\\"old\\\",\\\"new\\\":\\\"own\\\"}" }});
    var g: t.Rig = undefined;
    try g.init(&.{ write, read_js, edit, path_only, says("ok") });
    defer g.deinit();
    try g.tmp.dir.writeFile(io, .{ .sub_path = "shapes.js", .data = "old text\n" });
    g.answers = &.{"y"};
    try g.c.send("one");
    try testing.expectEqualStrings("own text\n", try g.file("shapes.js"));
    try t.has(last(&g), "content is missing");
}

test "friction: the kept text never goes over a file that changed after the read" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try Project.onHeap(testing.allocator, io, try tmp.dir.realPathFileAlloc(io, ".", a));
    defer p.free();
    p.keeps = true;
    try tmp.dir.writeFile(io, .{ .sub_path = "shapes.js", .data = "old\n" });
    try testing.expect((try p.planWrite(a, "shapes.js", "new\n")) == .no);
    try testing.expect((try p.keptFor(a, "other.js")) == .none);
    _ = try p.read(a, "shapes.js", 0, 100);
    try tmp.dir.writeFile(io, .{ .sub_path = "shapes.js", .data = "the user's own\n" });
    try testing.expect((try p.keptFor(a, "shapes.js")) == .unread);
    _ = try p.read(a, "shapes.js", 0, 100);
    try testing.expectEqualStrings("new\n", (try p.keptFor(a, "./shapes.js")).text);
    try testing.expect((try p.keptFor(a, "shapes.js")) == .none);
}
