const std = @import("std");
const testing = std.testing;
const rig = @import("coder_test.zig");
const writing = @import("writing.zig");
const Composer = @import("loop.zig").Composer;
const History = @import("history.zig").History;
const nowMs = @import("term.zig").nowMs;

const line = "please look at how the parser handles a quoted field and say what goes wrong ";
const words = line ++ line ++ line ++ line;
const head = "{\"n_predict\":0,\"zinc_typed\":true,";

fn done(r: *@import("remote.zig").Remote) !void {
    const t0 = nowMs();
    while (!r.writing.?.done.load(.acquire)) {
        try testing.expect(nowMs() - t0 < 5000);
        try std.Io.sleep(testing.io, .fromMilliseconds(5), .awake);
    }
}

test "writing: what is worth sending, and what never is" {
    try testing.expectEqualStrings(words[0 .. words.len - 1], writing.part(words ++ "unfinis").?);
    try testing.expectEqualStrings(words[0 .. words.len - 1], writing.part("  " ++ words).?);
    for ([_][]const u8{ "", "go on then ", "/review " ++ words, "!ls " ++ words, words ++ "@shot.png and", &@as([400]u8, @splat('x')) }) |s| try testing.expect(writing.part(s) == null);
}

test "writing: what is sent ahead is a start of the request that follows, and is not kept" {
    var g: rig.Rig = undefined;
    try g.init(&.{ rig.says(""), rig.says("ok") });
    defer g.deinit();
    try testing.expect(!g.r.mayType()); // a server that does not say it takes it
    g.r.takes_typed = true;
    try testing.expect(g.r.mayType());
    const part = writing.part(words ++ "unfin").?;
    try g.r.typed(&g.c.convo, part);
    try testing.expectEqual(@as(usize, 0), g.c.convo.msgs.items.len);
    try done(&g.r);
    try g.c.send(words ++ "unfinished");
    try testing.expect(g.r.writing == null);
    const x = g.s.seen.items[0];
    try testing.expect(std.mem.startsWith(u8, x, head));
    const end = std.mem.lastIndexOf(u8, x, part).? + part.len;
    // (but for the answer's room, which goes by the whole message and is no part of the prompt)
    const y = g.s.seen.items[1];
    const room = "\"max_tokens\":";
    const prompt = "\"zinc_project_instructions\"";
    try testing.expectEqualStrings(x[head.len..std.mem.indexOf(u8, x, room).?], y[1..std.mem.indexOf(u8, y, room).?]);
    const from = std.mem.indexOf(u8, x, prompt).?;
    try testing.expectEqualStrings(x[from..end], y[std.mem.indexOf(u8, y, prompt).?..][0 .. end - from]);
}

test "writing: the box sends after a pause, takes back at a change, and Enter ends it" {
    var g: rig.Rig = undefined;
    try g.init(&.{ rig.says(""), rig.says("") });
    defer g.deinit();
    g.r.takes_typed = true;
    const a = testing.allocator;
    var hist = History.init(a, 4);
    defer hist.deinit();
    var b: Composer = .{ .c = &g.c, .dock = .{ .gpa = a, .io = g.c.io }, .ed = .init(a, &hist), .menu = .{ .gpa = a, .io = g.c.io }, .waiting = .{ .gpa = a } };
    defer b.deinit();
    b.dock.lock();
    defer b.dock.unlock();
    const w = &b.writing;
    try b.ed.setLine(words);
    w.look(&b, 1000);
    try testing.expect(!w.due and w.in(1000) > 1e9); // off unless asked for
    w.on = true;
    w.look(&b, 1000);
    try testing.expect(!w.due and w.in(1000) == 400);
    w.look(&b, 1400);
    try testing.expect(w.due);
    w.send(&b);
    try testing.expect(g.r.writing != null and w.len == words.len - 1);
    try done(&g.r);
    try b.ed.setLine(words ++ "and more");
    w.look(&b, 2000);
    try testing.expect(!w.due); // it only grew
    w.look(&b, 2400);
    w.send(&b);
    try testing.expectEqual(words.len - 1, w.len); // by too little
    try b.ed.setLine("no, something else");
    w.look(&b, 3000);
    try testing.expect(w.due); // at once
    w.send(&b);
    try testing.expect(g.r.writing == null and w.len == 0);
    try b.ed.setLine(words ++ words);
    w.look(&b, 4000);
    w.look(&b, 4400);
    w.send(&b);
    try testing.expect(g.r.writing != null);
    w.sent(&b); // Enter, while it is on its way
    try testing.expect(g.r.writing == null and !w.due and w.len == 0);
    b.busy = true;
    w.look(&b, 9000);
    w.look(&b, 9999);
    try testing.expect(!w.due); // not while a reply runs
}

test "writing: in a terminal, a long line is read ahead while it stands, and Enter sends it as ever" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const ways = @import("ways_test.zig");
    var sv: ways.Says = undefined;
    try sv.start(&.{rig.says("Quite so.")});
    defer sv.stop();
    var g: rig.Rig = undefined;
    try g.init(&.{});
    defer g.deinit();
    g.r.port = sv.port;
    g.r.takes_typed = true;
    var x = try ways.Far.start(&g, "", &.{.{ "ZINC_CHAT_AHEAD", "1" }});
    defer x.end();
    try x.says(words);
    const t0 = nowMs();
    while (sv.typed.load(.monotonic) == 0) {
        try testing.expect(nowMs() - t0 < 10_000);
        try std.Io.sleep(testing.io, .fromMilliseconds(20), .awake);
    }
    try x.says("\r");
    try x.until("Quite so.");
    try testing.expectEqual(@as(usize, 1), sv.typed.load(.monotonic));
}
