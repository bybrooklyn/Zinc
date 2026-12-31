//! /diff: what is different in the project's files since this chat began, put together from what
//! /undo keeps: the user's own changes from before are not in it, and what was changed and
//! changed back is not either. "/diff NAME": only the files with that in their path.
const std = @import("std");
const Chat = @import("../repl.zig").Chat;
const Coder = @import("../coding/coder.zig").Coder;
const line_diff = @import("../../../agent_tools/files/line_diff.zig");
const undo_apply = @import("../../../agent_tools/undo/undo_apply.zig");
const undo_git = @import("../../../agent_tools/undo/undo_git.zig");
const listing = @import("../../../agent_tools/undo/listing.zig");
const tools = @import("../coding/tools.zig");
const Allocator = std.mem.Allocator;

const most_rows = 400; // of all files together: past that their names and counts alone
const max_file = 1 << 20;

pub const One = struct {
    path: []const u8,
    how: []const u8, // Changed, Created, Deleted
    said: []const u8 = "", // instead of lines
    d: line_diff.Hunks = .{ .hunks = &.{}, .add = 0, .del = 0 },
};

/// The files that are different now, by path.
pub fn all(a: Allocator, k: *const Coder, name: []const u8) ![]One {
    var out: std.ArrayList(One) = .empty;
    for (try k.parts(a)) |p| if (!p.notes) try part(a, p, name, &out); // (in no project: each one below that it worked in)
    std.mem.sort(One, out.items, {}, struct {
        fn less(_: void, x: One, y: One) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.less);
    return out.items;
}

fn part(a: Allocator, own: Coder.Own, name: []const u8, out: *std.ArrayList(One)) !void {
    const u = &own.p.undo;
    const items = try undo_apply.plan(u, a, 0);
    var git: std.ArrayList(*undo_apply.Item) = .empty;
    for (items) |*x| if (x.to == .file and x.to.file.oid != null and !x.to.file.kept()) try git.append(a, x);
    if (comptime listing.works) if (git.items.len > 0) undo_git.fetch(u, a, git.items) catch |e| if (e == error.OutOfMemory) return e;
    for (items) |*x| {
        const path = if (own.name.len > 0) try std.mem.concat(a, u8, &.{ own.name, x.path }) else x.path;
        if (name.len > 0 and std.mem.indexOf(u8, path, name) == null) continue;
        const now: ?[]const u8 = own.p.loadMax(a, x.path, max_file) catch |e| switch (e) {
            error.FileNotFound => null,
            error.OutOfMemory => return e,
            else => {
                if (x.to == .file or x.from == .file) try out.append(a, .{ .path = path, .how = "Changed", .said = "too large, or no text" });
                continue;
            },
        };
        if (x.to != .file) {
            if (now == null or x.to != .none) continue; // a folder, a link, or it is gone again
            try out.append(a, .{ .path = path, .how = "Created", .d = if (plain(now.?)) try line_diff.hunks(a, "", now.?, 3) else .{ .hunks = &.{}, .add = 0, .del = 0 }, .said = if (plain(now.?)) "" else "no text" });
            continue;
        }
        const was = if (x.to.file.size > max_file) null else u.text(a, x.to.file) catch null;
        const how = if (now == null) "Deleted" else "Changed";
        if (was == null or !plain(was.?) or !plain(now orelse "")) {
            if (now != null and was != null and std.mem.eql(u8, was.?, now.?)) continue;
            try out.append(a, .{ .path = path, .how = how, .said = if (was == null) "what was in it before is not kept" else "no text" });
            continue;
        }
        const d = try line_diff.hunks(a, was.?, now orelse "", 3);
        if (now != null and d.hunks.len == 0) continue; // it is as it was
        try out.append(a, .{ .path = path, .how = how, .d = d });
    }
}

fn plain(s: []const u8) bool {
    return std.mem.indexOfScalar(u8, s, 0) == null and std.unicode.utf8ValidateSlice(s);
}

pub fn run(c: *Chat, name: []const u8) !void {
    const k = c.coder orelse return c.note("/diff needs a project.", .{});
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const list = try all(ar.allocator(), k, name);
    if (list.len == 0) return if (name.len > 0) c.note("No changes in {s} since this chat began.", .{name}) else c.note("No changes since this chat began.", .{});
    var rows: usize = 0;
    var add: usize = 0;
    var del: usize = 0;
    for (list) |x| {
        for (x.d.hunks) |h| rows += std.mem.count(u8, h, "\n");
        add += x.d.add;
        del += x.d.del;
    }
    const whole = rows <= most_rows or list.len == 1;
    const w = c.log;
    if (c.disp.docked) try c.disp.gap(.page);
    for (list, 0..) |x, n| {
        if (whole and n > 0) try w.writeByte('\n');
        try c.disp.file(w, x.how, x.path, x.d.add, x.d.del, x.said);
        if (whole and !std.mem.eql(u8, x.how, "Deleted")) for (x.d.hunks, 0..) |h, i| {
            if (i > 0) try w.writeByte('\n');
            try tools.renderHunk(w, h, c.disp.looks(x.path));
        };
    }
    if (whole and list.len > 1 and !c.disp.docked) try w.writeByte('\n'); // (else the gap before the sum is one)
    try w.flush();
    if (list.len > 1) try c.note("{d} files, +{d} -{d} since this chat began", .{ list.len, add, del });
    if (!whole) try c.note("/diff NAME shows the lines of one of them.", .{});
}
