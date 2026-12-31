//! Each chat keeps the model that answers in it: a chat with Claude goes on with Claude, whatever
//! was chosen in another one meanwhile. Which it was stands in the last state of its `<id>.sent`
//! (sent.zig). Read before the chat begins (chat.zig), so that Zinc's own server is only waited for
//! when it is the one that answers.
const std = @import("std");
const Chat = @import("../repl.zig").Chat;
const sent = @import("../saved_chats/sent.zig");
const last = @import("../saved_chats/last.zig");
const Store = @import("../../../server/chat_history/conv_store.zig").Store;
const Allocator = std.mem.Allocator;

/// The model of the chat that is asked for, "provider/model"; "": Zinc's own. Null: nobody knows.
/// `id`: --resume's, "" for the latest; null: this folder's last one.
pub fn asked(a: Allocator, io: std.Io, store: *Store, last_file: []const u8, id: ?[]const u8, folder: []const u8) !?[]const u8 {
    const which = id orelse blk: {
        const root = std.Io.Dir.cwd().realPathFileAlloc(io, folder, a) catch return null;
        break :blk try last.of(a, io, last_file, root) orelse return null;
    };
    if (which.len > 0) return sent.whose(a, io, store.dir, which);
    const all = store.list(a, "") catch return null;
    return if (all.len > 0) sent.whose(a, io, store.dir, all[0].id) else null;
}

/// The chat `id` goes on: its model answers again. In `a`: a line for the user, when that cannot be
/// or when it is another one than a moment ago; else "".
pub fn keep(c: *Chat, a: Allocator, id: []const u8) ![]const u8 {
    if (c.eng != .remote or c.by == .agent) return "";
    const r = c.eng.remote;
    const w = r.who orelse return "";
    if (w.fixed) { // --use: this time another one goes on with it
        w.fixed = false;
        return "";
    }
    const by = try sent.whose(a, c.io, (c.store orelse return "").dir, id) orelse return "";
    const now = w.now.load(.acquire);
    if (std.mem.eql(u8, by, if (now) |x| x.by else "")) return "";
    if (by.len == 0) {
        if (!w.zinc and !try w.look(r)) return if (w.steps_in) "" else std.fmt.allocPrint(a, "Zinc's own model answered in this chat, and is not running. {s} goes on with it.", .{w.label()});
        w.answers(r, null);
    } else {
        const s = c.sink();
        _ = @import("../subagents/sub_model.zig").learn(w, a, by, .{ .ctx = s.ctx, .f = s.stop }) catch false;
        const x = w.conn(by) catch null orelse {
            const name = by[if (std.mem.indexOfScalar(u8, by, '/')) |i| i + 1 else 0..];
            const who = if (now != null or w.zinc) w.label() else return std.fmt.allocPrint(a, "{s} answered in this chat, and is not connected any more. /model picks another.", .{name});
            return std.fmt.allocPrint(a, "{s} answered in this chat, and is not connected any more. {s} goes on with it.", .{ name, who });
        };
        w.answers(r, x);
    }
    try c.changed();
    return if (c.disp.docked) std.fmt.allocPrint(a, "{s} answers in this chat.", .{w.label()}) else ""; // (the head of a new screen says it)
}

test "own model: a chat goes on with the one that answered in it, not with the last one chosen; one that is gone is named" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    const rig = @import("../coding/coder_test.zig");
    var s: @import("who_test.zig").Two = undefined;
    try s.init(&.{ rig.says("I am Qwen."), rig.says("Qwen again.") }, &.{ .{ .body = rig.says("I am big.") }, .{ .body = rig.says("Big again.") } });
    defer s.deinit();
    const c = &s.g.c;
    const a = s.g.ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var st: Store = .{ .io = io, .dir = try tmp.dir.realPathFileAlloc(io, ".", a), .sync = false };
    defer while (st.settling.load(.acquire)) std.Thread.yield() catch {};
    c.store = &st;
    c.last_file = try std.fs.path.join(a, &.{ st.dir, "last.json" });
    const resumeFrom = @import("../saved_chats/saved.zig").resumeFrom;
    try s.connect();
    try t.expect(try c.line("/model big"));
    try c.send("who are you?");
    const first = try a.dupe(u8, c.conv_id.?);
    try t.expect(try c.line("/clear") and try c.line("/model zinc"));
    try c.send("and you?");
    const second = try a.dupe(u8, c.conv_id.?);

    try resumeFrom(c, first);
    try t.expectEqualStrings("Big One", c.info.model);
    try t.expectEqualStrings("", c.returns); // the head says who answers
    try c.send("still you?");
    try t.expectEqual(@as(usize, 2), s.f.seen.items.len);
    try t.expect(s.w.s.d.main == null); // a new chat still begins with the one chosen
    c.disp.docked = true;
    try resumeFrom(c, second);
    try t.expectEqualStrings("Qwen4 answers in this chat.", c.returns);
    c.disp.docked = false;
    try c.send("still you?");
    try t.expectEqual(@as(usize, 2), s.g.s.seen.items.len);
    // --use: the one that answers now goes on with a chat of another's, once
    s.w.fixed = true;
    try resumeFrom(c, first);
    try t.expect(s.w.now.load(.acquire) == null and !s.w.fixed);
    try t.expectEqualStrings("", c.returns);

    // before a chat begins: the same is known from its file
    const root = s.g.k.project.root;
    try t.expectEqualStrings("", (try asked(a, io, &st, c.last_file, null, root)).?);
    try t.expectEqualStrings("at-x/big", (try asked(a, io, &st, c.last_file, first, root)).?);
    try t.expect(try asked(a, io, &st, c.last_file, "c0", root) == null);

    s.w.s.d.providers = &.{};
    s.w.forget("at-x");
    try resumeFrom(c, first);
    try t.expectEqualStrings("big answered in this chat, and is not connected any more. Qwen4 goes on with it.", c.returns);
}
