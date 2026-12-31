//! The folders in which agents keep skills, hooks and settings. Skills are loaded from them
//! (skills.zig) and the guards hold them shut (shell*.zig, rules_auto.zig, dots.zig, coder.zig):
//! one list for both.
const std = @import("std");
const cwd = std.Io.Dir.cwd;
const Allocator = std.mem.Allocator;

pub const names = [_][]const u8{ ".zinc", ".claude", ".agents" };

/// Where skills.zig looks, in each folder.
pub const skills = blk: {
    var out: [names.len][]const u8 = undefined;
    for (names, &out) |n, *o| o.* = n ++ "/skills";
    break :blk out;
};

/// Whether a name on the way to `path` is one that an agent, git or the shell reads to start
/// something. (Not the working folders that Claude Code keeps in .claude/worktrees: they are projects.)
pub fn of(path: []const u8) bool {
    const trees = "/.claude/worktrees/";
    const r = if (std.mem.lastIndexOf(u8, path, trees)) |i| path[i + trees.len ..] else path;
    var it = std.mem.tokenizeAny(u8, r, "/\\");
    while (it.next()) |x| {
        const w = std.mem.trimEnd(u8, x, ". "); // (Windows drops these)
        for (names ++ [_][]const u8{ ".q4z", ".husky", ".mcp.json", ".envrc" }) |n| if (std.ascii.eqlIgnoreCase(w, n)) return true;
    }
    return false;
}

/// What no command may write in `root`: those of the folders that are there, and where a link to
/// one, or to the skills in one, leads. A new one is asked about after the command (new_dirs.zig).
pub fn shut(a: Allocator, io: std.Io, root: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (names ++ skills, 0..) |n, i| {
        const p = try std.fs.path.join(a, &.{ root, n });
        _ = cwd().statFile(io, p, .{ .follow_symlinks = false }) catch continue;
        if (i < names.len) try out.append(a, p);
        const real = cwd().realPathFileAlloc(io, p, a) catch continue;
        if (!std.mem.eql(u8, real, p)) try out.append(a, real);
    }
    return out.items;
}

/// Whether the file `at` (its real path) lies in one of `shut`.
pub fn holds(a: Allocator, io: std.Io, root: []const u8, at: []const u8) !bool {
    for (try shut(a, io, root)) |d| {
        if (std.mem.startsWith(u8, at, d) and (at.len == d.len or std.fs.path.isSep(at[d.len]))) return true;
    }
    return false;
}
