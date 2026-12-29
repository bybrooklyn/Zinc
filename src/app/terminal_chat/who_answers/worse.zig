//! What the server says ran worse than it could (server/api/status/fallbacks.zig): each line once, when it
//! begins to hold.
const std = @import("std");
const fallbacks = @import("../../../server/api/status/fallbacks.zig");
const Chat = @import("../repl.zig").Chat;

pub fn tell(c: *Chat, now: fallbacks.Set) !void {
    var it = fresh(&c.told_worse, now).iterator();
    while (it.next()) |k| try c.note("{s}", .{k.text()});
}

fn fresh(told: *fallbacks.Set, now: fallbacks.Set) fallbacks.Set {
    defer told.* = now;
    return now.differenceWith(told.*);
}

test "chat: a fallback is said when it begins, not at every reply, and again when it comes back" {
    const t = std.testing;
    var told: fallbacks.Set = .{};
    const lost: fallbacks.Set = .initMany(&.{.gpu_lost});
    const both: fallbacks.Set = .initMany(&.{ .gpu_lost, .kv_4bit });
    try t.expect(fresh(&told, lost).eql(lost));
    try t.expect(fresh(&told, lost).eql(.{}));
    try t.expect(fresh(&told, both).eql(.initMany(&.{.kv_4bit})));
    try t.expect(fresh(&told, .{}).eql(.{})); // the server was started again
    try t.expect(fresh(&told, lost).eql(lost));
}
