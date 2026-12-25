//! One model as data, and a setting that belongs to it.
const std = @import("std");
const t = std.testing;
const win = @import("builtin").os.tag == .windows;
const rig = @import("coder_test.zig");
const has = rig.has;
const Two = @import("who_test.zig").Two;
const thinks = @import("thinks.zig");
const facts = @import("facts.zig");
const spend = @import("spend.zig");
const lists = @import("lists.zig");

const used = "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10000,\"completion_tokens\":1000}}\n\n";

test "facts: how hard a model thinks belongs to it, holds from the next message on, and gives way to the next model" {
    if (win) return error.SkipZigTest;
    var s: Two = undefined;
    try s.init(&.{}, &.{.{ .body = used ++ comptime rig.says("Hi."), .stays = true }});
    defer s.deinit();
    try s.connect();
    _ = try s.w.s.use("at-x", .{ .id = "big", .name = "Big One", .ctx = 100_000, .price = .{ .in = 10, .out = 100 }, .efforts = &.{ .low, .high, .max }, .about = "A model for hard questions, and more" });
    var conv: @import("../../server/conv_store.zig").Store = .{ .io = t.io, .dir = try std.mem.concat(s.g.ar.allocator(), u8, &.{ try s.g.tmp.dir.realPathFileAlloc(t.io, ".", s.g.ar.allocator()), "-conv" }) };
    defer std.Io.Dir.cwd().deleteTree(t.io, conv.dir) catch {};
    s.g.c.store = &conv; // (a chat that is not stored has no name to count under)
    defer s.g.c.store = null;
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
    try has(s.asked.items, "  Thinking    auto  low  high  max\n");
    try has(s.asked.items, "  Your chats  $0.40   the last one\n");
    try t.expect(cv.think == .auto);
    try has(s.g.out.written(), "Thinking: Big One decides.");
    s.press = &.{"\x1b[C\x1b[C"};
    try t.expect(try s.g.c.line("/model"));
    try has(s.g.out.written(), "Thinking: high.");
    // and all there is to say of it
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const now = s.w.now.load(.acquire).?;
    const g: lists.Group = .{ .id = "at-x", .name = "Friend", .local = false };
    const f = try facts.of(a, &s.w, &g, &now.entry, &now.model, cv.think, spend.month(a, t.io, s.w.data, spend.today()));
    try t.expectEqualStrings("Big One", f.name);
    try t.expectEqualStrings("For hard questions", f.says);
    try t.expect(f.steps.len == 4 and std.mem.eql(u8, f.steps[f.at.?], "high"));
    try t.expect(f.room == 100_000 and f.gets == 0 and f.pictures.? == false and f.price.?.in == 10 and !f.away);
    // nothing is known of another: nothing is said
    const n = try facts.of(a, &s.w, &g, &now.entry, &.{ .id = "bare" }, cv.think, "");
    try t.expect(n.says.len == 0 and n.steps.len == 0 and n.at == null and n.room == 0 and n.pictures == null and n.price == null and n.chats.len == 0);
}
