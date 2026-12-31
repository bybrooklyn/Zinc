//! The files git does not hold, copied before a command can change them (undo_watch.zig): once,
//! and again when they have changed. One file without a name holds them all and goes with this
//! process. 5,000 files take about 15 ms, less than clones would (58 ms). Those of 1 MB and more
//! are cloned where the drive can do that (clone.zig), each into a file of its own; elsewhere the
//! ones over 16 MB have no copy.
const std = @import("std");
const linux = if (@import("builtin").os.tag == .macos) @import("../../operating_systems/mac/mac_linux.zig") else std.os.linux;
const libc = @import("../../operating_systems/pc.zig").c;
const listing = @import("listing.zig");
const Undo = @import("undo.zig").Undo;
const clone = @import("clone.zig");
const Entry = listing.Entry;
const Allocator = std.mem.Allocator;

const max_file = @import("undo.zig").max_file;
pub const max_copies = 128 << 20; // of files before a command: 10,000 of source code
const min_free = 1 << 30; // of the drive, or nothing is copied
const min_clone = 1 << 20;
const max_clones = 20_000;
const max_fresh = 64 << 20; // a clone waits until its file is on the drive: not for more than this
const fresh_s = 40; // Linux writes out what is older than 30 s

const low_bytes = 10 << 30; // free on the drive, or 3% of it: with less, no clone is made or kept

/// For tests: as on a drive without clones, and one with little room or enough.
pub var no_clones = false;
pub var low: ?bool = null;

/// Whether the drive has so little room that what the user deletes has to be free at once.
pub fn isLow(fd: std.Io.File.Handle) bool {
    if (comptime @import("builtin").os.tag != .linux) return false; // no clones there
    if (low) |x| return x;
    const st = room(fd);
    return st[0] < low_bytes or st[0] < st[1] / 100 * 3;
}

