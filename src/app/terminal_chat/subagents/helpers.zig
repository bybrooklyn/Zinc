//! Who helps the model that answers, as rows of /config: whom Qwen asks when it gets stuck, and who
//! searches the web for Claude. (Which model subagents use is a row of /model: models.zig.)
const std = @import("std");
const Allocator = std.mem.Allocator;
const Chat = @import("../repl.zig").Chat;
const Who = @import("../who_answers/who.zig").Who;
const store = @import("../../other_ai_providers/models/store.zig");
const models = @import("../who_answers/models.zig");
const search_set = @import("../slash_commands/search_set.zig");
const panel = @import("../screen/panel.zig");
const pick = @import("../slash_commands/prefs.zig").pick;

const how = [_]struct { @FieldType(store.Data, "advice"), []const u8 }{
    .{ .no, "It works alone" },
    .{ .unasked, "It asks another model, after asking you once" },
    .{ .yes, "It asks another model by itself" },
};

/// What the row says. Null: there is none, for Qwen cannot run here or nobody else is connected.
pub fn stuckRow(a: Allocator, w: *const Who) !?[]const u8 {
    if (!w.zinc and !w.installed) return null;
    for (w.s.d.providers) |*p| {
        if (p.entry().sign_in != .local or p.passes) break;
    } else return null;
    if (w.s.d.advice == .no) return "It works alone";
    const h = w.helps() orelse return "Nobody helps yet";
    return try std.fmt.allocPrint(a, "{s}, {s}", .{ h.model.label(), if (w.s.d.advice == .yes) "by itself" else "after asking you" });
}

pub fn stuck(c: *Chat, w: *Who, show: anytype) !void {
    var cs: [how.len]panel.Choice = undefined;
    var at: usize = 0;
    for (how, &cs, 0..) |x, *y, i| {
        y.* = .{ .label = x[1] };
        if (x[0] == w.s.d.advice) at = i;
    }
    const i = try pick(c, show, .{
        .text = "What should Qwen do when it gets stuck?",
        .note = "The other model gets the problem and the pieces of code Qwen picks, or a part of the work. Logins that Zinc recognizes are taken out.",
        .choices = &cs,
        .other = "",
        .at = at,
    }) orelse return;
    w.s.d.advice = how[i][0];
    if (how[i][0] != .no) if (try models.helper(c, w, show)) |x| {
        w.s.d.helper = x;
    };
    try w.s.save();
    try c.changed();
}

/// Null: nobody here has a key of Anthropic's.
pub fn webRow(a: Allocator, w: *const Who) !?[]const u8 {
    if (w.s.d.provider("anthropic") == null) return null;
    return switch (w.s.d.search) {
        .anthropic => "Anthropic's, 1 cent each",
        .zinc => try std.mem.concat(a, u8, &.{ "Zinc's own, ", try ownCost(a, w) }),
    };
}

/// "free", "at most 0.1 cent each".
fn ownCost(a: Allocator, w: *const Who) ![]const u8 {
    const d = try search_set.most(a, w);
    return if (d == 0) "free" else std.fmt.allocPrint(a, "at most {d} cents each", .{@round(d * 10_000) / 100});
}

pub fn web(c: *Chat, a: Allocator, w: *Who, show: anytype) !void {
    const cs = [_]panel.Choice{
        .{ .label = "Anthropic's", .note = "1 cent a search, on your Anthropic credit." },
        .{ .label = "Zinc's own", .note = try std.fmt.allocPrint(a, "{s}: {s}. The row Web search sets them.", .{ try search_set.short(a, w), try ownCost(a, w) }) },
    };
    const was = w.s.d.search;
    const i = try pick(c, show, .{
        .text = "Which web search should Claude use?",
        .choices = &cs,
        .other = "",
        .at = @backingInt(was),
    }) orelse return;
    w.s.d.search = if (i == 0) .anthropic else .zinc;
    try w.s.save();
    if (w.s.d.search == was) return;
    // (a chat's cache begins with its tools: Claude keeps those it has)
    const later = if (c.eng.remote.far()) |x| for (c.convo.msgs.items) |*m| {
        if (std.mem.eql(u8, m.by, x.by)) break true;
    } else false else false;
    try c.note("Claude searches the web with {s} {s}.", .{ if (was == .zinc) "Anthropic's search" else "Zinc's own search", if (later) "from the next chat on" else "now" });
}

test "chat /config: whose web search Claude uses is asked where it is connected, kept, and said" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const T = struct {
        fn second(_: *anyopaque, p: *panel.Panel) void {
            p.cur[0] = 1;
            p.state = .done;
        }
    };
    var w: Who = undefined;
    try w.init(std.testing.allocator, io, try tmp.dir.realPathFileAlloc(io, ".", ar.allocator()));
    defer w.deinit();
    var r: @import("../who_answers/remote.zig").Remote = .{ .gpa = std.testing.allocator, .port = 0, .who = &w };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var c = Chat.init(std.testing.allocator, io, .{ .remote = &r }, &out.writer, false);
    defer c.deinit();
    try std.testing.expect(try webRow(ar.allocator(), &w) == null);
    try w.s.connect(.{ .id = "anthropic", .key = .env });
    try std.testing.expectEqualStrings("Anthropic's, 1 cent each", (try webRow(ar.allocator(), &w)).?);
    try web(&c, ar.allocator(), &w, .{ .ctx = @as(*anyopaque, @ptrCast(&w)), .f = &T.second });
    try std.testing.expectEqualStrings("Zinc's own, free", (try webRow(ar.allocator(), &w)).?);
    try tmp.dir.writeFile(io, .{ .sub_path = "search.json", .data = "{\"backends\":[{\"backend\":\"serper\"},{\"backend\":\"serpex\"}]}" });
    try std.testing.expectEqualStrings("Zinc's own, at most 0.1 cents each", (try webRow(ar.allocator(), &w)).?);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Claude searches the web with Zinc's own search now.") != null);
    const again: store.Store = .load(ar.allocator(), io, w.s.file);
    try std.testing.expect(again.d.search == .zinc);
}
