//! Where a stored chat is from: its folder, and who began it (saved.zig).
const std = @import("std");
const win = @import("builtin").os.tag == .windows;
const t = std.testing;
const io = t.io;
const rig = @import("../coding/coder_test.zig");
const says = rig.says;
const has = rig.has;
const Store = @import("../../../server/chat_history/conv_store.zig").Store;
const Pen = @import("../../../operating_systems/pen.zig").Pen;
const saved = @import("saved.zig");
const last = @import("last.zig");

const Set = struct {
    g: rig.Rig,
    tmp: t.TmpDir,
    st: Store,
    pen: Pen,

    fn init(s: *Set, replies: []const []const u8) !void {
        try s.g.init(replies);
        s.tmp = t.tmpDir(.{});
        const dir = try s.tmp.dir.realPathFileAlloc(io, ".", s.g.ar.allocator());
        s.pen = .{ .gpa = t.allocator, .io = io };
        s.st = .{ .io = io, .dir = dir, .sync = false, .pen = &s.pen };
        s.g.k.project.undo.pen = &s.pen;
        s.g.c.store = &s.st;
        s.g.c.last_file = try std.fs.path.join(s.g.ar.allocator(), &.{ dir, "last.json" });
    }
    fn deinit(s: *Set) void {
        s.g.deinit();
        s.pen.end();
        s.tmp.cleanup();
    }
    fn new(s: *Set) []const u8 {
        const n = s.g.out.written();
        defer s.g.out.clearRetainingCapacity();
        return s.g.ar.allocator().dupe(u8, n) catch "";
    }
};

test "saved: a chat from another folder says so, to the user once and to the model" {
    var s: Set = undefined;
    try s.init(&.{ says("one"), says("two"), says("three") });
    defer s.deinit();
    const c = &s.g.c;
    const a = s.g.ar.allocator();
    try c.send("first");
    const id = try a.dupe(u8, c.conv_id.?);
    try saved.resumeFrom(c, id); // here: not a word
    try t.expectEqualStrings("", c.returns);
    try t.expectEqual(@as(usize, 2), c.convo.msgs.items.len);

    try s.st.place(a, id, "/w/shop", .user);
    try saved.resumeFrom(c, id);
    try has(c.returns, "This chat is from /w/shop, and goes on in ");
    try has(c.returns, " now.");
    try t.expectEqualStrings("", c.convo.last().?.said()); // nobody typed it
    try c.send("go on");
    const sent = s.g.s.seen.items[1];
    for ([_][]const u8{ "It goes on in another folder: ", "The files you read and changed before are in /w/shop." }) |p| try has(sent, p);
    try saved.resumeFrom(c, id); // it belongs here from now on
    try t.expectEqualStrings("", c.returns);
    try c.send("and on");
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, s.g.s.seen.items[2], "another folder"));
}

test "saved: a chat that searched its own files has no text from the web when it goes on; one that opened a page has" {
    if (win) return error.SkipZigTest;
    var s: Set = undefined;
    try s.init(&.{ comptime rig.calls(&.{.{ "search", "{\\\"pattern\\\":\\\"one\\\"}" }}), says("there") });
    defer s.deinit();
    const c = &s.g.c;
    const a = s.g.ar.allocator();
    try s.g.tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    try c.send("where is one?");
    try t.expect(!s.g.r.web and !s.g.k.web);
    try saved.resumeFrom(c, try a.dupe(u8, c.conv_id.?));
    try t.expect(!s.g.r.web and !s.g.k.web);
    // (as an older Zinc stored it: the tool's name alone says so)
    for ([_][]const u8{ "fetch_url", "mcp__x__y" }) |n| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, try std.fmt.allocPrint(a, "{{\"id\":\"m9\",\"role\":\"assistant\",\"content\":\"x\",\"tools\":[{{\"name\":\"{s}\"}}]}}", .{n}), .{});
        try s.st.putMsg(a, c.conv_id.?, v);
        try saved.resumeFrom(c, try a.dupe(u8, c.conv_id.?));
        try t.expect(s.g.r.web);
    }
}

