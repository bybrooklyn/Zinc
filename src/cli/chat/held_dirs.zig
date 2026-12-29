//! Folders of an agent's that a command made while nobody could be asked (new_dirs.zig): no chat
//! loads skills from them until the user takes their line out of ~/.zinc/held-folders, whatever
//! is in them by then. A line is a folder's path.
const std = @import("std");
const Allocator = std.mem.Allocator;
const cwd = std.Io.Dir.cwd;

fn file(a: Allocator, home: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ home, ".zinc", "held-folders" });
}

/// The folders held, a line each. A file that is there and cannot be read is an error: nothing
/// is loaded then, and nothing is written over it.
pub fn list(a: Allocator, io: std.Io, home: []const u8) ![]const u8 {
    return cwd().readFileAlloc(io, try file(a, home), a, .limited(1 << 20)) catch |e| if (e == error.FileNotFound) "" else e;
}

/// Whether `dir` is held in `lines` (`list`): it is one of them, or lies below one.
pub fn holds(lines: []const u8, dir: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, lines, '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, dir, l) and (dir.len == l.len or std.fs.path.isSep(dir[l.len]))) return true;
    return false;
}

pub fn add(a: Allocator, io: std.Io, home: []const u8, dir: []const u8) !void {
    const had = try list(a, io, home);
    var it = std.mem.tokenizeScalar(u8, had, '\n');
    while (it.next()) |l| if (std.mem.eql(u8, l, dir)) return;
    try cwd().createDirPath(io, try std.fs.path.join(a, &.{ home, ".zinc" }));
    try cwd().writeFile(io, .{ .sub_path = try file(a, home), .data = try std.fmt.allocPrint(a, "{s}{s}{s}\n", .{ had, if (had.len > 0 and had[had.len - 1] != '\n') "\n" else "", dir }) });
}
