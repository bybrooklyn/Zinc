//! The workspace side of the sandbox: per-conversation dirs and the files a run made or changed.
//! Only regular files are reported, opened without following symlinks.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const beneath = @import("../files/beneath.zig");

pub const File = struct {
    name: []u8, // relative to the workspace
    size: u64,
    /// The contents; empty when over the reporting budget (see `size`).
    bytes: []u8,
};

/// `hidden`: the host may not open it (the guest chmod 000'd it): it counts toward the quota, never in a report.
const Sig = struct { size: u64, mtime: i96, ctime: i96, inode: u64, hidden: bool = false };
pub const Snapshot = std.StringHashMapUnmanaged(Sig);

pub const max_files = 256;
pub var max_walk: usize = 100_000; // a var only so a test can lower it

/// `<base>/workspaces/<conversation>/`, created; ids are [A-Za-z0-9_-]{1,128}.
pub fn workspaceDir(a: std.mem.Allocator, io: std.Io, base: []const u8, conversation: []const u8) ![]u8 {
    if (conversation.len == 0 or conversation.len > 128) return error.BadConversationId;
    for (conversation) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return error.BadConversationId;
    const p = try std.fs.path.join(a, &.{ base, "workspaces", conversation });
    errdefer a.free(p);
    try std.Io.Dir.cwd().createDirPath(io, p);
    std.Io.Dir.cwd().setTimestampsNow(io, p, .{ .follow_symlinks = false }) catch {}; // in use: always looks recent to the sweep
    return p;
}

/// A regular file opened without following symlinks (or blocking on FIFOs), or null;
/// `denied` is set when it exists but may not be read (its size is then unknown to us).
fn openRegular(io: std.Io, dir: std.Io.Dir, name: [:0]const u8, denied: *bool) ?std.Io.File {
    if (@import("builtin").os.tag == .windows) return null; // no openat; the sandbox is off there
    const fd = libc.openat(dir.handle, name, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true });
    if (fd < 0) {
        const en = std.c._errno().*;
        denied.* = en == @backingInt(std.c.E.ACCES) or en == @backingInt(std.c.E.PERM);
        return null;
    }
    const f: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    const st = f.stat(io) catch {
        f.close(io);
        return null;
    };
    if (st.kind != .file) {
        f.close(io);
        return null;
    }
    return f;
}

/// Push a subdir onto the walker without following a symlink the guest swapped in
/// after readdir (std's `enter` opens with follow_symlinks = true).
fn enterNoFollow(ar: std.mem.Allocator, io: std.Io, w: *std.Io.Dir.SelectiveWalker, e: std.Io.Dir.Walker.Entry) !void {
    var nd = try e.dir.openDir(io, e.basename, .{ .iterate = true, .follow_symlinks = false });
    errdefer nd.close(io);
    try w.stack.append(ar, .{ .iter = nd.iterateAssumeFirstIteration(), .dirname_len = w.name_buffer.items.len - 1 });
}

/// Regular files under `root`; unreadable dirs are skipped and the walk stops at `max_walk`
/// entries or any other error, so code in the sandbox cannot break later runs.
pub fn snapshot(ar: std.mem.Allocator, io: std.Io, root: []const u8) !Snapshot {
    var cut = false;
    return snapshotCut(ar, io, root, &cut);
}

