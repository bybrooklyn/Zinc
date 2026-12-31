//! How hard a model thinks belongs to it.
const std = @import("std");
const t = std.testing;
const win = @import("builtin").os.tag == .windows;
const rig = @import("../coding/coder_test.zig");
const has = rig.has;
const Two = @import("who_test.zig").Two;
const thinks = @import("thinks.zig");

const used = "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10000,\"completion_tokens\":1000}}\n\n";

test "thinks: how hard a model thinks belongs to it, holds from the next message on, and gives way to the next model" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{.{ .body = used ++ comptime rig.says("Hi."), .stays = true }});
    defer s.deinit();
    try s.connect();
    _ = try s.w.s.use("at-x", .{ .id = "big", .name = "Big One", .ctx = 100_000, .price = .{ .in = 10, .out = 100 }, .efforts = &.{ .low, .high, .max } });
    try t.expect(try s.g.c.line("/model at-x/big"));
    const c = s.w.now.load(.acquire).?;
    const cv = &s.g.c.convo;
    try t.expect(cv.think == .auto);
    try s.g.c.send("one");
    try t.expect(std.mem.indexOf(u8, s.f.seen.items[0].body, "reasoning_effort") == null);
    for (0..5) |_| try thinks.turn(&s.w, cv, c.by, .{ .e = &c.entry, .m = &c.model }, true); // it stops at the end
    try s.g.c.send("two");
    try has(s.f.seen.items[1].body, "\"reasoning_effort\":\"max\"");
    // Zinc's own thinks as the chat did, and the model finds its setting again
    try t.expect(try s.g.c.line("/model zinc"));
    try t.expect(cv.think == .auto);
    try thinks.turn(&s.w, cv, c.by, .{ .e = &c.entry, .m = &c.model }, false); // set from afar: this chat's stays
    try t.expect(cv.think == .auto);
    try t.expect(try s.g.c.line("/model at-x/big"));
    try t.expectEqual(@as(usize, 8192), cv.think.tokens);
    // the same with the keys of the Models screen, and it is said when that closes
    s.press = &.{"\x1b[D\x1b[D"};
    s.asked.clearRetainingCapacity();
    try t.expect(try s.g.c.line("/model"));
    try has(s.asked.items, "  Thinking   auto  low  high  max\n  100K tokens of context, $10 in and $100 out for a million\n");
    try t.expect(cv.think == .auto);
    try has(s.g.out.written(), "Thinking: Big One decides.");
    s.press = &.{"\x1b[C\x1b[C"};
    try t.expect(try s.g.c.line("/model"));
    try has(s.g.out.written(), "Thinking: high.");
}
