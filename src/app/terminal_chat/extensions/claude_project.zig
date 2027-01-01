//! A project's .claude/commands and .claude/agents are text of the repository's: none of it is
//! loaded, and none of it enters a prompt, before the user's yes in /config. The yes is for these
//! very files: when one changes, Zinc asks again.
const std = @import("std");
const allowed = @import("../permissions/allowed.zig");
const held = @import("../permissions/held_dirs.zig");
const skills = @import("skills.zig");
const agents = @import("claude_agents.zig");
const instructions = @import("instructions.zig");
const safe = @import("../screen/text.zig").safe;
const Chat = @import("../repl.zig").Chat;
const Allocator = std.mem.Allocator;

pub const Found = struct {
    commands: []const skills.Skill = &.{},
    agents: []const agents.Agent = &.{},
    key: []const u8 = "", // its line in allowed.json; empty: the project has none
};

/// Those from `cwd` up to its git root, the nearest first. A held folder gives nothing.
pub fn look(a: Allocator, io: std.Io, home: []const u8, cwd: []const u8) !Found {
    var commands: std.ArrayList(skills.Skill) = .empty;
    var kinds: std.ArrayList(agents.Agent) = .empty;
    const up = try instructions.chain(a, io, instructions.realDir(a, io, cwd) orelse cwd);
    const held_ = held.list(a, io, home) catch return .{};
    var n = up.len;
    while (n > 0) : (n -= 1) {
        if (std.mem.eql(u8, up[n - 1], home)) continue;
        const at = try std.fs.path.join(a, &.{ up[n - 1], ".claude" });
        if (held.holds(held_, at)) continue;
        try skills.commands(a, io, at, up[0], &commands);
        try agents.read(a, io, at, up[0], &kinds);
    }
    if (commands.items.len + kinds.items.len == 0) return .{};
    var h: std.crypto.hash.sha2.Sha256 = .init(.{});
    for (commands.items) |x| for ([_][]const u8{ "command", x.dir, x.file, &x.sum }) |p| {
        h.update(p);
        h.update("\x00");
    };
    for (kinds.items) |x| for ([_][]const u8{ "agent", x.name, &x.sum }) |p| {
        h.update(p);
        h.update("\x00");
    };
    return .{ .commands = commands.items, .agents = kinds.items, .key = try std.fmt.allocPrint(a, "this project's commands and agents from Claude Code ({x})", .{h.finalResult()}) };
}

/// With the user's yes they join the chat's; without it they wait in /config.
pub fn load(c: *Chat, a: Allocator, io: std.Io, home: []const u8, cwd: []const u8, allow_file: []const u8, root: []const u8) !void {
    const got = look(a, io, home, cwd) catch return;
    if (got.key.len == 0) return;
    if (allow_file.len == 0 or !allowed.has(allowed.list(a, io, allow_file, root) catch &.{}, got.key, true)) {
        c.claude_waits = got;
        return;
    }
    c.claude_waits = .{};
    try c.skills.add(a, io, got.commands, cwd);
    c.agents = try c.agents.under(a, got.agents);
}

/// Each one and its file, above the question.
pub fn list(c: *Chat, a: Allocator) !void {
    for (c.claude_waits.commands) |x| try c.note("/{s} ({f}): {f}", .{ x.name, safe(try std.fs.path.join(a, &.{ x.dir, x.file })), safe(x.about) });
    for (c.claude_waits.agents) |x| try c.note("agent {f}: {f}", .{ safe(x.name), safe(x.about) });
}

pub fn allow(c: *Chat) !void {
    const k = c.coder orelse return;
    allowed.add(c.gpa, c.io, k.allow_file, k.project.root, .{ .text = c.claude_waits.key, .outside = true }) catch |e| return if (e == error.Damaged) c.note("{s}", .{allowed.damaged_text}) else e;
    c.claude_waits = .{};
    try c.note("Used from the next time you start zinc. If they change, Zinc asks again.", .{});
}
