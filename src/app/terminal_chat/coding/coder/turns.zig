//! A turn's beginning, its limits, and what the model is told before it.
const std = @import("std");
const coder = @import("../coder.zig");
pub const Allocator = coder.Allocator;
const Coder = coder.Coder;
const Own = Coder.Own;

/// A new exchange starts, `row` in the stored conversation (saved.zig).
pub fn begin(c: *Coder, row: usize) void {
    c.project.undo.row = row;
    if (c.ground) |g| for (g.rooms.items) |x| {
        x.project.undo.row = row;
    };
    c.quiet.no = .{};
    if (c.notes()) |p| p.undo.row = row;
    if (c.since == 0) c.since = std.Io.Clock.real.now(c.project.io).nanoseconds;
    c.again = 0;
    c.last = 0;
    c.looks = 0;
}

/// Said under a result, once at the fourth and once at the eighth look for one message that changed
/// nothing: "my Mac is slow" had Qwen4 measure for half an hour after it knew why. "": nothing to say.
pub fn enough(c: *Coder, name: []const u8) []const u8 {
    for ([_][]const u8{ "edit_file", "write_file" }) |n| if (std.mem.eql(u8, n, name)) {
        c.looks = 100; // it is a task
    };
    if (!c.own or c.helper or c.planning or c.looks >= 100) return "";
    c.looks += 1;
    return switch (c.looks) {
        4 => "[Was the message a question or a remark? Then answer it now with what you know.]",
        8 => "[Eight looks for one message and no change yet. If it is no task, stop looking and answer now; say what is not certain.]",
        else => "",
    };
}

/// Shift+Tab: Auto, Plan, Manual. What to say about it.
pub fn nextMode(c: *Coder) []const u8 {
    c.always = false;
    c.yolo = false; // changing mode the usual way ends /yolo
    if (c.ground) |g| g.quiet();
    if (c.planning) {
        c.planning = false;
        c.mode = .manual;
        return "Manual: asks before each change and command";
    }
    if (c.mode == .manual) {
        c.mode = .auto;
        return "Auto: works by itself";
    }
    c.planning = true;
    return "Plan: looks and plans, changes nothing";
}

/// Another chat.
pub fn forget(c: *Coder) void {
    c.always = false;
    c.yolo = false; // a new or resumed chat starts without it
    c.web = false;
    c.private = false;
    c.wish = .{};
    c.outlines.all.clearRetainingCapacity();
    c.quiet.deinit(c.project.gpa);
    if (c.ground) |g| g.forget();
    c.sudo.end();
    c.sudo.told = false;
}

/// The chat's project, and on a ground each one below that it worked in.
pub fn parts(c: *const Coder, a: Allocator) ![]const Own {
    var out: std.ArrayList(Own) = .empty;
    try out.append(a, .{ .p = c.project, .name = if (c.ground) |g| (if (std.mem.eql(u8, g.root, c.home)) "~/" else try std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, g.root, "/"), "/" })) else "" });
    if (c.ground) |g| for (g.rooms.items) |x| try out.append(a, .{ .p = x.project, .name = try std.mem.concat(a, u8, &.{ x.name, "/" }) });
    if (c.notes()) |p| try out.append(a, .{ .p = p, .notes = true });
    return out.items;
}

/// The accounts for /undo go with the chat: each is over, has the conversation's id, goes over
/// into a new one, or is opened again (ground.zig has those of the projects below).
pub fn undoLeave(c: *Coder) void {
    _ = c.behind.settle(c.jobs);
    c.behind.forget();
    c.project.undo.leave();
    if (c.ground) |g| for (g.rooms.items) |x| x.project.undo.leave();
    if (c.notes()) |p| p.undo.leave();
}

pub fn undoNamed(c: *Coder, id: []const u8) !void {
    try c.project.undo.named(id);
    if (c.ground) |g| for (g.rooms.items) |x| try g.named(x, id);
    if (c.notes()) |p| try @import("../../memory/memory.zig").Memory.named(p, id);
}

pub fn undoCut(c: *Coder, l: @import("../../../../agent_tools/undo/undo.zig").Link) !void {
    try c.project.undo.cut(l);
    if (c.ground) |g| for (g.rooms.items) |x| try x.project.undo.cut(l);
    if (c.notes()) |p| try p.undo.cut(l);
}

pub fn undoRenumber(c: *Coder, row: usize) void {
    c.project.undo.renumber(row);
    if (c.ground) |g| for (g.rooms.items) |x| x.project.undo.renumber(row);
    if (c.notes()) |p| p.undo.renumber(row);
}

pub fn undoOpen(c: *Coder, id: []const u8) !void {
    try c.project.undo.open(id);
    if (c.ground) |g| try g.reopen(c, id);
    if (c.memory) |m| try m.reopen(c.project, id);
}

/// The folder the chat is in, for the user: also the project that `cd` led to.
pub fn here(c: *const Coder) []const u8 {
    if (c.ground) |g| return if (g.now) |r| r.project.root else g.root;
    return c.project.root;
}

/// Where commands stand.
pub fn stands(c: *const Coder) []const u8 {
    return if (c.bare()) c.ground.?.spot orelse c.project.root else c.project.root;
}