/// snapshot; `cut` is set when the walk stopped at `max_walk`. (Files inside a dir the guest made
/// unreadable stay unseen: counting them would kill any run that chmods a dir.)
pub fn snapshotCut(ar: std.mem.Allocator, io: std.Io, root: []const u8, cut: *bool) !Snapshot {
    var s: Snapshot = .empty;
    var d = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer d.close(io);
    var w = try d.walkSelectively(ar);
    // `deinit` frees memory only: close every dir still on the stack (all but the
    // root item, whose dir is `d` above) on every exit, limit/error included.
    defer {
        while (w.stack.items.len > 1) w.leave(io);
        w.deinit();
    }
    var seen: usize = 0;
    while (w.next(io) catch null) |e| : (seen += 1) {
        if (seen >= max_walk) {
            cut.* = true;
            break;
        }
        if (e.kind == .directory) {
            // never follow a symlink swapped in after readdir: O_NOFOLLOW on the basename
            enterNoFollow(ar, io, &w, e) catch {};
            continue;
        }
        if (e.kind != .file and e.kind != .unknown) continue;
        var denied = false;
        const f = openRegular(io, e.dir, e.basename, &denied) orelse {
            if (!denied) continue;
            // stat needs no read permission: a chmod 000 file still fills the disk
            const st = e.dir.statFile(io, e.basename, .{ .follow_symlinks = false }) catch continue;
            if (st.kind == .file) try s.put(ar, try ar.dupe(u8, e.path), .{ .size = st.size, .mtime = st.mtime.nanoseconds, .ctime = st.ctime.nanoseconds, .inode = @bitCast(st.inode), .hidden = true });
            continue;
        };
        defer f.close(io);
        const st = f.stat(io) catch continue;
        try s.put(ar, try ar.dupe(u8, e.path), .{ .size = st.size, .mtime = st.mtime.nanoseconds, .ctime = st.ctime.nanoseconds, .inode = @bitCast(st.inode) });
    }
    return s;
}

/// The snapshot's bytes; a walk that was cut counts as full (maxInt).
pub fn usage(s: Snapshot, cut: bool) u64 {
    if (cut) return std.math.maxInt(u64);
    var n: u64 = 0;
    var it = s.valueIterator();
    while (it.next()) |v| n +|= v.size;
    return n;
}

/// `usage(snapshotCut(..))` for a check during a run: one stat an entry, no file opened, no name kept.
pub fn measure(a: std.mem.Allocator, io: std.Io, root: []const u8, cut: *bool) !u64 {
    var d = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer d.close(io);
    var w = try d.walkSelectively(a);
    defer {
        while (w.stack.items.len > 1) w.leave(io);
        w.deinit();
    }
    var n: u64 = 0;
    var seen: usize = 0;
    while (w.next(io) catch null) |e| : (seen += 1) {
        if (seen >= max_walk) {
            cut.* = true;
            break;
        }
        if (e.kind == .directory) {
            enterNoFollow(a, io, &w, e) catch {};
            continue;
        }
        if (e.kind != .file and e.kind != .unknown) continue;
        const st = e.dir.statFile(io, e.basename, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .file) n +|= st.size;
    }
    return n;
}

/// Free bytes on the filesystem holding `path`; null where unknown (not Linux). A var so a test can fake it.
pub var freeFn: *const fn ([]const u8) ?u64 = realFree;

fn realFree(path: []const u8) ?u64 {
    if (@import("builtin").os.tag != .linux) return null;
    var z: [std.fs.max_path_bytes:0]u8 = undefined;
    if (path.len >= z.len) return null;
    @memcpy(z[0..path.len], path);
    z[path.len] = 0;
    var buf: [15]u64 = undefined; // struct statfs (x86_64/aarch64): bsize at 1, bavail at 4
    if (std.os.linux.errno(std.os.linux.syscall2(.statfs, @intFromPtr(&z), @intFromPtr(&buf))) != .SUCCESS) return null;
    return buf[1] * buf[4];
}

/// Usage as the quota sees it. A walk first cut during the run counts as full (maxInt). A tree already
/// past `max_walk` at the start (`blind`, only when the disk's free bytes are known) is a lower bound:
/// `quota - quota/16` or the bytes seen, so a run may write files up to quota/16, and `diskFull` bounds the rest.
pub fn usageQ(s: Snapshot, cut: bool, blind: bool, quota: u64) u64 {
    return asQuota(usage(s, false), cut, blind, quota);
}

