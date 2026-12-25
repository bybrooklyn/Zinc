//! /clear empties the screen and /undo brings back what stood there, against a scripted server.
const std = @import("std");
const rig = @import("coder_test.zig");
const theme = @import("theme.zig");
const Dock = @import("dock.zig").Dock;
const Screen = @import("screen.zig").Screen;
const testing = std.testing;
const io = testing.io;
const a = testing.allocator;

const win = @import("builtin").os.tag == .windows;

/// A chat whose text goes to a screen of its own that nobody sees.
const Seen = struct {
    g: rig.Rig,
    d: Dock,
    th: theme.Theme,

    fn init(s: *Seen, replies: []const []const u8) !void {
        try s.g.init(replies);
        s.th = .{};
        s.d = .{ .gpa = a, .io = io, .fd = -1, .scr = .{ .gpa = a, .th = &s.th } };
        s.d.start();
        s.d.far = true; // (what is for the terminal stays where the test can read it)
        s.g.k.mode = .auto;
        const c = &s.g.c;
        c.disp.dock(&s.d.w, &s.th);
        c.disp.flows = true;
        c.disp.turn = .{ .ctx = s, .f = leaf };
        c.log = &s.d.w;
    }

    fn leaf(ctx: *anyopaque, x: ?Screen) ?Screen {
        const s: *Seen = @ptrCast(@alignCast(ctx));
        s.d.lock();
        defer s.d.unlock();
        return s.d.swap(x);
    }

    fn deinit(s: *Seen) void {
        s.g.c.back.unpage();
        s.g.c.disp.turn = null;
        s.g.c.disp.undock(&s.g.out.writer);
        s.g.c.log = &s.g.out.writer;
        s.d.stop();
        s.g.deinit();
    }

    fn says(s: *Seen) []const u8 {
        s.g.c.log.flush() catch {};
        return s.d.scr.?.b.items;
    }

    /// As the box does it.
    fn types(s: *Seen, l: []const u8) !void {
        try s.g.c.disp.sent(l);
        try testing.expect(try s.g.c.line(l));
    }
};

const make = rig.calls(&.{.{ "write_file", "{\\\"path\\\":\\\"a\\\",\\\"content\\\":\\\"1\\\"}" }});

test "/clear empties the screen; /undo after it brings the old chat back as it stood, its steps too" {
    if (win) return error.SkipZigTest;
    var s: Seen = undefined;
    try s.init(&.{ make, rig.says("one"), rig.says("two") });
    defer s.deinit();
    const c = &s.g.c;
    try s.types("make a");
    try s.types("/system");
    const was = try a.dupe(u8, s.says());
    defer a.free(was);
    try rig.has(was, "make a");
    try testing.expect(c.disp.steps.items.len == 1);
    const id = c.disp.steps.items[0].id;
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(a);
    const how = try c.disp.whole(a, id, &o);
    try testing.expect(how != .gone and o.items.len > 0);
    s.d.scr.?.top = 0; // (scrolled up: it comes back at its end)
    c.disp.pics.first = 0x100000; // two pictures of it
    c.disp.pics.n = 2;
    c.eng.remote.last.context = 3001; // as the server counted it
    c.disp.seedMeters(3001, c.eng.remote.n_ctx, 0);

    try s.types("/clear");
    const new = s.says();
    try rig.has(new, "New chat. /undo brings the last one back.");
    for ([_][]const u8{ "make a", "Created", "/clear", "/system" }) |no| try testing.expect(std.mem.indexOf(u8, new, no) == null);
    try testing.expect(c.disp.steps.items.len == 0 and c.disp.pics.n == 0 and c.disp.ctx_used == 0);
    try testing.expect(std.mem.indexOf(u8, s.d.past.items, "a=d") == null); // they are still wanted

    try s.types("/clear"); // nothing in it: the old one stays where it is
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, s.says(), "New chat. /undo brings the last one back."));
    try s.types("go on");
    try rig.has(s.says(), "two");
    try s.types("/undo"); // that message
    try rig.has(s.says(), "Took back: \"go on\"");
    try s.types("/undo");
    try testing.expectEqualStrings(was, s.says());
    try testing.expect(s.d.scr.?.top == null and s.d.scr.?.width == s.d.cols);
    try testing.expect(c.disp.pics.n == 2 and c.disp.pics.first == 0x100000);
    try testing.expect(c.disp.ctx_used == 3001 and c.eng.remote.last.context == 3001);
    o.clearRetainingCapacity();
    try testing.expect(try c.disp.whole(a, id, &o) == how and o.items.len > 0);
    try s.types("/undo"); // and on in the old one
    try rig.has(s.says(), "Took back: \"make a\"");
}

test "/clear: a window of another width meanwhile, and a chat that nobody goes back to" {
    if (win) return error.SkipZigTest;
    var s: Seen = undefined;
    try s.init(&.{ rig.says("a line of words that is as long as it takes to be more than one in a narrow window"), rig.says("two") });
    defer s.deinit();
    const c = &s.g.c;
    try s.types("one");
    try s.types("/clear");
    s.d.cols = 40;
    s.d.scr.?.resize(40) catch unreachable;
    try s.types("/undo");
    try testing.expectEqual(@as(usize, 40), s.d.scr.?.width);
    for (s.d.scr.?.rows.items) |r| try testing.expect(@import("text.zig").width(s.d.scr.?.b.items[r.from..r.to]) <= 60); // (with its colours)
    c.disp.pics.first = 0x100000;
    c.disp.pics.n = 2;
    try s.types("/clear");
    s.d.past.clearRetainingCapacity();
    c.newConversation(); // (another chat is opened)
    try c.log.flush();
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, s.d.past.items, "a=d"));
    try testing.expect(c.back.past == null);
}
