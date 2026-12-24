//! What /retry and /undo do after a request that broke (repl.zig, `Failed`).
const std = @import("std");
const win = @import("builtin").os.tag == .windows;
const Store = @import("../../server/conv_store.zig").Store;
const saved = @import("saved.zig");
const rig = @import("coder_test.zig");
const Rig = rig.Rig;
const says = rig.says;
const testing = std.testing;
const io = testing.io;

const write = struct {
    fn f(comptime path: []const u8, comptime text: []const u8) []const u8 {
        return rig.calls(&.{.{ "write_file", "{\\\"path\\\":\\\"" ++ path ++ "\\\",\\\"content\\\":\\\"" ++ text ++ "\\\"}" }});
    }
}.f;
const refused = "HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\n\r\n{\"error\":{\"message\":\"no such thing\"}}";

fn start(g: *Rig, replies: []const []const u8) !void {
    if (win) return error.SkipZigTest;
    try g.init(replies);
    g.k.mode = .auto;
}

fn has(s: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, s, part) == null) {
        std.debug.print("no \"{s}\" in: {s}\n", .{ part, s });
        return error.TestExpectedEqual;
    }
}

test "retry: a message the server went away over is asked again, and the exchange before it stays" {
    var g: Rig = undefined;
    try start(&g, &.{ comptime write("a", "1"), says("one"), "gone", says("because") });
    defer g.deinit();
    try g.c.send("make a");
    try testing.expect(try g.c.line("why?"));
    try has(g.out.written(), "/retry asks again");
    try testing.expect(try g.c.line("/retry"));
    try testing.expectEqualStrings("1", try g.file("a"));
    try has(g.s.seen.items[3], "why?");
    try testing.expectEqualStrings("because", g.c.convo.last().?.content);
    try testing.expectEqual(@as(usize, 6), g.c.convo.msgs.items.len);
    try testing.expect(try g.c.line("/undo")); // that exchange alone
    try testing.expectEqualStrings("1", try g.file("a"));
}

test "retry: after a drop in the middle it goes on, and what was done stays" {
    var g: Rig = undefined;
    const cut = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: {\"choices\":[{\"delta\":{\"content\":\"Now I\"}}]}\n\n";
    try start(&g, &.{ comptime write("a", "1"), comptime write("b", "2"), cut, comptime write("c", "3"), says("done") });
    defer g.deinit();
    try testing.expect(try g.c.line("make all"));
    try has(g.out.written(), "cut off in the middle");
    try testing.expect(try g.c.line("/retry"));
    for ([_][]const u8{ "a", "b", "c" }, [_][]const u8{ "1", "2", "3" }) |f, t| try testing.expectEqualStrings(t, try g.file(f));
    try has(g.s.seen.items[3], "Created b, 1 line.");
    try testing.expect(try g.c.line("/undo")); // it is one exchange
    for ([_][]const u8{ "a", "b", "c" }) |f| try testing.expectError(error.FileNotFound, g.file(f));
    try testing.expectEqual(@as(usize, 0), g.c.convo.msgs.items.len);
}

test "retry: a finished exchange that is tried anew comes back whole when nothing answers" {
    var g: Rig = undefined;
    try start(&g, &.{ comptime write("a", "1"), says("one"), "gone", comptime write("b", "2"), says("two") });
    defer g.deinit();
    try g.c.send("make it");
    try testing.expect(try g.c.line("/retry"));
    try testing.expectEqualStrings("1", try g.file("a"));
    try testing.expectEqualStrings("one", g.c.convo.last().?.content);
    try testing.expect(try g.c.line("/retry")); // and now it is there
    try testing.expectError(error.FileNotFound, g.file("a"));
    try testing.expectEqualStrings("2", try g.file("b"));
}

test "retry: a refused message is out of the next one's way; /retry sends it, /undo drops only it" {
    var g: Rig = undefined;
    try start(&g, &.{ comptime write("a", "1"), says("one"), refused, says("two"), refused, says("again"), refused });
    defer g.deinit();
    try g.c.send("make a");
    try testing.expect(try g.c.line("first try"));
    try testing.expect(try g.c.line("something else"));
    try testing.expect(std.mem.indexOf(u8, g.s.seen.items[3], "first try") == null);
    try testing.expect(try g.c.line("second try") and try g.c.line("/retry"));
    try has(g.s.seen.items[5], "second try");
    try testing.expectEqualStrings("again", g.c.convo.last().?.content);
    try testing.expect(try g.c.line("third try"));
    const n = g.c.convo.msgs.items.len;
    try testing.expect(try g.c.line("/undo"));
    try has(g.out.written(), "Took back: \"third try\"");
    try testing.expectEqual(n, g.c.convo.msgs.items.len);
    try testing.expectEqualStrings("1", try g.file("a"));
}

test "retry: an exchange that broke off in a chat before this one goes on, and nothing of it goes" {
    var g: Rig = undefined;
    try start(&g, &.{ comptime write("a", "1"), "gone", says("so it does") });
    defer g.deinit();
    var t = testing.tmpDir(.{});
    defer t.cleanup();
    var st: Store = .{ .io = io, .dir = try t.dir.realPathFileAlloc(io, ".", g.ar.allocator()), .sync = false };
    defer while (st.settling.load(.acquire)) std.Thread.yield() catch {};
    g.c.store = &st;
    try testing.expect(try g.c.line("make a"));
    const id = try g.ar.allocator().dupe(u8, g.c.conv_id.?);
    try saved.resumeFrom(&g.c, id);
    try testing.expect(try g.c.line("/retry"));
    try testing.expectEqualStrings("1", try g.file("a"));
    try has(g.s.seen.items[2], "\"go on\"");
}
