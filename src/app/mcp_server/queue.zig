//! Who works in a folder: a task has it to itself, those that only look share it. Also across
//! processes (each program starts a server of its own): locked files in <data>/mcp, which the
//! system lets go of when a process ends. A task in a folder also keeps others out of the
//! folders over and under it, so each folder on the way down is taken as shared.
const std = @import("std");
const private = @import("../../operating_systems/private.zig");
const Allocator = std.mem.Allocator;

pub const Wait = struct {
    ctx: *anyopaque,
    over: *const fn (*anyopaque) bool, // nobody waits for it any more
    waits: *const fn (*anyopaque) void, // it is somebody else's turn
};

pub const Place = struct {
    io: std.Io,
    files: std.ArrayList(std.Io.File) = .empty,
    a: Allocator,

    pub fn leave(p: *Place) void {
        for (p.files.items) |f| f.close(p.io);
        p.files.clearRetainingCapacity();
    }

    /// `root`: the folder's real path. `session`: only one may go on with it at a time.
    /// error.Over: `wait` gave up.
    pub fn enter(a: Allocator, io: std.Io, dir: []const u8, root: []const u8, session: []const u8, alone: bool, wait: Wait) !Place {
        var p: Place = .{ .io = io, .a = a };
        errdefer p.leave();
        try private.dirPath(io, dir);
        while (true) {
            if (try p.all(dir, root, session, alone)) return p;
            p.leave();
            wait.waits(wait.ctx);
            if (wait.over(wait.ctx)) return error.Over;
            try std.Io.sleep(io, .fromMilliseconds(100), .awake);
        }
    }

    fn all(p: *Place, dir: []const u8, root: []const u8, session: []const u8, alone: bool) !bool {
        var i: usize = 0;
        while (std.mem.indexOfAnyPos(u8, root, i, "/\\")) |at| : (i = at + 1) if (at > 0 and !try p.one(dir, root[0..at], false)) return false;
        if (!try p.one(dir, root, alone)) return false;
        return session.len == 0 or try p.one(dir, session, true);
    }

    fn one(p: *Place, dir: []const u8, what: []const u8, alone: bool) !bool {
        const f = std.Io.Dir.cwd().createFile(p.io, try std.fmt.allocPrint(p.a, "{s}/at-{x}", .{ dir, std.hash.Wyhash.hash(0, what) }), .{ .truncate = false, .permissions = private.file_perm, .lock = if (alone) .exclusive else .shared, .lock_nonblocking = true }) catch |e| return if (e == error.WouldBlock) false else e;
        try p.files.append(p.a, f);
        return true;
    }
};

test "mcp server: a task has its folder alone, with what is over and under it; looks share one" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dir = try t.dir.realPathFileAlloc(io, ".", a);
    const Once = struct {
        fn over(_: *anyopaque) bool {
            return true;
        }
        fn waits(_: *anyopaque) void {}
    };
    var x: u8 = 0;
    const w: Wait = .{ .ctx = &x, .over = Once.over, .waits = Once.waits };
    const T = struct { []const u8, []const u8, bool, bool }; // beside a task or a look in /p/a: may it go ahead?
    for ([_]bool{ true, false }) |task| {
        var first = try Place.enter(a, io, dir, "/p/a", "s1", task, w);
        defer first.leave();
        for ([_]T{
            .{ "/p/a", "", true, false },    .{ "/p/a", "", false, !task },
            .{ "/p/a/b", "", true, !task },  .{ "/p", "", true, false },
            .{ "/p/b", "", true, true },     .{ "/p/ab", "", true, true },
            .{ "/p/b", "s1", false, false }, .{ "/p", "", false, true },
        }) |c| {
            errdefer std.debug.print("task={} {s} {s} {}\n", .{ task, c[0], c[1], c[2] });
            if (Place.enter(a, io, dir, c[0], c[1], c[2], w)) |got| {
                var g = got;
                g.leave();
                try std.testing.expect(c[3]);
            } else |e| {
                try std.testing.expectEqual(error.Over, e);
                try std.testing.expect(!c[3]);
            }
        }
    }
}
