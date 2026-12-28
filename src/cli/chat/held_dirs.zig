//! Folders of an agent's that a command made while nobody could be asked (new_dirs.zig): no chat
//! loads their skills until the user takes its line out of ~/.zinc/held-folders: what the names
//! of the files in it came to, a tab, the folder.
const std = @import("std");
const Allocator = std.mem.Allocator;
const cwd = std.Io.Dir.cwd;

fn file(a: Allocator, home: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ home, ".zinc", "held-folders" });
}

fn read(a: Allocator, io: std.Io, home: []const u8) ![]const u8 {
    return cwd().readFileAlloc(io, try file(a, home), a, .limited(1 << 20)) catch |e| if (e == error.OutOfMemory) e else "";
}

/// A hash of the names of all that is in `dir`.
fn names(a: Allocator, io: std.Io, dir: []const u8) !u64 {
    var d = cwd().openDir(io, dir, .{ .iterate = true, .follow_symlinks = false }) catch return 0;
    defer d.close(io);
    var walk = try d.walk(a);
    defer walk.deinit();
    var sum: u64 = 0; // (the order of a folder's files is the drive's own)
    var left: usize = 5000;
    while (left > 0) : (left -= 1) sum +%= std.hash.Wyhash.hash(1, (walk.next(io) catch break orelse break).path);
    return sum;
}

fn pathOf(line: []const u8) []const u8 {
    return line[if (std.mem.indexOfScalar(u8, line, '\t')) |t| t + 1 else line.len..];
}

pub fn add(a: Allocator, io: std.Io, home: []const u8, dir: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, try read(a, io, home), '\n');
    while (it.next()) |l| if (!std.mem.eql(u8, pathOf(l), dir)) try out.print(a, "{s}\n", .{l});
    try out.print(a, "{x}\t{s}\n", .{ try names(a, io, dir), dir });
    try cwd().createDirPath(io, try std.fs.path.join(a, &.{ home, ".zinc" }));
    try cwd().writeFile(io, .{ .sub_path = try file(a, home), .data = out.items });
}

/// Whether `dir` is held, with the files it had then.
pub fn holds(a: Allocator, io: std.Io, home: []const u8, dir: []const u8) !bool {
    var it = std.mem.tokenizeScalar(u8, try read(a, io, home), '\n');
    while (it.next()) |l| if (std.mem.eql(u8, pathOf(l), dir))
        return std.fmt.parseInt(u64, l[0 .. std.mem.indexOfScalar(u8, l, '\t') orelse 0], 16) catch 0 == try names(a, io, dir);
    return false;
}
