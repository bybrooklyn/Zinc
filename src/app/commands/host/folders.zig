//! Approved folders for `zn host`: a small JSON file in the data folder
//! (`host-folders.json`). Only this computer's own command line (`zn host allow` /
//! `forget`) changes it; the web server only reads it. A project may be an approved
//! folder itself or a folder directly inside one. Anything else is refused, after
//! links are resolved, so a link that leads outside an approved folder is outside.
const std = @import("std");
const Allocator = std.mem.Allocator;
const config = @import("../../../config.zig");
const private = @import("../../../operating_systems/private.zig");

pub const file_name = "host-folders.json";

const Disk = struct { folders: []const []const u8 = &.{} };

pub fn path(a: Allocator, io: std.Io, home: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ home, config.dataDirName(io, home), file_name });
}

/// The approved folders, as stored (canonical absolute paths). Missing file: none.
/// A file that is not that shape is error.Damaged.
pub fn load(a: Allocator, io: std.Io, home: []const u8) ![]const []const u8 {
    const file = try path(a, io, home);
    const text = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(1 << 20)) catch |e| return if (e == error.FileNotFound) &.{} else e;
    const disk = std.json.parseFromSliceLeaky(Disk, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return error.Damaged;
    return disk.folders;
}

pub fn save(a: Allocator, io: std.Io, home: []const u8, folders: []const []const u8) !void {
    const file = try path(a, io, home);
    if (std.fs.path.dirname(file)) |d| try private.dirPath(io, d);
    try private.replace(io, file, try std.json.Stringify.valueAlloc(a, Disk{ .folders = folders }, .{ .whitespace = .indent_2 }));
}

/// `name` as one folder name, never a path: no empty, ".", "..", slash, backslash,
/// control character or a leading/trailing space.
pub fn nameOk(name: []const u8) bool {
    if (name.len == 0 or name.len > 255) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    if (name[0] == ' ' or name[name.len - 1] == ' ') return false;
    for (name) |c| if (c == '/' or c == '\\' or c < 0x20 or c == 0x7f) return false;
    return true;
}

/// The canonical (link-resolved) path of an existing directory.
pub fn canonicalDir(a: Allocator, io: std.Io, dir: []const u8) ![]u8 {
    const real = try std.Io.Dir.cwd().realPathFileAlloc(io, dir, a);
    const st = try std.Io.Dir.cwd().statFile(io, real, .{});
    if (st.kind != .directory) return error.NotADirectory;
    return real;
}

/// Approve `given` (made canonical). Returns the canonical path.
pub fn add(a: Allocator, io: std.Io, home: []const u8, given: []const u8) ![]u8 {
    const canon = try canonicalDir(a, io, given);
    var list: std.ArrayList([]const u8) = .empty;
    for (try load(a, io, home)) |f| {
        if (std.mem.eql(u8, f, canon)) return canon;
        try list.append(a, f);
    }
    try list.append(a, canon);
    try save(a, io, home, list.items);
    return canon;
}

/// Stop approving `given`. True: it was approved. A folder that no longer exists is
/// matched by its resolved absolute name, so it can still be forgotten.
pub fn remove(a: Allocator, io: std.Io, home: []const u8, given: []const u8) !bool {
    const want = canonicalDir(a, io, given) catch |e| blk: {
        if (e != error.FileNotFound) return e;
        break :blk try absoluteName(a, io, given);
    };
    var list: std.ArrayList([]const u8) = .empty;
    var found = false;
    for (try load(a, io, home)) |f| {
        if (std.mem.eql(u8, f, want)) {
            found = true;
        } else {
            try list.append(a, f);
        }
    }
    if (found) try save(a, io, home, list.items);
    return found;
}

fn absoluteName(a: Allocator, io: std.Io, given: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(given)) return std.fs.path.resolve(a, &.{given});
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", a);
    return std.fs.path.resolve(a, &.{ cwd, given });
}

/// An approved root as stored, canonicalised now (the folder may have moved, or the
/// file been edited): null when it cannot be resolved to a directory.
fn canonRoot(a: Allocator, io: std.Io, root: []const u8) ?[]u8 {
    return canonicalDir(a, io, root) catch null;
}

