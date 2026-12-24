//! What a setting does, said once it is set.
const std = @import("std");
const cmds = @import("commands.zig");
const Chat = @import("repl.zig").Chat;
const Conn = @import("../providers/conn.zig").Conn;
const takes = @import("../providers/takes.zig");
const think_level = @import("../../tok/think_level.zig");
const Allocator = std.mem.Allocator;

/// Null: the command sets nothing.
pub fn said(a: Allocator, c: *const Chat, cmd: cmds.Cmd) !?[]const u8 {
    const far = if (c.eng == .remote) c.eng.remote.far() else null;
    const set: takes.Set, const text: []const u8 = switch (cmd) {
        .think => |t| return switch (t orelse return null) {
            .show => "All of the thinking stays on screen from now on.",
            .hide => "The thinking folds when it is done.",
            .level => |l| try thinking(a, far, l),
        },
        .temp => |v| .{ .temperature, try std.fmt.allocPrint(a, "temperature {d}", .{v}) },
        .top_p => |v| .{ .top_p, try std.fmt.allocPrint(a, "top_p {d}", .{v}) },
        .top_k => |v| .{ .top_k, try std.fmt.allocPrint(a, "top_k {d}", .{v}) },
        .presence => |v| .{ .presence, try std.fmt.allocPrint(a, "presence penalty {d}", .{v}) },
        .frequency => |v| .{ .frequency, try std.fmt.allocPrint(a, "frequency penalty {d}", .{v}) },
        .repetition => |v| .{ .repetition, try std.fmt.allocPrint(a, "repetition penalty {d}", .{v}) },
        .seed => |v| .{ .seed, if (v) |n| try std.fmt.allocPrint(a, "seed {d}", .{n}) else "a new seed for each answer" },
        .max => |v| .{ .max, switch (v orelse return null) {
            0 => "the longest answer: as the context allows",
            else => |n| try std.fmt.allocPrint(a, "the longest answer: {d} tokens", .{n}),
        } },
        else => return null,
    };
    if (far) |f| if (!takes.takes(&f.entry, &f.model, set)) return try std.fmt.allocPrint(a, "{s} does not take this. It is for Zinc's own model.", .{f.model.label()});
    return try std.mem.concat(a, u8, &.{ "Set: ", text });
}

/// How much who answers thinks at this level.
pub fn thinking(a: Allocator, far: ?*const Conn, l: think_level.Level) ![]const u8 {
    if (far) |f| {
        const who = f.model.label();
        return switch (takes.thinks(&f.entry, &f.model, l)) {
            .itself => std.fmt.allocPrint(a, "Thinking: as much as {s} finds right", .{who}),
            .off => "Thinking: off",
            .effort => |e| std.fmt.allocPrint(a, "Thinking: {t}{s}{s}{s}", .{ e, if (l == .off) ", the least " else "", if (l == .off) who else "", if (l == .off) " can do" else "" }),
            .budget => |n| std.fmt.allocPrint(a, "Thinking: up to {d} tokens", .{n}),
            .nothing => std.fmt.allocPrint(a, "{s} cannot be told how much to think. Nothing changes.", .{who}),
        };
    }
    var b: [24]u8 = undefined;
    return switch (l) {
        .auto => "Thinking: auto, short for small things and longer for hard ones",
        .off => "Thinking: off",
        .tokens => |n| if (std.ascii.isDigit(think_level.name(&b, l)[0])) std.fmt.allocPrint(a, "Thinking: up to {d} tokens", .{n}) else std.fmt.allocPrint(a, "Thinking: {s}, up to {d} tokens", .{ think_level.name(&b, l), n }),
    };
}

test "a setting says what it does, and when a provider's model does not take it" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var r: @import("remote.zig").Remote = .{ .gpa = a, .port = 0 };
    var c: Chat = undefined;
    c.eng = .{ .remote = &r };
    const eq = std.testing.expectEqualStrings;
    try eq("Thinking: low, up to 512 tokens", (try said(a, &c, cmds.parse("/think low").?)).?);
    try eq("Thinking: up to 3000 tokens", (try said(a, &c, cmds.parse("/think 3000").?)).?);
    try eq("Set: top_k 5", (try said(a, &c, cmds.parse("/top_k 5").?)).?);
    try eq("Set: the longest answer: as the context allows", (try said(a, &c, cmds.parse("/max auto").?)).?);
    for ([_][]const u8{ "/max", "/think", "/undo" }) |l| try std.testing.expect(try said(a, &c, cmds.parse(l).?) == null);
    var f: Conn = undefined;
    f.entry = .{ .id = "x", .name = "X", .url = "http://x/v1" };
    f.model = .{ .id = "m", .name = "Big Model", .efforts = &.{ .low, .high } };
    r.as = &f;
    try eq("Thinking: low, the least Big Model can do", (try said(a, &c, cmds.parse("/think off").?)).?);
    try eq("Thinking: high", (try said(a, &c, cmds.parse("/think 3000").?)).?);
    try eq("Set: temperature 0.5", (try said(a, &c, cmds.parse("/temp 0.5").?)).?);
    try eq("Big Model does not take this. It is for Zinc's own model.", (try said(a, &c, cmds.parse("/top_k 5").?)).?);
    f.model.efforts = &.{};
    try eq("Big Model cannot be told how much to think. Nothing changes.", (try said(a, &c, cmds.parse("/think high").?)).?);
}