fn asQuota(bytes: u64, cut: bool, blind: bool, quota: u64) u64 {
    if (!cut) return bytes;
    return if (blind) @max(bytes, quota - quota / 16) else std.math.maxInt(u64);
}

/// A blind run's bound: the disk lost more than `quota` free bytes since `free0`.
pub fn diskFull(path: []const u8, free0: ?u64, quota: u64) bool {
    const f0 = free0 orelse return false;
    const f = freeFn(path) orelse return false;
    return f0 -| f > quota;
}

/// Gap to the next walk: 8x the last walk's cost, between 50 ms and 2 s.
pub fn walkGap(walk_ms: i64) i64 {
    return std.math.clamp(8 * walk_ms, 50, 2000);
}

/// The quota while a program runs. A walk costs in proportion to the tree, so it comes after `walkGap`;
/// the disk's free bytes (one syscall, every 50 ms) bring it forward once they fell, since the last walk,
/// by more than the room that walk left. Other programs' writes then cost one walk, not one every 50 ms.
pub const Watch = struct {
    work: []const u8,
    quota: u64,
    /// Usage as the run began: a run that started over quota may still delete.
    start: u64,
    blind: bool,
    free0: ?u64,
    next_check: i64 = 0,
    next_walk: i64 = 0,
    free_then: ?u64,
    room: u64,
    walks: u32 = 0,

    pub fn init(work: []const u8, quota: u64, start: u64, blind: bool, free0: ?u64) Watch {
        return .{ .work = work, .quota = quota, .start = start, .blind = blind, .free0 = free0, .free_then = free0, .room = roomAt(quota, start) };
    }

    /// Never under quota/16: a nearly full workspace on a busy disk would walk without a pause.
    fn roomAt(quota: u64, used: u64) u64 {
        return @max(quota -| used, quota / 16);
    }

    /// True: the run filled its quota and is to be killed.
    pub fn over(w: *Watch, a: std.mem.Allocator, io: std.Io) bool {
        const t0 = nowMs(io);
        if (t0 < w.next_check) return false;
        w.next_check = t0 + 50;
        if (w.blind and diskFull(w.work, w.free0, w.quota)) return true;
        if (t0 < w.next_walk and !diskFull(w.work, w.free_then, w.room)) return false;
        w.free_then = freeFn(w.work); // before the walk: what is written during it counts for the next
        w.walks += 1;
        var cut = false;
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        const bytes = measure(arena.allocator(), io, w.work, &cut);
        const t1 = nowMs(io);
        w.next_walk = t1 + walkGap(t1 - t0);
        const u = asQuota(bytes catch return false, cut, w.blind, w.quota);
        w.room = roomAt(w.quota, u);
        return u >= w.quota and u > w.start;
    }

    fn nowMs(io: std.Io) i64 {
        return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
    }
};

/// Files new or changed since `before`, contents included while under `budget` bytes in all.
pub fn changed(a: std.mem.Allocator, io: std.Io, root: []const u8, before: Snapshot, budget: usize) ![]File {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const after = try snapshot(arena.allocator(), io, root);
    var d = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer d.close(io);
    var out: std.ArrayList(File) = .empty;
    errdefer freeFiles(a, out.items);
    var left = budget;
    var it = after.iterator();
    while (it.next()) |kv| {
        if (out.items.len >= max_files or kv.value_ptr.hidden) continue;
        if (before.get(kv.key_ptr.*)) |b| if (std.meta.eql(b, kv.value_ptr.*)) continue;
        const name = try a.dupe(u8, kv.key_ptr.*);
        errdefer a.free(name);
        var bytes: []u8 = &.{};
        if (kv.value_ptr.size <= left) {
            if (beneath.openRead(io, d, name) catch null) |f| {
                defer f.close(io);
                bytes = try a.alloc(u8, kv.value_ptr.size);
                const n = f.readPositionalAll(io, bytes, 0) catch 0;
                if (n != bytes.len) {
                    a.free(bytes);
                    bytes = &.{};
                }
                left -= bytes.len;
            }
        }
        try out.append(a, .{ .name = name, .size = kv.value_ptr.size, .bytes = bytes });
    }
    return out.toOwnedSlice(a);
}

