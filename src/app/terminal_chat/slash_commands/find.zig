//! /find TEXT: the project search (agent_tools/code_lookup/search.zig) for the user, as rows of file:line.
const std = @import("std");
const search = @import("../../../agent_tools/code_lookup/search.zig");
const out = @import("../../../agent_tools/code_lookup/search_out.zig");
const Chat = @import("../repl.zig").Chat;

pub fn run(c: *Chat, text: []const u8) !void {
    const k = c.coder orelse return c.note("/find needs a project.", .{});
    if (k.ground != null) return c.note("This folder is no project, so /find does not search it. Ask in words and name the folder.", .{});
    var arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const r = search.run(a, k.project.io, k.project.dir, k.project.root, .{ .pattern = text }) catch |e| return c.note("Could not search {s} ({s}). Check that folder is still there, then /find again.", .{ k.project.root, @errorName(e) });
    try c.note("{s}", .{try out.summary(a, r)});
    if (r.plain) try c.note("Not a valid pattern: searched as plain text.", .{});
    for (r.hits) |h| try c.note("{s}:{d}  {s}", .{ h.path, h.line, h.text });
    if (r.total > r.hits.len) try c.note("{d} more not shown: say more of it, or ask in words", .{r.total - r.hits.len});
    if (r.total == 0) if (r.folded) |n| try c.note("With case ignored: {d}", .{n});
    if (r.why != .done) try c.note("Not every file was searched.", .{});
}