/// The files git does not hold, as they last were.
pub const Copies = struct {
    file: ?std.Io.File = null,
    end: u64 = 0,
    map: std.StringHashMapUnmanaged(At) = .empty,
    short: bool = false, // time ran out before all were copied
    ahead: ?std.Thread = null, // copies while the model writes (readAhead)
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    /// ms a command waits until all is copied. Most need a few, once. More than 100 come together in
    /// a folder without git that is large, on a computer that is busy, as it is with a model on it.
    wait: usize = 1000,
    can: bool = true, // clone, as far as it is known
    clones: u32 = 0, // the last one's number
    dir: bool = false, // their folder is there
    held: u64 = 0, // bytes of files with a clone
    round: u32 = 0,
    halt: ?listing.Halt = null, // while a command waits for them

    const At = struct { at: u64, clone: u32 = 0, round: u32 = 0, size: u64, ino: u64, mtime: i64, ctime: i64 };

    pub fn deinit(c: *Copies, u: *const Undo, gpa: Allocator, io: std.Io) void {
        _ = c.settle(io, 0);
        c.empty(gpa);
        var b: [std.fs.max_path_bytes]u8 = undefined;
        if (c.dir) if (clonePath(u, &b, 0)) |p| std.Io.Dir.cwd().deleteTree(io, p) catch {} else |_| {};
        c.map.deinit(gpa);
        if (c.file) |f| f.close(io);
        c.* = .{};
    }

    /// The thread that reads ahead is over; it may have `ms` more. Returned: how much of it is left.
    pub fn settle(c: *Copies, io: std.Io, ms: usize) usize {
        const t = c.ahead orelse return ms;
        var left = ms;
        while (left > 0 and !c.done.load(.acquire) and !listing.Halt.now(c.halt)) : (left -= 1) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch break;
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

    /// Where clone `n` lies; 0: the folder they are in. undo.zig `sweep` knows it by its name when
    /// this process is gone.
    pub fn clonePath(u: *const Undo, b: []u8, n: u32) ![]const u8 {
        return if (n == 0) std.fmt.bufPrint(b, "{s}/new-{d}-clones", .{ u.base, libc.getpid() }) else std.fmt.bufPrint(b, "{s}/new-{d}-clones/{d}", .{ u.base, libc.getpid(), n });
    }

    /// Clone one file: false when that cannot be.
    fn cloned(c: *Copies, u: *Undo, e: *Entry) !bool {
        if (!c.can or no_clones or c.map.count() > max_clones) return false;
        // they hold what the user deletes by hand, too, until the next command
        if (e.size > u.max_big or c.held + e.size > @import("undo.zig").max_clones_all) return false;
        var b: [std.fs.max_path_bytes]u8 = undefined;
        if (!c.dir) try @import("../../operating_systems/private.zig").dirPath(u.io, try clonePath(u, &b, 0));
        c.dir = true;
        const fd = listing.openIn(u.dir.handle, e.path, .{ .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true }) catch return false;
        defer _ = linux.close(fd);
        const p = try clonePath(u, &b, c.clones + 1);
        const cwd = std.Io.Dir.cwd();
        const to = try cwd.createFile(u.io, p, .{ .permissions = @import("../../operating_systems/private.zig").file_perm });
        const got = clone.clone(fd, to.handle);
        to.close(u.io);
        const now = listing.stat(fd, "");
        if (got != .yes or now == null or now.?.mtime != e.mtime or now.?.size != e.size) {
            cwd.deleteFile(u.io, p) catch {};
            if (got == .never) c.can = false;
            return false;
        }
        c.clones += 1;
        c.held += e.size;
        e.clone = c.clones;
        return true;
    }

    /// It went into the conversation's folder, or its file is another now.
    pub fn forget(c: *Copies, gpa: Allocator, path: []const u8) void {
        if (c.map.fetchRemove(path)) |kv| gpa.free(kv.key);
    }

    /// Clones of files that changed or went hold room that the user means to be free.
    fn letGo(c: *Copies, u: *Undo, a: Allocator) !void {
        var gone: std.ArrayList([]const u8) = .empty;
        var it = c.map.iterator();
        while (it.next()) |x| if (x.value_ptr.clone != 0 and x.value_ptr.round != c.round) {
            var b: [std.fs.max_path_bytes]u8 = undefined;
            std.Io.Dir.cwd().deleteFile(u.io, try clonePath(u, &b, x.value_ptr.clone)) catch {};
            try gone.append(a, x.key_ptr.*);
        };
        for (gone.items) |p| c.forget(u.gpa, p);
    }

    /// A copy of every file in `list` that git does not hold: `at`, or `no` says why not.
    /// `ms`: what it may take, or null.
    pub fn fill(c: *Copies, u: *Undo, a: Allocator, list: []Entry, ms: ?i64) !void {
        c.short = false;
        c.round +%= 1;
        c.held = 0;
        const tight = isLow(u.dir.handle);
        var need: std.ArrayList(*Entry) = .empty;
        var sum: u64 = 0;
        var used: u64 = 0;
        for (list) |*e| {
            if (e.kind != .file or e.out != .no or (e.oid.len == u.idLen() and !e.racy)) continue;
            if (c.map.getPtr(e.path)) |x| if (!(tight and x.clone != 0) and x.size == e.size and x.ino == e.ino and x.mtime == e.mtime and x.ctime == e.ctime) {
                x.round = c.round;
                if (x.clone != 0) {
                    e.clone = x.clone;
                    c.held += e.size;
                } else {
                    e.at = x.at;
                    used += e.size;
                }
                continue;
            };
            if (e.size <= max_file) sum += e.size;
            try need.append(a, e);
        }
        try c.letGo(u, a);
        if (need.items.len == 0) return;
        if (c.file == null or (c.end - used > max_copies / 2 and c.end + sum > max_copies)) try c.new(u, a, list, &need); // mostly old ones
        if (c.end + sum > max_copies) std.mem.sort(*Entry, need.items, {}, struct { // most files, then: the small ones
            fn less(_: void, x: *Entry, y: *Entry) bool {
                return x.size < y.size;
            }
        }.less);
        const full = room(c.file.?.handle)[0] < min_free + sum;
        const clock = listing.clock(.REALTIME_COARSE);
        const until = if (ms) |x| listing.clock(.MONOTONIC) + x * std.time.ns_per_ms else std.math.maxInt(i64);
        const buf = try a.alloc(u8, 1 << 20);
        var have: usize = 0;
        for (need.items) |e| {
            if (!c.short and (c.stop.load(.acquire) or listing.Halt.now(c.halt) or listing.clock(.MONOTONIC) > until)) c.short = true;
            const fresh = e.size > max_fresh and clock - e.mtime < fresh_s * std.time.ns_per_s;
            if (e.size >= min_clone and !c.short and !fresh and !tight and try c.cloned(u, e)) {
                try c.put(u.gpa, e, .{ .at = 0, .clone = e.clone, .round = c.round, .size = e.size, .ino = e.ino, .mtime = e.mtime, .ctime = settled(e) });
                continue;
            }
            if (e.size > max_file) {
                e.no = if (c.short) .much else if (tight) .full else if (fresh and c.can and !no_clones) .fresh else .large;
                continue;
            }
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
            try c.put(u.gpa, e, .{ .at = at, .round = c.round, .size = e.size, .ino = e.ino, .mtime = e.mtime, .ctime = settled(e) });
        }
        try c.file.?.writePositionalAll(u.io, buf[0..have], c.end);
        c.end += have;
    }

    /// What may still change within the same tick is read again next time.
    fn settled(e: *const Entry) i64 {
        return if (e.ctime < listing.clock(.REALTIME_COARSE) - listing.tick) e.ctime else 0;
    }

    fn put(c: *Copies, gpa: Allocator, e: *const Entry, x: At) !void {
        const g = try c.map.getOrPut(gpa, e.path);
        if (!g.found_existing) g.key_ptr.* = gpa.dupe(u8, e.path) catch |err| {
            c.map.removeByPtr(g.key_ptr);
            return err;
        };
        g.value_ptr.* = x;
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
        try @import("../../operating_systems/private.zig").dirPath(u.io, u.base);
        const rc = linux.openat(linux.AT.FDCWD, try a.dupeSentinel(u8, u.base, 0), .{ .ACCMODE = .RDWR, .TMPFILE = true, .DIRECTORY = true, .CLOEXEC = true }, 0o600);
        const f: std.Io.File = if (linux.errno(rc) == .SUCCESS) .{ .handle = @intCast(rc), .flags = .{ .nonblocking = false } } else blk: {
            const p = try std.fmt.allocPrint(a, "{s}/copies-{d}", .{ u.base, libc.getpid() });
            const x = try std.Io.Dir.cwd().createFile(u.io, p, .{ .read = true, .permissions = @import("../../operating_systems/private.zig").file_perm });
            std.Io.Dir.cwd().deleteFile(u.io, p) catch {};
            break :blk x;
        };
        if (c.file) |old| old.close(u.io);
        c.file = f;
        c.end = 0;
        var old_ones: std.ArrayList([]const u8) = .empty; // their places are in the file that went
        var it = c.map.iterator();
        while (it.next()) |x| if (x.value_ptr.clone == 0) try old_ones.append(a, x.key_ptr.*);
        for (old_ones.items) |p| c.forget(u.gpa, p);
        for (list) |*e| if (e.at != null) {
            e.at = null;
            try need.append(a, e);
        };
    }
};

/// Copy what will be needed while the model goes on, so that the first command does not wait
/// for it: a folder without git, 20,000 files not read since the computer started.
pub fn readAhead(u: *Undo) void {
    if (comptime !listing.works) return;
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

/// Bytes free to us, and in all, on the drive this is on.
fn room(fd: std.Io.File.Handle) [2]u64 {
    if (comptime @import("builtin").os.tag == .macos) return .{ linux.freeOf(fd), 0 };
    var st: [15]u64 = undefined; // struct statfs: a block's size, then how many there are, are free, and are free to us
    return if (linux.errno(linux.syscall2(.fstatfs, @intCast(fd), @intFromPtr(&st))) == .SUCCESS) .{ st[1] *| st[4], st[1] *| st[2] } else .{ 0, 0 };
}