test "saved: a script's chat is not the folder's last one; /history has it, this folder's chats first" {
    var s: Set = undefined;
    try s.init(&.{ says("one"), says("two"), says("three") });
    defer s.deinit();
    const c = &s.g.c;
    const a = s.g.ar.allocator();
    const root = s.g.k.project.root;
    try c.send("mine");
    const mine = try a.dupe(u8, c.conv_id.?);
    c.newConversation();
    try c.convo.clear();
    c.by = .script;
    try c.send("from a script");
    const theirs = try a.dupe(u8, c.conv_id.?);
    s.st.rest();
    try t.expectEqualStrings(mine, (try last.of(a, io, c.last_file, root)).?);
    c.by = .user;
    c.newConversation();
    const old = try s.st.create(a, "of another folder"); // from before chats had one: last.json knows
    try s.st.putMsg(a, old, try @import("../../../server/chat_history/conv_store.zig").message(a, "m1", "user", "hi"));
    try last.note(a, io, c.last_file, "/w/shop", old);
    _ = s.new();
    try t.expect(try c.line("/history"));
    const l = s.new();
    try has(l, "from a script (2 messages, by a script)");
    try has(l, "of another folder (1 messages, /w/shop)");
    try t.expect(std.mem.indexOf(u8, l, "mine").? < std.mem.indexOf(u8, l, "of another").?);
    try saved.resumeFrom(c, theirs);
    try t.expectEqualStrings("A script began this chat (zinc -p).", c.returns);
    try c.send("go on"); // now it is the user's
    s.st.rest();
    try t.expectEqualStrings(theirs, (try last.of(a, io, c.last_file, root)).?);
    try saved.resumeFrom(c, theirs);
    try t.expectEqualStrings("", c.returns);
}

/// A drive that does not answer for up to 3 s (a large copy on btrfs beside it, 2026-12-24).
const Drive = struct {
    var back: std.atomic.Value(bool) = .init(false);
    var ms: usize = 0;
    fn hangs(_: std.mem.Allocator, _: std.Io, _: []const u8, _: []const u8) anyerror!void {
        while (!back.load(.acquire) and ms < 3000) : (ms += 1) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
};

test "saved: while the drive hangs a message goes out, its step runs, and the next request, too; then all of it is there" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // (not seen to pass there yet)
    var s: Set = undefined;
    try s.init(&.{ rig.calls(&.{.{ "write_file", "{\\\"path\\\":\\\"new.txt\\\",\\\"content\\\":\\\"1\\\"}" }}), says("Done.") });
    defer s.deinit();
    const c = &s.g.c;
    const a = s.g.ar.allocator();
    s.g.k.mode = .auto;
    c.leave.on = true;
    Drive.back.store(false, .release);
    s.pen.give(Drive.hangs, "", "");
    try c.send("make it");
    const waited = Drive.ms;
    try t.expectEqual(@as(usize, 2), s.g.s.seen.items.len);
    try t.expectEqualStrings("1", try s.g.file("new.txt"));
    try t.expect(waited < 3000 and s.pen.todo.items.len > 3); // nothing of it could be written yet
    const id = try a.dupe(u8, c.conv_id.?);
    try t.expectError(error.FileNotFound, s.tmp.dir.access(io, try std.mem.concat(a, u8, &.{ id, ".jsonl" }), .{}));
    Drive.back.store(true, .release);
    s.st.rest();
    for ([_][]const u8{ ".jsonl", ".sent", ".open" }) |e| try s.tmp.dir.access(io, try std.mem.concat(a, u8, &.{ id, e }), .{});
    c.leave.finish(c);
    s.st.rest();
    try t.expectError(error.FileNotFound, s.tmp.dir.access(io, try std.mem.concat(a, u8, &.{ id, ".open" }), .{}));
    try saved.resumeFrom(c, id);
    try t.expectEqual(@as(usize, 4), c.convo.msgs.items.len);
    try t.expect(try c.line("/undo")); // its account was written, too
    try t.expectError(error.FileNotFound, s.g.file("new.txt"));
}
