//! Whether /undo brings back everything a command is about to delete (rules.zig asks before it
//! would ask the user). What git does not hold is copied here and now, without the time limit
//! that a command's own copies have, so a yes is no guess.
const std = @import("std");
const listing = @import("listing.zig");
const undo_zig = @import("undo.zig");
const Undo = undo_zig.Undo;

const max_wait = 3000; // ms for the copies; then the user is asked
const max_sum = @import("undo_copies.zig").max_copies; // what one command may leave in the pack (undo_watch.zig)

/// All of `path`, an absolute one; `like`: only what that pattern names in the folder `path`.
pub fn covers(u: *Undo, path: []const u8, like: ?[]const u8) !bool {
    if (comptime @import("builtin").os.tag != .linux) return false;
    if (u.base.len == 0 or !std.mem.startsWith(u8, path, u.root)) return false;
    if (path.len > u.root.len and path[u.root.len] != '/') return false;
    const rel = std.mem.trim(u8, path[u.root.len..], "/");
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer ar.deinit();
    const a = ar.allocator();
    _ = u.copies.settle(u.io, max_wait);
    const l = try listing.take(a, u.io, u.dir, try listing.Repo.find(a, u.io, u.root), u.home, u.look);
    if (l.over or l.shut.items.len > 0) return false;
    try u.copies.fill(u, a, l.all.items, max_wait);
    var sum: u64 = 0;
    var big: u64 = 0; // of clones
    if (like == null and try repo(u, a, rel)) return false;
    for (l.all.items) |*e| {
        if (!within(e.path, rel)) {
            if (e.out == .ignored and within(rel, e.path)) return false; // in a folder nobody looks into
            continue;
        }
        if (like) |g| {
            const in = std.mem.trimStart(u8, e.path[rel.len..], "/");
            if (in.len == 0 or !may(g, std.mem.sliceTo(in, '/'))) continue;
        }
        if (e.out == .build) continue;
        if (e.out == .ignored) return false;
        if (e.kind == .dir and try repo(u, a, e.path)) return false;
        if (e.kind != .file or (e.oid.len == u.idLen() and !e.racy)) continue;
        if (e.clone != 0) {
            big += e.size;
            if (big > u.max_big) return false;
            continue;
        }
        sum += e.size;
        if (e.at == null or sum > max_sum) return false;
    }
    return true;
}

/// A repository of its own: the listing does not go into its .git.
fn repo(u: *Undo, a: std.mem.Allocator, rel: []const u8) !bool {
    if (rel.len == 0) return false; // .git of the project is asked about by itself
    u.dir.access(u.io, try std.fs.path.join(a, &.{ rel, ".git" }), .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn within(p: []const u8, dir: []const u8) bool {
    return dir.len == 0 or (std.mem.startsWith(u8, p, dir) and (p.len == dir.len or p[dir.len] == '/'));
}

/// Whether the pattern may name it: by its letters before the first wildcard and after the last.
fn may(g: []const u8, name: []const u8) bool {
    if (std.mem.indexOfScalar(u8, g, '\\') != null) return true;
    const first = std.mem.indexOfAny(u8, g, "*?[") orelse return true;
    if (!std.mem.startsWith(u8, name, g[0..first])) return false;
    if (std.mem.indexOfAny(u8, g, "/[(") != null) return true;
    return std.mem.endsWith(u8, name, g[std.mem.lastIndexOfAny(u8, g, "*?").? + 1 ..]);
}

test "undo: a pattern names a file by both its ends" {
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "*", "a", true },   .{ "*.txt", "a.txt", true },  .{ "*.txt", "a.md", false },   .{ "a*", "ab", true },
        .{ "a*", "b", false }, .{ "x[12].c", "x1.c", true }, .{ "x[12].c", "y1.c", false }, .{ "s*/b", "src", true },
    }) |t| try std.testing.expectEqual(t[2], may(t[0], t[1]));
}
