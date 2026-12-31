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
    seen: std.ArrayList(struct { at: []const u8, id: Id }) = .empty, // what has to be there in the sandbox

    const Id = @import("../files/held.zig").Held.Id;

    /// `at` in the sandbox is now what is open as `fd`; -1: something else, which is not looked at.
    /// What lay there before, or below it, is no longer to be seen.
    pub fn put(b: *Binds, a: Allocator, io: std.Io, at: []const u8, fd: i32) !void {
        var i = b.seen.items.len;
        while (i > 0) {
            i -= 1;
            if (inside(b.seen.items[i].at, at)) _ = b.seen.orderedRemove(i);
        }
        if (fd >= 0) try b.seen.append(a, .{ .at = at, .id = try @import("../files/held.zig").Held.idOf(io, .{ .handle = fd }) });
    }

    /// The words behind bash's -c: `line` as it is, but first a look whether each folder is the one that
    /// was open. bwrap goes to it by the path it has just then, and a link can stand there by the time
    /// it mounts. From 0.10.0 on it looks itself; Ubuntu 24.04 put --bind-fd into its 0.9.0 without
    /// that, and a command was given the user's files (2026-12-26).
    pub fn checked(b: *const Binds, a: Allocator, comptime line: []const u8, command: []const u8) ![]const []const u8 {
        var v: std.ArrayList([]const u8) = .empty;
        var want: std.ArrayList(u8) = .empty;
        for (b.seen.items, 0..) |x, i| {
            const major, const minor = .{ x.id.dev >> 32, x.id.dev & 0xffff_ffff };
            const dev = (major & 0xffff_f000) << 32 | (major & 0xfff) << 8 | (minor & 0xffff_ff00) << 12 | (minor & 0xff); // as stat(1) has it
            try want.print(a, "{s}{d}:{d}", .{ if (i > 0) "\n" else "", dev, x.id.ino });
        }
        try v.appendSlice(a, &.{ look ++ line, "bash", command, want.items });
        for (b.seen.items) |x| try v.append(a, x.at);
        return v.items;
    }

    const look = "[ \"$(/usr/bin/stat -c %d:%i -- \"${@:3}\" 2>/dev/null)\" = \"$2\" ] || { echo '" ++ moved ++ "'; exit 1; }; set -- \"$1\"; ";
    pub const moved = "[The command did not run: a folder that it is shown was moved or replaced while it started]";

    /// `words` for bwrap, in threes but for --tmpfs: the same with open files.
    pub fn add(b: *Binds, a: Allocator, io: std.Io, v: *std.ArrayList([]const u8), words: []const []const u8) !void {
        var n: usize = 3;
        var i: usize = 0;
        while (i + 1 < words.len) : (i += n) {
            n = if (eql(u8, words[i], "--tmpfs")) 2 else 3;
            if (n == 2) {
                try b.put(a, io, words[i + 1], -1);
                try v.appendSlice(a, words[i..][0..2]);
                continue;
            }
            const from = words[i + 1];
            const list = eql(u8, words[i + 2], @import("../git/gitbox.zig").git_file) and !inside(from, b.root) and !inside(from, b.git);
            if (list or eql(u8, from, "/dev/null")) { // (the user's own list for git: by a link maybe)
                try b.put(a, io, words[i + 2], -1);
                try v.appendSlice(a, words[i..][0..3]);
                continue;
            }
            const fd = b.open(io, from) catch |e| if (eql(u8, words[i], "--ro-bind-try")) continue else return e;
            try b.files.append(a, .{ .handle = fd, .flags = .{ .nonblocking = false } });
            try b.put(a, io, words[i + 2], fd);
            try v.appendSlice(a, &.{ if (eql(u8, words[i], "--bind")) "--bind-fd" else "--ro-bind-fd", try std.fmt.allocPrint(a, "{d}", .{fd}), words[i + 2] });
        }
    }

    /// Through no link, whatever stands there by now.
    fn open(b: *const Binds, io: std.Io, p: []const u8) !i32 {
        const openIn = @import("../undo/listing.zig").openIn;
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

test "binds: what the sandbox has to show is the last thing put at each place" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var d = std.testing.tmpDir(.{});
    defer d.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "x", "y" }) |n| try d.dir.createDirPath(io, n);
    const x, const y = .{ try d.dir.openDir(io, "x", .{}), try d.dir.openDir(io, "y", .{}) };
    defer x.close(io);
    defer y.close(io);
    var b: Binds = .{ .root = "/p", .top = -1, .git = "" };
    for ([_]struct { []const u8, i32 }{ .{ "/p", x.handle }, .{ "/p/a", x.handle }, .{ "/p/ab", x.handle }, .{ "/p/a/in", x.handle }, .{ "/p/a", y.handle }, .{ "/p/ab", -1 }, .{ "/q", y.handle } }) |o| try b.put(a, io, o[0], o[1]);
    var at: std.ArrayList(u8) = .empty;
    for (b.seen.items) |s| try at.print(a, "{s} ", .{s.at});
    try std.testing.expectEqualStrings("/p /p/a /q ", at.items);
    // the same numbers as stat(1), and a folder that is another one stops the command
    const top = try d.dir.realPathFileAlloc(io, ".", a);
    b.seen.clearRetainingCapacity();
    try b.put(a, io, try std.fs.path.join(a, &.{ top, "x" }), x.handle);
    for ([_]struct { i32, []const u8 }{ .{ y.handle, "ran a b 1\n" }, .{ x.handle, Binds.moved ++ "\n" } }) |o| {
        try b.put(a, io, try std.fs.path.join(a, &.{ top, "y" }), o[0]);
        const v = try std.mem.concat(a, []const u8, &.{ &.{ "/usr/bin/bash", "-c" }, try b.checked(a, "echo \"$1\" $#", "ran a b") });
        try std.testing.expectEqualStrings(o[1], (try std.process.run(a, io, .{ .argv = v })).stdout);
    }
}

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