pub fn freeFiles(a: std.mem.Allocator, files: []File) void {
    for (files) |f| {
        a.free(f.name);
        a.free(f.bytes);
    }
    a.free(files);
}

test "sandbox_files: a FIFO in the workspace is skipped, never opened for reading" {
    const t = std.testing;
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "reg", .data = "r" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(t.io, &buf)];
    // mkfifo via the C library: opening a FIFO for reading would block without a writer
    const dir = try std.Io.Dir.cwd().openDir(t.io, root, .{ .iterate = true });
    defer dir.close(t.io);
    const fifo_path = try std.fmt.allocPrintSentinel(t.allocator, "{s}/pipe", .{root}, 0);
    defer t.allocator.free(fifo_path);
    const mkfifo = @extern(*const fn ([*:0]const u8, c_uint) callconv(.c) c_int, .{ .name = "mkfifo" });
    try t.expect(mkfifo(fifo_path.ptr, 0o644) == 0);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const before: Snapshot = .empty;
    const ch = try changed(t.allocator, t.io, root, before, 1 << 20);
    defer freeFiles(t.allocator, ch);
    try t.expectEqual(@as(usize, 1), ch.len);
    try t.expectEqualStrings("reg", ch[0].name);
    const snap = try snapshot(arena.allocator(), t.io, root);
    try t.expect(!snap.contains("pipe"));
}

test "sandbox_files: measure counts what a snapshot counts (#196)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "a/b");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "top", .data = "12345" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a/b/deep", .data = "123" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "locked", .data = "1234567" });
    try tmp.dir.setFilePermissions(t.io, "locked", .fromMode(0), .{});
    try tmp.dir.symLink(t.io, "/etc/passwd", "out", .{});
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(t.io, &buf)];
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var cut = false;
    const snap = try snapshotCut(arena.allocator(), t.io, root, &cut);
    try t.expectEqual(@as(u64, 15), usage(snap, cut));
    try t.expectEqual(@as(u64, 15), try measure(arena.allocator(), t.io, root, &cut));
    try t.expect(!cut);
    max_walk = 2;
    defer max_walk = 100_000;
    _ = try measure(arena.allocator(), t.io, root, &cut);
    try t.expect(cut);
}

var disk_free: u64 = 0;
fn setFree(_: []const u8) ?u64 {
    return disk_free;
}

test "sandbox_files: a fall in free disk larger than the room left brings the walk forward, once (#196)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(t.io, &buf)];
    const saved = freeFn;
    freeFn = setFree;
    defer freeFn = saved;
    disk_free = 1 << 30;
    var w: Watch = .init(root, 1600, 0, false, disk_free);
    try t.expect(!w.over(t.allocator, t.io)); // the first walk: empty
    try t.expectEqual(@as(u32, 1), w.walks);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "big", .data = &@as([2000]u8, @splat('x')) });
    w.next_walk = std.math.maxInt(i64); // as after the walk of a huge tree
    disk_free -= 1000; // under the room (1600): no walk
    w.next_check = 0;
    try t.expect(!w.over(t.allocator, t.io));
    try t.expectEqual(@as(u32, 1), w.walks);
    disk_free -= 1000; // past it
    w.next_check = 0;
    try t.expect(w.over(t.allocator, t.io));
    try t.expectEqual(@as(u32, 2), w.walks);
    w.next_walk = std.math.maxInt(i64); // and the disk stays low: nothing new to look at
    w.next_check = 0;
    _ = w.over(t.allocator, t.io);
    try t.expectEqual(@as(u32, 2), w.walks);
}
