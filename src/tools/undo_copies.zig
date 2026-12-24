//! The files git does not hold, copied before a command can change them (undo_watch.zig): once,
//! and again when they have changed. One file without a name holds them all and goes with this
//! process. 5,000 files take about 15 ms, so there is no need for reflinks (58 ms).
const std = @import("std");
const linux = std.os.linux;
const libc = @import("../sys/pc.zig").c;
const listing = @import("listing.zig");
const Undo = @import("undo.zig").Undo;
const Entry = listing.Entry;
const Allocator = std.mem.Allocator;

const max_file = @import("undo.zig").max_file;
const max_copies = 128 << 20; // of files before a command: 10,000 of source code
const min_free = 1 << 30; // of the drive, or nothing is copied

/// The files git does not hold, as they last were.
pub const Copies = struct {
    file: ?std.Io.File = null,
    end: u64 = 0,
    map: std.StringHashMapUnmanaged(At) = .empty,
    short: bool = false, // time ran out before all were copied
    ahead: ?std.Thread = null, // copies while the model writes (readAhead)
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),

    const At = struct { at: u64, size: u64, ino: u64, mtime: i64, ctime: i64 };

    pub fn deinit(c: *Copies, gpa: Allocator, io: std.Io) void {
        _ = c.settle(io, 0);
        c.empty(gpa);
        c.map.deinit(gpa);
        if (c.file) |f| f.close(io);
        c.* = .{};
    }

    /// The thread that reads ahead is over; it may have `ms` more. Returned: how much of it is left.
    pub fn settle(c: *Copies, io: std.Io, ms: usize) usize {
        const t = c.ahead orelse return ms;
        var left = ms;
        while (left > 0 and !c.done.load(.acquire)) : (left -= 1) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch break;
        c.stop.store(true, .release);
        t.join();
        c.ahead = null;
        c.stop.store(false, .release);
        c.done.store(false, .release);
        return left;
    }

    fn empty(c: *Copies, gpa: Allocator) void {
        var it = c.map.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        c.map.clearRetainingCapacity();
        c.end = 0;
    }

    /// A copy of every file in `list` that git does not hold: `at`, or `no` says why not.
    /// `ms`: what it may take, or null.
    pub fn fill(c: *Copies, u: *Undo, a: Allocator, list: []Entry, ms: ?i64) !void {
        c.short = false;
        var need: std.ArrayList(*Entry) = .empty;
        var sum: u64 = 0;
        var used: u64 = 0;
        for (list) |*e| {
            if (e.kind != .file or e.out != .no or (e.oid.len == u.idLen() and !e.racy)) continue;
            if (c.map.get(e.path)) |x| if (x.size == e.size and x.ino == e.ino and x.mtime == e.mtime and x.ctime == e.ctime) {
                e.at = x.at;
                used += e.size;
                continue;
            };
            if (e.size > max_file) {
                e.no = .large;
                continue;
            }
            sum += e.size;
            try need.append(a, e);
        }
        if (need.items.len == 0) return;
        if (c.file == null or (c.end - used > max_copies / 2 and c.end + sum > max_copies)) try c.new(u, a, list, &need); // mostly old ones
        if (c.end + sum > max_copies) std.mem.sort(*Entry, need.items, {}, struct { // most files, then: the small ones
            fn less(_: void, x: *Entry, y: *Entry) bool {
                return x.size < y.size;
            }
        }.less);
        const full = free(c.file.?) < min_free + sum;
        const until = if (ms) |x| listing.clock(.MONOTONIC) + x * std.time.ns_per_ms else std.math.maxInt(i64);
        const buf = try a.alloc(u8, 1 << 20);
        var have: usize = 0;
        for (need.items) |e| {
            if (!c.short and (c.stop.load(.acquire) or listing.clock(.MONOTONIC) > until)) c.short = true;
            if (full or c.short or c.end + have + e.size > max_copies) {
                e.no = if (full) .full else .much;
                continue;
            }
            const at = c.end + have;
            const n = c.one(u, e, buf, &have) catch null;
            if (n != e.size) {
                e.no = .lost;
                continue;
            }
            e.at = at;
            // what may still change within the same tick is read again next time
            const settled = e.ctime < listing.clock(.REALTIME_COARSE) - listing.tick;
            const g = try c.map.getOrPut(u.gpa, e.path);
            if (!g.found_existing) g.key_ptr.* = u.gpa.dupe(u8, e.path) catch |x| {
                c.map.removeByPtr(g.key_ptr);
                return x;
            };
            g.value_ptr.* = .{ .at = at, .size = e.size, .ino = e.ino, .mtime = e.mtime, .ctime = if (settled) e.ctime else 0 };
        }
        try c.file.?.writePositionalAll(u.io, buf[0..have], c.end);
        c.end += have;
    }

    /// Read one file into `buf` (emptied into the copies when it is full): its bytes. What it is
    /// like is taken anew, with the bytes.
    fn one(c: *Copies, u: *Undo, e: *Entry, buf: []u8, have: *usize) !usize {
        const fd = try listing.openIn(u.dir.handle, e.path, .{ .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true });
        defer _ = linux.close(fd);
        const from = have.*;
        var gone: usize = 0;
        while (true) {
            if (have.* == buf.len) {
                try c.file.?.writePositionalAll(u.io, buf, c.end);
                c.end += buf.len;
                gone += buf.len;
                have.* = 0;
            }
            const n = linux.read(fd, buf[have.*..].ptr, buf.len - have.*);
            if (linux.errno(n) != .SUCCESS) return error.ReadFailed;
            if (n == 0) break;
            have.* += n;
            if (gone + have.* - from > max_file) return error.ReadFailed;
        }
        const now = listing.stat(fd, "") orelse return error.ReadFailed;
        if (now.mtime != e.mtime or now.size != e.size) return error.ReadFailed; // somebody writes to it right now
        return gone + have.* - from;
    }

    /// A new file for the copies; those of the last one that still count are read again.
    fn new(c: *Copies, u: *Undo, a: Allocator, list: []Entry, need: *std.ArrayList(*Entry)) !void {
        try @import("../sys/private.zig").dirPath(u.io, u.base);
        const rc = linux.openat(linux.AT.FDCWD, try a.dupeSentinel(u8, u.base, 0), .{ .ACCMODE = .RDWR, .TMPFILE = true, .DIRECTORY = true, .CLOEXEC = true }, 0o600);
        const f: std.Io.File = if (linux.errno(rc) == .SUCCESS) .{ .handle = @intCast(rc), .flags = .{ .nonblocking = false } } else blk: {
            const p = try std.fmt.allocPrint(a, "{s}/copies-{d}", .{ u.base, libc.getpid() });
            const x = try std.Io.Dir.cwd().createFile(u.io, p, .{ .read = true, .permissions = @import("../sys/private.zig").file_perm });
            std.Io.Dir.cwd().deleteFile(u.io, p) catch {};
            break :blk x;
        };
        if (c.file) |old| old.close(u.io);
        c.file = f;
        c.empty(u.gpa);
        for (list) |*e| if (e.at != null) {
            e.at = null;
            try need.append(a, e);
        };
    }
};

/// Copy what will be needed while the model goes on, so that the first command does not wait
/// for it: a folder without git, 20,000 files not read since the computer started.
pub fn readAhead(u: *Undo) void {
    if (comptime @import("builtin").os.tag != .linux) return;
    if (u.base.len == 0 or u.copies.ahead != null) return;
    _ = u.idLen(); // the thread only reads it
    u.copies.ahead = std.Thread.spawn(.{}, struct {
        fn run(x: *Undo) void {
            defer x.copies.done.store(true, .release);
            var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer ar.deinit();
            const a = ar.allocator();
            const l = listing.take(a, x.io, x.dir, listing.Repo.find(a, x.io, x.root) catch return, x.home, .{ .stop = &x.copies.stop }) catch return;
            if (!l.over) x.copies.fill(x, a, l.all.items, null) catch {};
        }
    }.run, .{u}) catch null;
}

fn free(f: std.Io.File) u64 {
    var st: [15]u64 = undefined; // struct statfs: the block's size, then 3 on the blocks free to us
    return if (linux.errno(linux.syscall2(.fstatfs, @intCast(f.handle), @intFromPtr(&st))) == .SUCCESS) st[1] *| st[4] else 0;
}
