//! What a setting does, said once it is set.
const std = @import("std");
const cmds = @import("commands.zig");
const Chat = @import("../repl.zig").Chat;
const Conn = @import("../../other_ai_providers/connection/conn.zig").Conn;
const takes = @import("../../other_ai_providers/models/takes.zig");
const think_level = @import("../../../engine/text_generation/thinking/think_level.zig");
const Allocator = std.mem.Allocator;

/// Null: the command sets nothing.
pub fn said(a: Allocator, c: *const Chat, cmd: cmds.Cmd) !?[]const u8 {
    const far = if (c.eng == .remote) c.eng.remote.far() else null;
    const set: takes.Set, const text: []const u8 = switch (cmd) {
        .think => |t| return switch (t orelse return null) {
            .show => "Thinking stays on screen.",
            .hide => "Thinking folds when it is done.",
            .level => |l| try std.mem.concat(a, u8, &.{ try thinking(a, far, l), if (far) |f| if (takes.thinks(&f.entry, &f.model, l) == .nothing) " Nothing changed." else "" else "" }),
        },
        .temp => |v| .{ .temperature, try std.fmt.allocPrint(a, "temperature {d}", .{v}) },
        .top_p => |v| .{ .top_p, try std.fmt.allocPrint(a, "top_p {d}", .{v}) },
        .top_k => |v| .{ .top_k, try std.fmt.allocPrint(a, "top_k {d}", .{v}) },
        .presence => |v| .{ .presence, try std.fmt.allocPrint(a, "presence penalty {d}", .{v}) },
        .frequency => |v| .{ .frequency, try std.fmt.allocPrint(a, "frequency penalty {d}", .{v}) },
        .repetition => |v| .{ .repetition, try std.fmt.allocPrint(a, "repetition penalty {d}", .{v}) },
        .seed => |v| .{ .seed, if (v) |n| try std.fmt.allocPrint(a, "seed {d}", .{n}) else "a new seed for each answer" },
        .max => |v| .{ .max, try longest(a, far, v orelse return null) },
        else => return null,
    };
    if (far) |f| if (!takes.takes(&f.entry, &f.model, set)) return try std.fmt.allocPrint(a, "{s} does not take this. Zinc's own model does.", .{f.model.label()});
    return try std.mem.concat(a, u8, &.{ "Set: ", text });
}

/// How long an answer can get with /max at `n` (0: it is not set).
pub fn longest(a: Allocator, far: ?*const Conn, n: usize) ![]const u8 {
    const f = far orelse return if (n == 0) "answers as long as the context allows" else std.fmt.allocPrint(a, "answers up to {d} tokens", .{n});
    const m = &f.model;
    const most = takes.longest(&f.entry, m);
    if (n == 0 and most == 0) return std.fmt.allocPrint(a, "answers as long as {s} makes them", .{m.label()});
    if (most > 0 and (n == 0 or n > most)) return std.fmt.allocPrint(a, "answers up to {d} tokens, the most that {s} writes", .{ most, m.label() });
    const thinks = m.adaptive or m.budget or m.efforts.len > 0;
    return std.fmt.allocPrint(a, "answers up to {d} tokens{s}", .{ n, if (thinks) ", its thinking included" else "" });
}

/// How much who answers thinks at this level.
pub fn thinking(a: Allocator, far: ?*const Conn, l: think_level.Level) ![]const u8 {
    if (far) |f| {
        const who = f.model.label();
        return switch (takes.thinks(&f.entry, &f.model, l)) {
            .itself => std.fmt.allocPrint(a, "Thinking: {s} decides", .{who}),
            .off => "Thinking: off",
            .effort => |e| std.fmt.allocPrint(a, "Thinking: {t}{s}{s}{s}", .{ e, if (l == .off) ", the least " else "", if (l == .off) who else "", if (l == .off) " can do" else "" }),
            .budget => |n| std.fmt.allocPrint(a, "Thinking: up to {d} tokens", .{n}),
            .nothing => std.fmt.allocPrint(a, "{s} has no thinking levels.", .{who}),
        };
    }
    var b: [24]u8 = undefined;
    return switch (l) {
        .auto => "Thinking: auto, short for small things and longer for hard ones",
        .off => "Thinking: off",
        .tokens => |n| if (std.ascii.isDigit(think_level.name(&b, l)[0])) std.fmt.allocPrint(a, "Thinking: up to {d} tokens", .{n}) else std.fmt.allocPrint(a, "Thinking: {s}, up to {d} tokens", .{ think_level.name(&b, l), n }),
    };
}

/// The same in the table of /usage, whose row has its name.
pub fn inRow(s: []const u8) []const u8 {
    const name = "Thinking: ";
    return std.mem.trimEnd(u8, if (std.mem.startsWith(u8, s, name)) s[name.len..] else s, ".");
}

test "a setting says what it does, and when a provider's model does not take it" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var r: @import("../who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0 };
    var c: Chat = undefined;
    c.eng = .{ .remote = &r };
    const eq = std.testing.expectEqualStrings;
    try eq("Thinking: low, up to 512 tokens", (try said(a, &c, cmds.parse("/think low").?)).?);
    try eq("Thinking: up to 3000 tokens", (try said(a, &c, cmds.parse("/think 3000").?)).?);
    try eq("Set: top_k 5", (try said(a, &c, cmds.parse("/top_k 5").?)).?);
    try eq("Set: answers as long as the context allows", (try said(a, &c, cmds.parse("/max auto").?)).?);
    for ([_][]const u8{ "/max", "/think", "/undo" }) |l| try std.testing.expect(try said(a, &c, cmds.parse(l).?) == null);
    var f: Conn = undefined;
    f.entry = .{ .id = "x", .name = "X", .url = "http://x/v1" };
    f.model = .{ .id = "m", .name = "Big Model", .efforts = &.{ .low, .high } };
    r.as = &f;
    try eq("Thinking: low, the least Big Model can do", (try said(a, &c, cmds.parse("/think off").?)).?);
    try eq("Thinking: high", (try said(a, &c, cmds.parse("/think 3000").?)).?);
    try eq("Set: temperature 0.5", (try said(a, &c, cmds.parse("/temp 0.5").?)).?);
    try eq("Big Model does not take this. Zinc's own model does.", (try said(a, &c, cmds.parse("/top_k 5").?)).?);
    f.model.out = 64_000;
    for ([_][2][]const u8{
        .{ "/max 4000", "Set: answers up to 4000 tokens, its thinking included" },
        .{ "/max 90000", "Set: answers up to 64000 tokens, the most that Big Model writes" },
        .{ "/max auto", "Set: answers up to 64000 tokens, the most that Big Model writes" },
    }) |x| try eq(x[1], (try said(a, &c, cmds.parse(x[0]).?)).?);
    f.model.out = 0;
    try eq("answers as long as Big Model makes them", try longest(a, &f, 0));
    f.model.efforts = &.{};
    try eq("answers up to 90000 tokens", try longest(a, &f, 90_000));
    try eq("Big Model has no thinking levels. Nothing changed.", (try said(a, &c, cmds.parse("/think high").?)).?);
    const high = cmds.parse("/think high").?.think.?.level;
    try eq("Big Model has no thinking levels.", try thinking(a, &f, high)); // (asked, not set)
    try eq("auto, short for small things and longer for hard ones", inRow(try thinking(a, null, .auto)));
    try eq("Big Model has no thinking levels", inRow(try thinking(a, &f, high)));
}