/// The folder `given` names, when it may be a project: an approved folder itself, or
/// a folder directly inside one. Links are resolved first, so a link out is refused
/// and a link to another folder inside the same root names that folder. The
/// canonical path is returned.
pub fn resolveOpen(a: Allocator, io: std.Io, roots: []const []const u8, given: []const u8) ![]u8 {
    const real = try canonicalDir(a, io, given);
    for (roots) |r| {
        const root = canonRoot(a, io, r) orelse continue;
        const parent = std.fs.path.dirname(real) orelse continue;
        if (std.mem.eql(u8, real, root) or std.mem.eql(u8, parent, root)) return real;
    }
    return error.NotAllowed;
}

/// Make a new folder `name` directly inside the approved folder `root_given`.
/// Returns its canonical path. The folder must not be there already.
pub fn create(a: Allocator, io: std.Io, roots: []const []const u8, root_given: []const u8, name: []const u8) ![]u8 {
    if (!nameOk(name)) return error.BadName;
    const want = try canonicalDir(a, io, root_given);
    var root: ?[]u8 = null;
    for (roots) |r| {
        const c = canonRoot(a, io, r) orelse continue;
        if (std.mem.eql(u8, c, want)) root = c;
    }
    const inside = root orelse return error.NotAllowed;
    const candidate = try std.fmt.allocPrint(a, "{s}/{s}", .{ inside, name });
    std.Io.Dir.cwd().access(io, candidate, .{}) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
    try std.Io.Dir.cwd().createDir(io, candidate, .default_dir);
    // what was made is checked again, links resolved: it must sit in the root
    const real = try canonicalDir(a, io, candidate);
    const parent = std.fs.path.dirname(real) orelse return error.NotAllowed;
    if (!std.mem.eql(u8, parent, inside)) {
        discardMade(io, candidate);
        return error.NotAllowed;
    }
    return real;
}

/// Remove the folder create() just made, by the name it was made with, never by the
/// path it resolved to: rmdir on a link fails instead of deleting the folder the link
/// names (what was there when the check above failed may be a link put in its place).
fn discardMade(io: std.Io, candidate: []const u8) void {
    std.Io.Dir.cwd().deleteDir(io, candidate) catch {};
}

pub const Project = struct {
    name: []const u8, // the folder's own name
    path: []const u8, // canonical absolute path
    root: []const u8, // the approved folder it belongs to
};

/// Every project: each approved folder, then its folders directly inside it (links
/// resolved, ones leading out left out), sorted by name within a root. A root that
/// is gone is skipped.
pub fn projects(a: Allocator, io: std.Io, roots: []const []const u8) ![]Project {
    var out: std.ArrayList(Project) = .empty;
    for (roots) |r| {
        const root = canonRoot(a, io, r) orelse continue;
        try out.append(a, .{ .name = std.fs.path.basename(root), .path = root, .root = root });
        var kids: std.ArrayList(Project) = .empty;
        var d = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch continue;
        var it = d.iterate();
        while (try it.next(io)) |entry| {
            if (kids.items.len >= 500) break;
            const given = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, entry.name });
            const real = canonicalDir(a, io, given) catch continue;
            const parent = std.fs.path.dirname(real) orelse continue;
            if (!std.mem.eql(u8, parent, root)) continue;
            try kids.append(a, .{ .name = std.fs.path.basename(real), .path = real, .root = root });
        }
        d.close(io);
        std.mem.sort(Project, kids.items, {}, struct {
            fn lt(_: void, x: Project, y: Project) bool {
                return std.mem.lessThan(u8, x.name, y.name) or (std.mem.eql(u8, x.name, y.name) and std.mem.lessThan(u8, x.path, y.path));
            }
        }.lt);
        try out.appendSlice(a, kids.items);
    }
    return out.items;
}

test "host folders: discarding a made folder never deletes through a link" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    try tmp.dir.createDirPath(io, "target");
    const base = try tmp.dir.realPathFileAlloc(io, ".", aa);
    try tmp.dir.symLink(io, try std.fmt.allocPrint(aa, "{s}/target", .{base}), "link", .{});
    // discarding by the candidate name: the link goes nowhere, the folder it names stands
    discardMade(io, try std.fmt.allocPrint(aa, "{s}/link", .{base}));
    try std.testing.expect((try tmp.dir.statFile(io, "target", .{})).kind == .directory);
    // and a folder that was made is removed as before
    try tmp.dir.createDir(io, "made", .default_dir);
    discardMade(io, try std.fmt.allocPrint(aa, "{s}/made", .{base}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "made", .{}));
}
