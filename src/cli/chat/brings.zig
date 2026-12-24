//! What the project brings, on one page of /config: its instructions, MCP servers, hooks and
//! plugins, and what of it waits for the user's yes. /mcp, /hooks and /plugins do the same one by one.
const std = @import("std");
const Chat = @import("repl.zig").Chat;
const pick = @import("prefs.zig").pick;
const panel = @import("panel.zig");
const Allocator = std.mem.Allocator;

const Kind = enum { instructions, mcp, hooks, plugins };

fn waits(c: *const Chat, k: Kind) usize {
    return switch (k) {
        .instructions => 0,
        .mcp => c.mcp.offered.len,
        .hooks => c.hooks.offered.len,
        .plugins => if (c.coder) |x| x.plugins.offered.len else 0,
    };
}

/// "2 wait for your yes", or that nothing does.
pub fn short(a: Allocator, c: *const Chat) ![]const u8 {
    var n: usize = 0;
    for (std.enums.values(Kind)) |k| n += waits(c, k);
    if (n == 0) return "instructions, MCP servers, hooks, plugins";
    return std.fmt.allocPrint(a, "{d} thing{s} it brings wait{s} for your yes", .{ n, if (n == 1) "" else "s", if (n == 1) "s" else "" });
}

fn row(a: Allocator, c: *const Chat, k: Kind) ![]const u8 {
    const on: []const u8 = switch (k) {
        .instructions => blk: {
            const l = c.instructions.labels;
            if (l.len == 0) break :blk "none; /init writes an AGENTS.md";
            var s: std.ArrayList(u8) = .empty;
            for (l, 0..) |x, i| try s.print(a, "{s}{s}", .{ if (i > 0) ", " else "", std.fs.path.basename(x.path) });
            break :blk s.items;
        },
        .mcp => "show them",
        .hooks => try std.fmt.allocPrint(a, "{d} on", .{c.hooks.all.len}),
        .plugins => try std.fmt.allocPrint(a, "{d} on", .{if (c.coder) |x| x.plugins.names.len else 0}),
    };
    const w = waits(c, k);
    const name = switch (k) {
        .instructions => "Instructions",
        .mcp => "MCP servers",
        .hooks => "Hooks",
        .plugins => "Plugins",
    };
    if (w == 0) return std.fmt.allocPrint(a, "{s: <22}{s}", .{ name, on });
    return std.fmt.allocPrint(a, "{s: <22}{s}, {d} wait{s} for your yes", .{ name, on, w, if (w == 1) "s" else "" });
}

/// True: what was asked for stands in the chat now, and the settings are out of its way.
pub fn run(c: *Chat, show: anytype) anyerror!bool {
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const kinds = std.enums.values(Kind);
    var cs: [kinds.len]panel.Choice = undefined;
    for (kinds, &cs) |k, *x| x.* = .{ .label = try row(a, c, k) };
    const i = try pick(c, show, .{ .text = "What this project brings", .note = "It comes with the files, maybe from somebody else: what can run starts only after your yes.", .choices = &cs, .other = "" }) orelse return false;
    const k = kinds[i];
    if (waits(c, k) > 0) {
        try list(c, k, ""); // in full, above the question
        const yes = try pick(c, show, .{ .text = "Turn on what waits?", .choices = &.{ .{ .label = "Yes, in this project", .letter = 'y' }, .{ .label = "No", .letter = 'n' } }, .other = "", .at = 1 }) orelse return true;
        if (yes == 0) try list(c, k, "add");
        return true;
    }
    try list(c, k, "");
    return true;
}

fn list(c: *Chat, k: Kind, arg: []const u8) anyerror!void {
    switch (k) {
        .instructions => _ = try c.run(.instructions),
        .mcp => try @import("mcp.zig").run(c, arg),
        .hooks => try c.showHooks(arg),
        .plugins => try c.showPlugins(arg),
    }
}

test "/config: what the project brings is named, with what waits" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c: Chat = undefined;
    c.coder = null;
    c.mcp = .{};
    c.hooks = .{};
    c.instructions = .{};
    try std.testing.expectEqualStrings("instructions, MCP servers, hooks, plugins", try short(a, &c));
    try std.testing.expectEqualStrings("Hooks                 0 on", try row(a, &c, .hooks));
    var h: [1]@import("hooks.zig").Hook = undefined;
    c.hooks.offered = &h;
    try std.testing.expectEqualStrings("1 thing it brings waits for your yes", try short(a, &c));
    try std.testing.expectEqualStrings("Hooks                 0 on, 1 waits for your yes", try row(a, &c, .hooks));
    try std.testing.expectEqualStrings("Instructions          none; /init writes an AGENTS.md", try row(a, &c, .instructions));
}
