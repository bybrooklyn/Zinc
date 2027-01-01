//! What the project brings, on one page of /config: its instructions, MCP servers, hooks and
//! plugins, and what of it waits for the user's yes. /mcp, /hooks and /plugins do the same one by one.
//! And what Claude Code has of the user's own, which also waits for a yes.
const std = @import("std");
const Chat = @import("../repl.zig").Chat;
const pick = @import("../slash_commands/prefs.zig").pick;
const panel = @import("../screen/panel.zig");
const Allocator = std.mem.Allocator;

const Kind = enum { instructions, mcp, hooks, plugins, claude_mcp, claude_project, claude_memory };

fn waits(c: *const Chat, k: Kind) usize {
    return switch (k) {
        .instructions => 0,
        .mcp => c.mcp.offered.len,
        .hooks => c.hooks.offered.len,
        .plugins => if (c.coder) |x| x.plugins.offered.len else 0,
        .claude_mcp => c.mcp.claude.len,
        .claude_project => c.claude_waits.commands.len + c.claude_waits.agents.len,
        .claude_memory => @intFromBool(c.claude_notes.len > 0),
    };
}

/// "2 wait for your yes", or that nothing does.
pub fn short(a: Allocator, c: *const Chat) ![]const u8 {
    var n: usize = 0;
    for (std.enums.values(Kind)) |k| n += waits(c, k);
    if (n == 0) return "instructions, MCP servers, hooks, plugins";
    return std.fmt.allocPrint(a, "{d} wait{s} for your yes", .{ n, if (n == 1) "s" else "" });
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
        .claude_mcp, .claude_project, .claude_memory => "off",
    };
    const w = waits(c, k);
    const name = switch (k) {
        .instructions => "Instructions",
        .mcp => "MCP servers",
        .hooks => "Hooks",
        .plugins => "Plugins",
        .claude_mcp => "Claude's MCP servers",
        .claude_project => "Claude's commands",
        .claude_memory => "Claude's memory",
    };
    if (w == 0) return std.fmt.allocPrint(a, "{s: <22}{s}", .{ name, on });
    return std.fmt.allocPrint(a, "{s: <22}{s}, {d} wait{s} for your yes", .{ name, on, w, if (w == 1) "s" else "" });
}

/// True: what was asked for stands in the chat now, and the settings are out of its way.
pub fn run(c: *Chat, show: anytype) anyerror!bool {
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    // the Claude rows stand there only while there is something to say yes to
    var kinds: [std.enums.values(Kind).len]Kind = undefined;
    var cs: [kinds.len]panel.Choice = undefined;
    var n: usize = 0;
    for (std.enums.values(Kind)) |k| {
        if ((k == .claude_mcp or k == .claude_project or k == .claude_memory) and waits(c, k) == 0) continue;
        kinds[n] = k;
        cs[n] = .{ .label = try row(a, c, k) };
        n += 1;
    }
    const i = try pick(c, show, .{ .text = "What this project brings", .note = "Nothing of it runs without your yes.", .choices = cs[0..n], .other = "" }) orelse return false;
    const k = kinds[i];
    if (k == .claude_mcp) {
        const mcp = @import("claude_mcp.zig");
        for (c.mcp.claude) |o| try c.note("{s}: {s}", .{ o.get("name").?.string, try mcp.shown(a, o) });
        const yes = try pick(c, show, .{ .text = "Start these with Zinc?", .note = "Your own from ~/.claude.json. They are copied into Zinc's mcp.json, env and header values too.", .choices = &.{ .{ .label = "Yes", .letter = 'y' }, .{ .label = "No", .letter = 'n' } }, .other = "", .at = 1 }) orelse return true;
        if (yes == 0) try mcp.addAll(c);
        return true;
    }
    if (k == .claude_project) {
        try @import("claude_project.zig").list(c, a);
        const yes = try pick(c, show, .{ .text = "Use these from the project?", .note = "The repository wrote them. Their text is sent to the model in use, at a provider too.", .choices = &.{ .{ .label = "Yes, these files in this project", .letter = 'y' }, .{ .label = "No", .letter = 'n' } }, .other = "", .at = 1 }) orelse return true;
        if (yes == 0) try @import("claude_project.zig").allow(c);
        return true;
    }
    if (k == .claude_memory) {
        const notes = @import("claude_memory.zig");
        const yes = try pick(c, show, .{ .text = "Read Claude Code's memory of this project?", .note = try std.fmt.allocPrint(a, "{s} will be sent to the model in use, at a provider too. Read only.", .{c.claude_notes}), .choices = &.{ .{ .label = "Yes, in this project", .letter = 'y' }, .{ .label = "No", .letter = 'n' } }, .other = "", .at = 1 }) orelse return false;
        if (yes != 0) return false;
        const coder = c.coder orelse return false;
        @import("../permissions/allowed.zig").add(c.gpa, c.io, coder.allow_file, coder.project.root, .{ .text = try notes.rule(a, c.claude_notes), .outside = true }) catch |e| if (e == error.Damaged) try c.note("{s}", .{@import("../permissions/allowed.zig").damaged_text}) else return e;
        c.claude_notes = "";
        try c.note("Read from the next time you start zinc. /config, Always allowed here, takes it back.", .{});
        return true;
    }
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
        .claude_mcp, .claude_project, .claude_memory => {},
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
    c.claude_waits = .{};
    c.claude_notes = "";
    try std.testing.expectEqualStrings("instructions, MCP servers, hooks, plugins", try short(a, &c));
    try std.testing.expectEqualStrings("Hooks                 0 on", try row(a, &c, .hooks));
    var h: [1]@import("hooks.zig").Hook = undefined;
    c.hooks.offered = &h;
    try std.testing.expectEqualStrings("1 waits for your yes", try short(a, &c));
    try std.testing.expectEqualStrings("Hooks                 0 on, 1 waits for your yes", try row(a, &c, .hooks));
    try std.testing.expectEqualStrings("Instructions          none; /init writes an AGENTS.md", try row(a, &c, .instructions));
}
