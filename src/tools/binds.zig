//! The project's folders, bound into the sandbox as they are open here and not by their paths.
//! bwrap looks a path up by itself and goes through links, and a command that still runs in the
//! background can put one there just then: the next sandbox had a folder of the user's from
//! outside the project in it, to write in (2026-12-24, in one start of four).
const std = @import("std");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const linux = std.os.linux;

pub const Binds = struct {
    root: []const u8,
    top: i32, // that folder, open
    git: []const u8, // git's folder, where commands write too ("": none)
    files: std.ArrayList(std.Io.File) = .empty, // what bwrap has to inherit

    /// `words` for bwrap, in threes but for --tmpfs: the same with open files.
    pub fn add(b: *Binds, a: Allocator, io: std.Io, v: *std.ArrayList([]const u8), words: []const []const u8) !void {
        var n: usize = 3;
        var i: usize = 0;
        while (i + 1 < words.len) : (i += n) {
            n = if (eql(u8, words[i], "--tmpfs")) 2 else 3;
            if (n == 2) {
                try v.appendSlice(a, words[i..][0..2]);
                continue;
            }
            const from = words[i + 1];
            const list = eql(u8, words[i + 2], @import("gitbox.zig").git_file) and !inside(from, b.root) and !inside(from, b.git);
            if (list or eql(u8, from, "/dev/null")) { // (the user's own list for git: by a link maybe)
                try v.appendSlice(a, words[i..][0..3]);
                continue;
            }
            const fd = b.open(io, from) catch |e| if (eql(u8, words[i], "--ro-bind-try")) continue else return e;
            try b.files.append(a, .{ .handle = fd, .flags = .{ .nonblocking = false } });
            try v.appendSlice(a, &.{ if (eql(u8, words[i], "--bind")) "--bind-fd" else "--ro-bind-fd", try std.fmt.allocPrint(a, "{d}", .{fd}), words[i + 2] });
        }
    }

    /// Through no link, whatever stands there by now.
    fn open(b: *const Binds, io: std.Io, p: []const u8) !i32 {
        const openIn = @import("listing.zig").openIn;
        const how: linux.O = .{ .PATH = true, .CLOEXEC = true };
        const slash = try std.Io.Dir.openDirAbsolute(io, "/", .{}); // (fails too when no more files can be open)
        defer slash.close(io);
        if (!inside(p, b.root)) return openIn(slash.handle, p[1..], how) catch error.FolderMoved;
        return openIn(b.top, if (p.len > b.root.len) p[b.root.len + 1 ..] else ".", how) catch error.FolderMoved;
    }

    pub fn close(b: *Binds, io: std.Io) void {
        for (b.files.items) |f| f.close(io);
    }
};

fn inside(p: []const u8, dir: []const u8) bool {
    return dir.len > 0 and std.mem.startsWith(u8, p, dir) and (p.len == dir.len or p[dir.len] == '/');
}

/// For a bwrap that takes only paths (`--bind-fd` came with 0.10.0, and with 0.6.3 for the old
/// branch): a sandbox starts only while no other command can write in the project, so that none
/// is there to put a link in the way. The lock is on the folder itself, so another Zinc counts too.
pub const Turn = struct {
    a: Allocator = undefined,
    fds: std.ArrayList(i32) = .empty,
    held: std.ArrayList([]const u8) = .empty, // to read: once is enough

    /// `writes`: the command can change files in `root`. `named`: folders elsewhere that it is shown.
    pub fn take(a: Allocator, root: []const u8, writes: bool, named: []const []const u8) !Turn {
        if (comptime @import("builtin").os.tag != .linux) return .{};
        var t: Turn = .{ .a = a };
        errdefer t.done();
        // a project around this one: its commands write here as well
        try t.lock(std.fs.path.dirname(root) orelse return t, std.posix.LOCK.SH);
        for (named) |p| if (!inside(p, root)) try t.lock(p, std.posix.LOCK.SH);
        if (writes) try t.one(root, std.posix.LOCK.EX);
        return t;
    }

    /// `p` and all folders over it.
    fn lock(t: *Turn, p: []const u8, how: i32) !void {
        var at: ?[]const u8 = p;
        while (at) |x| : (at = std.fs.path.dirname(x)) {
            for (t.held.items) |y| {
                if (eql(u8, x, y)) return; // and what lies over it
            }
            try t.held.append(t.a, x);
            t.one(x, how) catch |e| if (e != error.FolderMoved) return e; // a file, or shut to us and so to a command
        }
    }

    fn one(t: *Turn, p: []const u8, how: i32) !void {
        const rc = linux.open(&(try std.posix.toPosixPath(p)), .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return error.FolderMoved;
        try t.fds.append(t.a, @intCast(rc));
        if (linux.errno(linux.flock(@intCast(rc), how | std.posix.LOCK.NB)) != .SUCCESS) return error.BwrapTooOld;
    }

    pub fn done(t: *Turn) void {
        for (t.fds.items) |fd| _ = linux.close(fd);
        t.fds.clearRetainingCapacity();
    }
};

test "binds: for an old bwrap, one command at a time in a project and in those around it" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var d = std.testing.tmpDir(.{});
    defer d.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "a/in", "b" }) |x| try d.dir.createDirPath(io, x);
    const top = try d.dir.realPathFileAlloc(io, ".", a);
    const pa, const in, const pb = .{ try std.fs.path.join(a, &.{ top, "a" }), try std.fs.path.join(a, &.{ top, "a/in" }), try std.fs.path.join(a, &.{ top, "b" }) };
    var x = try Turn.take(a, pa, true, &.{});
    for ([_]struct { []const u8, bool }{ .{ pa, true }, .{ in, true }, .{ in, false } }) |o| try std.testing.expectError(error.BwrapTooOld, Turn.take(a, o[0], o[1], &.{}));
    try std.testing.expectError(error.BwrapTooOld, Turn.take(a, pb, false, &.{in})); // it is shown a folder of that project
    var y = try Turn.take(a, pb, true, &.{});
    y.done();
    x.done();
    x.done();
    var z = try Turn.take(a, in, true, &.{});
    try std.testing.expectError(error.BwrapTooOld, Turn.take(a, pa, true, &.{}));
    z.done();
    var w = try Turn.take(a, pa, true, &.{});
    w.done();
}
