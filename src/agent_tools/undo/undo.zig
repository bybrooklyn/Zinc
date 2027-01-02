//! What /undo puts back: every change this chat's tools and commands made to the project's files
//! (undo_watch.zig finds a command's, undo_apply.zig takes them back). Each conversation has a
//! folder under ~/.zinc/undo: `log`, a line of JSON for each step, and `pack`, the old contents
//! one after the other. So a resumed chat can still go back. Only the user can read them, and
//! they go after two weeks, or sooner when they pass the limits below.
const std = @import("std");
const private = @import("../../operating_systems/private.zig");
const libc = @import("../../operating_systems/pc.zig").c;
const builtin = @import("builtin");
const listing = @import("listing.zig");
const copies_zig = @import("undo_copies.zig");
pub const Why = listing.Why;
const Allocator = std.mem.Allocator;
const cwd = std.Io.Dir.cwd;

pub const max_file = 16 << 20; // one file, copied
pub const max_large = 256 << 20; // one that git holds
const max_all = 512 << 20;
const max_clones = 2 << 30; // cloned files of one conversation; they hold what the user deleted
pub const max_clones_all = 4 << 30;
const max_age = 14 * std.time.ns_per_day;
const max_age_clones = 7 * std.time.ns_per_day;

/// A file: what is in it by its hash (0: not read), else by its size, time and number.
pub const File = struct {
    size: u64,
    mode: u16, // 0: not known (Windows, or a file about to be made)
    mtime: i64 = 0,
    ino: u64 = 0,
    hash: u64 = 0,
    at: ?u64 = null, // its contents in the pack
    big: u64 = 0, // or the name of its clone beside it (undo_copies.zig); it has no hash then
    oid: ?[]const u8 = null, // or git's name for them
    no: Why = .none,

    /// There is a copy here.
    pub fn kept(f: File) bool {
        return f.at != null or f.big != 0;
    }

    pub fn sameBytes(x: File, y: File) bool {
        if (x.size != y.size) return false;
        return if (x.hash != 0 and y.hash != 0) x.hash == y.hash else x.ino != 0 and x.ino == y.ino and x.mtime == y.mtime;
    }
};

pub const State = union(enum) {
    none, // nothing is there
    file: File,
    link: []const u8,
    dir: u16, // its mode
    other, // a socket or the like, as it was seen
    hidden, // after a command: out of sight, in a folder it shut

    pub fn same(x: State, y: State) bool {
        return switch (x) {
            .none, .other, .hidden => std.meta.activeTag(x) == std.meta.activeTag(y),
            .file => |f| y == .file and sameMode(f.mode, y.file.mode) and f.sameBytes(y.file),
            .link => |l| y == .link and std.mem.eql(u8, l, y.link),
            .dir => |m| y == .dir and sameMode(m, y.dir),
        };
    }

    fn sameMode(x: u16, y: u16) bool {
        return x == y or x == 0 or y == 0;
    }
};

pub const Change = struct { path: []const u8, was: State, now: State };

/// Something a command did to a file of which there is no copy, so it stays.
pub const Left = struct {
    path: []const u8,
    why: enum { ignored, build, other_chat, from_there }, // from_there: it was moved in from a place left out
    how: enum { made, changed, gone } = .changed,
};

/// What no undo reaches.
pub const Stay = union(enum) {
    commit: struct { id: []const u8, what: []const u8 },
    git: struct { what: []const u8, files: usize }, // a branch switched to, a pull: with the files it brought
    stash,
    staged,
    init, // a repository
    push: []const u8, // where to
    outside: []const u8, // a command
    not_kept: enum { over, disk, later }, // what its commands did: the project is too large, nothing could be written, or it was in the background
};

pub const Step = struct {
    row: usize = 0, // the exchange, by where its first message stands in the stored conversation
    changes: []const Change = &.{},
    left: []const Left = &.{},
    stays: []const Stay = &.{},
    root: ?[]const u8 = null, // the folder it worked in, when that is not this chat's
};

/// The conversation this one went on from, and how: /undo goes back into it.
pub const Link = struct {
    from: []const u8,
    how: enum { clear, compact },
    row: usize, // what stands from here on in it went over into this one
};

const Line = struct {
    root: ?[]const u8 = null, // the steps after it worked here
    id_len: ?usize = null, // and their hashes are made for this
    link: ?Link = null,
    step: ?Step = null,
    undone: ?usize = null, // so many steps
    redone: ?usize = null,
    all: ?usize = null, // the steps so far belong to this exchange
};

pub const Undo = struct {
    gpa: Allocator,
    io: std.Io,
    root: []const u8, // the project's
    dir: std.Io.Dir,
    base: []const u8 = "", // ~/.zinc/undo; "": nothing is kept
    home: []const u8 = "",
    row: usize = 0, // the exchange that goes on now
    arena: std.heap.ArenaAllocator,
    steps: std.ArrayList(Step) = .empty,
    undone: std.ArrayList(Step) = .empty, // the newest last, for /redo
    link: ?Link = null,
    log_root: []const u8 = "", // the last one written there
    id_len: usize = 0,
    name: []const u8 = "", // of the folder in `base`
    named_: bool = false, // by the conversation's id; else it goes with this process
    lacks: enum { nothing, all, busy } = .nothing, // of a resumed chat: its account is gone, or another chat has it open
    pen: ?*@import("../../operating_systems/pen.zig").Pen = null, // what is written into `log` goes through it: a chat does not wait for the drive (null on Windows, where two may not have the file open)
    begun: bool = false, // `log` has its first lines, or will
    log: ?std.Io.File = null,
    log_end: u64 = 0,
    pack: ?std.Io.File = null,
    end: u64 = 0,
    copies: @import("undo_copies.zig").Copies = .{},
    max_pack: u64 = 256 << 20, // the old contents of one conversation: twice what one command may leave
    max_big: u64 = max_clones,
    /// A file known by its number and time that was put back has others now: what they stand for.
    put_back: std.AutoHashMapUnmanaged([2]u64, [2]u64) = .empty,
    look: listing.Limits = .{}, // how much of a project is looked through
    first: std.StringHashMapUnmanaged(bool) = .empty, // each path a step names: whether it was there before the first

    pub fn init(gpa: Allocator, io: std.Io, root: []const u8, dir: std.Io.Dir) Undo {
        return .{ .gpa = gpa, .io = io, .root = root, .dir = dir, .arena = .init(gpa) };
    }

    pub fn deinit(u: *Undo) void {
        u.leave();
        u.copies.deinit(u, u.gpa, u.io);
        u.put_back.deinit(u.gpa);
        var it = u.first.keyIterator();
        while (it.next()) |k| u.gpa.free(k.*);
        u.first.deinit(u.gpa);
        u.arena.deinit();
    }

    /// This conversation is over: the next step belongs to another.
    pub fn leave(u: *Undo) void {
        u.shut();
        u.begun = false;
        if (u.name.len > 0 and !u.named_) u.rest();
        if (u.name.len > 0 and !u.named_) if (u.path("")) |p| cwd().deleteTree(u.io, p) catch {} else |_| {};
        u.log_end = 0;
        u.end = 0;
        u.name = "";
        u.named_ = false;
        u.link = null;
        u.lacks = .nothing;
        u.log_root = "";
        u.steps = .empty;
        u.undone = .empty;
        _ = u.arena.reset(.free_all);
    }

    threadlocal var path_buf: [std.fs.max_path_bytes]u8 = undefined;

    fn path(u: *const Undo, file: []const u8) ![]const u8 {
        return std.fmt.bufPrint(&path_buf, "{s}/{s}{s}{s}", .{ u.base, u.name, if (file.len > 0) "/" else "", file });
    }

    fn start(u: *Undo) !void {
        if (u.log == null) {
            if (u.base.len == 0) return error.NothingKept;
            try u.nameIt();
            u.rest();
            try private.dirPath(u.io, try u.path(""));
            try u.files();
        }
        try u.head();
    }

    /// `start` for the lines of `log` alone: with a pen nothing is waited for.
    fn ready(u: *Undo) !void {
        if (u.pen == null or u.log != null) return u.start();
        if (u.base.len == 0) return error.NothingKept;
        try u.nameIt();
        try u.head();
    }

    fn head(u: *Undo) !void {
        if (!std.mem.eql(u8, u.log_root, u.root)) try u.here();
        if (u.begun) return;
        u.begun = true;
        if (u.link) |l| try u.write(.{ .link = l });
    }

    fn nameIt(u: *Undo) !void {
        if (u.name.len > 0) return;
        var b: [4]u8 = undefined;
        u.io.random(&b);
        u.name = try std.fmt.allocPrint(u.arena.allocator(), "new-{d}-{x}", .{ libc.getpid(), std.mem.readInt(u32, &b, .little) });
    }

    fn rest(u: *const Undo) void {
        if (u.pen) |p| p.rest();
    }

    fn here(u: *Undo) !void {
        try u.write(.{ .root = u.root, .id_len = u.idLen() });
        u.log_root = u.root;
    }

    fn files(u: *Undo) !void {
        const flags: std.Io.Dir.CreateFileOptions = .{ .read = true, .truncate = false, .permissions = private.file_perm, .lock = .exclusive, .lock_nonblocking = true };
        // A Windows lock keeps every other handle from the first byte: the log is read by name and
        // the pen writes it by its own handle, so only the pack's lock says busy there.
        var log_flags = flags;
        if (builtin.os.tag == .windows) log_flags.lock = .none;
        const l = try cwd().createFile(u.io, try u.path("log"), log_flags); // busy: this conversation is open in another chat
        errdefer l.close(u.io);
        const p = try cwd().createFile(u.io, try u.path("pack"), flags); // (the same, on Windows)
        errdefer p.close(u.io);
        u.log_end = try l.length(u.io);
        u.end = try p.length(u.io);
        u.log = l;
        u.pack = p;
    }

    fn write(u: *Undo, x: Line) !void {
        var out: std.Io.Writer.Allocating = .init(u.gpa);
        defer out.deinit();
        try std.json.Stringify.value(x, .{ .emit_null_optional_fields = false }, &out.writer);
        try out.writer.writeByte('\n');
        if (u.pen) |p| return p.give(append, try u.path("log"), out.written());
        try u.log.?.writePositionalAll(u.io, out.written(), u.log_end);
        u.log_end += out.written().len;
    }

    /// For the thread that writes. (/undo goes on without the line when that fails, as before.)
    fn append(_: Allocator, io: std.Io, log: []const u8, bytes: []const u8) !void {
        const o: std.Io.Dir.CreateFileOptions = .{ .truncate = false, .permissions = private.file_perm };
        const f = cwd().createFile(io, log, o) catch blk: {
            private.dirPath(io, std.fs.path.dirname(log).?) catch return;
            break :blk cwd().createFile(io, log, o) catch return;
        };
        defer f.close(io);
        f.writePositionalAll(io, bytes, f.length(io) catch return) catch {};
    }

    fn writes(u: *const Undo) bool {
        return u.log != null or u.begun;
    }

    /// Put `bytes` into the pack: where they stand in it.
    pub fn keep(u: *Undo, bytes: []const u8) !u64 {
        try u.start();
        const at = u.end;
        try u.pack.?.writePositionalAll(u.io, bytes, at);
        u.end += bytes.len;
        return at;
    }

    fn bigPath(u: *const Undo, b: []u8, n: u64) ![]const u8 {
        return std.fmt.bufPrint(b, "{s}/{s}/big-{x}", .{ u.base, u.name, n });
    }

    /// The file at `from`, one of our own of `size` bytes, goes to the conversation: its name there.
    pub fn keepFile(u: *Undo, from: []const u8, size: u64) !u64 {
        try u.start();
        try u.makeRoom(size);
        var n: u64 = undefined;
        u.io.random(std.mem.asBytes(&n));
        n |= 1;
        var b: [std.fs.max_path_bytes]u8 = undefined;
        try cwd().rename(from, cwd(), try u.bigPath(&b, n), u.io);
        return n;
    }

    /// A clone of the file `name` in `d`, for the way back.
    pub fn keepClone(u: *Undo, d: std.Io.Dir, name: []const u8, size: u64) !u64 {
        try u.start();
        if (copies_zig.isLow(u.dir.handle)) return error.DriveLow;
        if (size + try u.bigs(null) > u.max_big) return error.NotKept;
        const f = try d.openFile(u.io, name, .{ .follow_symlinks = false });
        defer f.close(u.io);
        var n: u64 = undefined;
        u.io.random(std.mem.asBytes(&n));
        n |= 1;
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const p = try u.bigPath(&b, n);
        const t = try cwd().createFile(u.io, p, .{ .permissions = private.file_perm });
        const got = @import("clone.zig").clone(f.handle, t.handle);
        t.close(u.io);
        if (got == .yes) return n;
        cwd().deleteFile(u.io, p) catch {};
        return error.NotKept;
    }

    /// Clones that no step names go (a /redo that is over), then the oldest, until one of `size`
    /// bytes fits.
    fn makeRoom(u: *Undo, size: u64) !void {
        if (copies_zig.isLow(u.dir.handle)) {
            try u.dropBigs();
            return error.DriveLow;
        }
        if (size > u.max_big) return error.NotKept;
        var sum = size + try u.bigs(null);
        if (sum <= u.max_big) return;
        var named_ones: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer named_ones.deinit(u.gpa);
        for (u.steps.items) |s| for (s.changes) |c| for ([_]State{ c.was, c.now }) |x| if (x == .file and x.file.big != 0) try named_ones.put(u.gpa, x.file.big, {});
        sum = size + try u.bigs(&named_ones);
        for (u.steps.items) |*s| for (@constCast(s.changes)) |*c| for ([_]*State{ &c.was, &c.now }) |x| if (sum > u.max_big and x.* == .file and x.file.big != 0) {
            var b: [std.fs.max_path_bytes]u8 = undefined;
            cwd().deleteFile(u.io, try u.bigPath(&b, x.file.big)) catch {};
            sum -|= x.file.size;
            x.file.big = 0;
            x.file.no = .old;
        };
    }

    /// The drive has little room left: all clones of this conversation go.
    pub fn dropBigs(u: *Undo) !void {
        if (u.log == null) return;
        for ([_][]Step{ u.steps.items, u.undone.items }) |l| for (l) |*s| for (@constCast(s.changes)) |*c| for ([_]*State{ &c.was, &c.now }) |x| if (x.* == .file and x.file.big != 0) {
            x.file.big = 0;
            x.file.no = .full;
        };
        _ = try u.bigs(&.empty);
    }

    /// Whether a clone is there still: the log does not say when one had to go.
    pub fn hasBig(u: *const Undo, n: u64) bool {
        var b: [std.fs.max_path_bytes]u8 = undefined;
        cwd().access(u.io, u.bigPath(&b, n) catch return false, .{}) catch return false;
        return true;
    }

    /// How much the clones here are together; with `only`: the others are deleted.
    fn bigs(u: *Undo, only: ?*const std.AutoHashMapUnmanaged(u64, void)) !u64 {
        var d = try cwd().openDir(u.io, try u.path(""), .{ .iterate = true });
        defer d.close(u.io);
        var sum: u64 = 0;
        var it = d.iterate();
        while (try it.next(u.io)) |e| if (std.mem.startsWith(u8, e.name, "big-")) {
            const n = std.fmt.parseInt(u64, e.name[4..], 16) catch continue;
            if (only) |o| if (!o.contains(n)) {
                d.deleteFile(u.io, e.name) catch {};
                continue;
            };
            sum += (d.statFile(u.io, e.name, .{}) catch continue).size;
        };
        return sum;
    }

    /// The contents of a file kept here, into `to`.
    pub fn give(u: *Undo, f: File, to: std.Io.File) !void {
        if (f.big != 0) {
            var b: [std.fs.max_path_bytes]u8 = undefined;
            const from = cwd().openFile(u.io, try u.bigPath(&b, f.big), .{}) catch return error.NotKept;
            defer from.close(u.io);
            if (try from.length(u.io) != f.size) return error.NotKept;
            return @import("clone.zig").all(u.io, from, to, f.size);
        }
        const s = try u.text(u.gpa, f);
        defer u.gpa.free(s);
        try to.writeStreamingAll(u.io, s);
    }

    /// How long git's names are here: 20 bytes, or 32 with SHA-256.
    pub const covers = @import("undo_cover.zig").covers;

    pub fn idLen(u: *Undo) usize {
        if (u.id_len == 0) {
            var ar: std.heap.ArenaAllocator = .init(u.gpa);
            defer ar.deinit();
            const r = listing.Repo.find(ar.allocator(), u.io, u.root) catch null;
            u.id_len = if (r) |x| x.hash else 20;
        }
        return u.id_len;
    }

    /// The start of git's name for these bytes, so that a file git holds need not be read to know
    /// it. Never 0, which means "not read".
    pub fn hash(u: *Undo, s: []const u8) u64 {
        return if (u.idLen() == 32) blob(std.crypto.hash.sha2.Sha256, s) else blob(std.crypto.hash.Sha1, s);
    }

    fn blob(comptime H: type, s: []const u8) u64 {
        var h: H = .init(.{});
        var b: [32]u8 = undefined;
        h.update(std.fmt.bufPrint(&b, "blob {d}\x00", .{s.len}) catch unreachable);
        h.update(s);
        return @max(1, std.mem.readInt(u64, h.finalResult()[0..8], .big));
    }

    /// The contents of a file in the pack, checked.
    pub fn text(u: *Undo, a: Allocator, f: File) ![]const u8 {
        const p = u.pack orelse return error.NotKept;
        const s = try a.alloc(u8, @intCast(f.size));
        errdefer a.free(s);
        if (try p.readPositionalAll(u.io, s, f.at orelse return error.NotKept) != s.len or (f.hash != 0 and u.hash(s) != f.hash)) return error.NotKept;
        return s;
    }

    /// Whether `path`, or something in it, was there before this chat came to it. The times of a
    /// file do not say: one that is written anew, or put back, is born then.
    pub fn had(u: *const Undo, path_: []const u8) bool {
        if (u.first.get(path_)) |x| if (x) return true;
        var it = u.first.iterator();
        while (it.next()) |x| if (x.value_ptr.* and (path_.len == 0 or (std.mem.startsWith(u8, x.key_ptr.*, path_) and x.key_ptr.len > path_.len and x.key_ptr.*[path_.len] == '/'))) return true;
        return false;
    }

    fn meet(u: *Undo, changes: []const Change) !void {
        for (changes) |c| {
            const g = try u.first.getOrPut(u.gpa, c.path);
            if (g.found_existing) continue;
            g.value_ptr.* = c.was != .none;
            g.key_ptr.* = u.gpa.dupe(u8, c.path) catch |e| {
                u.first.removeByPtr(g.key_ptr);
                return e;
            };
        }
    }

    /// The last edit() left a part of its text at `path`: that is this chat's doing, too.
    pub fn torn(u: *Undo, path_: []const u8) !void {
        if (u.base.len == 0 or u.steps.items.len == 0) return;
        var ar: std.heap.ArenaAllocator = .init(u.gpa);
        defer ar.deinit();
        const last = u.steps.items[u.steps.items.len - 1].changes;
        const now = @import("undo_apply.zig").look(u, ar.allocator(), path_, true);
        try u.add(.{ .changes = &.{.{ .path = path_, .was = last[last.len - 1].now, .now = now }} });
    }

    /// Remember a step of the exchange that goes on now.
    pub fn add(u: *Undo, x: Step) !void {
        if (x.changes.len + x.left.len + x.stays.len == 0) return;
        try u.meet(x.changes);
        const a = u.arena.allocator();
        var s = try copied(a, x);
        s.row = u.row;
        try u.steps.append(a, s);
        u.undone.clearRetainingCapacity();
        u.ready() catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else {}; // in this chat it still holds
        u.write(.{ .step = s }) catch {};
        if (u.end > u.max_pack) u.trim() catch {};
    }

    /// Files that the steps from `since` on deleted, and that were there before this chat: not
    /// those it made itself, nor those that only moved.
    pub fn lost(u: *const Undo, a: Allocator, since: usize) ![]const Change {
        var out: std.ArrayList(Change) = .empty;
        for (u.steps.items[@min(since, u.steps.items.len)..]) |s| next: for (s.changes) |x| {
            if (x.now != .none or x.was != .file) continue;
            for (s.changes) |y| if (x.was.same(y.now)) continue :next;
            for (u.steps.items) |t| for (t.changes) |y| if (std.mem.eql(u8, x.path, y.path)) {
                if (y.was != .none) try out.append(a, x); // its first change in this chat says where it came from
                continue :next;
            };
        };
        return out.items;
    }

    /// Files that were there before this chat, whose old contents the steps from `since` on
    /// changed without a copy.
    pub fn overwritten(u: *const Undo, a: Allocator, since: usize) ![]const Change {
        var out: std.ArrayList(Change) = .empty;
        for (u.steps.items[@min(since, u.steps.items.len)..]) |s| next: for (s.changes) |x| {
            if (x.was != .file or x.now == .none or x.was.file.kept() or x.was.file.oid != null or x.was.file.no == .none) continue;
            if (x.now == .file and x.was.file.sameBytes(x.now.file)) continue; // only its mode
            if (!(u.first.get(x.path) orelse false)) continue;
            for (s.changes) |y| if (x.was.same(y.now)) continue :next; // it only moved
            try out.append(a, x);
        };
        return out.items;
    }

    /// One of the chat's own tools is about to write `after` at `path`, over `before` (null: a new
    /// file). It is written down first, so a crash in between leaves nothing unknown. That it
    /// cannot be written down stops no edit.
    pub fn edit(u: *Undo, path_: []const u8, before: ?[]const u8, after: []const u8) !void {
        if (u.base.len == 0) return;
        var ar: std.heap.ArenaAllocator = .init(u.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        var list: std.ArrayList(Change) = .empty;
        var up = std.fs.path.dirname(path_);
        while (up) |d| : (up = std.fs.path.dirname(d)) {
            u.dir.access(u.io, d, .{}) catch {
                try list.append(a, .{ .path = d, .was = .none, .now = .{ .dir = 0 } });
                continue;
            };
            break;
        }
        const st = @import("undo_apply.zig").look(u, a, path_, false);
        const mode = if (st == .file) st.file.mode else 0;
        var was: State = .none;
        if (before) |b| {
            was = .{ .file = .{ .size = b.len, .mode = mode, .hash = u.hash(b), .at = u.keep(b) catch null } };
            if (was.file.at == null) was.file.no = .full;
        }
        try list.append(a, .{ .path = path_, .was = was, .now = .{ .file = .{ .size = after.len, .mode = mode, .hash = u.hash(after) } } });
        @import("undo_lanes.zig").edits(u, path_);
        try u.add(.{ .changes = list.items });
    }

    /// The exchanges from `row` on were taken back: how many steps that is.
    pub fn mark(u: *Undo, row: usize) !usize {
        var n: usize = 0;
        while (n < u.steps.items.len and u.steps.items[u.steps.items.len - 1 - n].row >= row) n += 1;
        if (n == 0) return 0;
        try move(u.arena.allocator(), n, &u.steps, &u.undone);
        if (u.writes()) u.write(.{ .undone = n }) catch {};
        return n;
    }

    /// The last `n` steps taken back came again.
    pub fn unmark(u: *Undo, n: usize) !void {
        if (n == 0) return;
        try move(u.arena.allocator(), n, &u.undone, &u.steps);
        if (u.writes()) u.write(.{ .redone = n }) catch {};
    }

    fn move(a: Allocator, n: usize, from: *std.ArrayList(Step), to: *std.ArrayList(Step)) !void {
        for (0..@min(n, from.items.len)) |_| try to.append(a, from.pop().?);
    }

    /// The conversation has its id now.
    pub fn named(u: *Undo, id: []const u8) !void {
        if (u.base.len == 0 or u.named_) return;
        const new = try u.arena.allocator().dupe(u8, id);
        if (u.name.len > 0) {
            u.rest();
            var b: [std.fs.max_path_bytes]u8 = undefined;
            const old = try std.fmt.bufPrint(&b, "{s}", .{try u.path("")});
            const was = u.name;
            u.name = new;
            u.shut(); // Windows does not move a folder with an open file in it
            cwd().rename(old, cwd(), try u.path(""), u.io) catch |e| {
                u.name = was;
                u.files() catch {};
                return e;
            };
            try u.files();
        }
        u.name = new; // its folder comes with the first change
        u.named_ = true;
        if (u.link != null) try u.ready();
    }

    fn shut(u: *Undo) void {
        if (u.log) |f| f.close(u.io);
        if (u.pack) |f| f.close(u.io);
        u.log = null;
        u.pack = null;
    }

    /// Go on with a stored conversation.
    pub fn open(u: *Undo, id: []const u8) !void {
        u.leave();
        u.rest();
        if (u.base.len == 0) return;
        const a = u.arena.allocator();
        u.name = try a.dupe(u8, id);
        u.named_ = true;
        cwd().access(u.io, try u.path("log"), .{}) catch { // it changed nothing, or too long ago
            u.lacks = .all;
            return;
        };
        u.files() catch { // that chat goes on with it, this one starts its own
            u.lacks = .busy;
            u.name = "";
            u.named_ = false;
            return;
        };
        const s = try cwd().readFileAlloc(u.io, try u.path("log"), a, .limited(256 << 20));
        const whole = s[0 .. (std.mem.lastIndexOfScalar(u8, s, '\n') orelse return) + 1]; // a line cut off by a crash goes
        u.log_end = whole.len;
        if (whole.len < s.len) try u.log.?.setLength(u.io, whole.len);
        u.begun = true;
        var it = std.mem.tokenizeScalar(u8, whole, '\n');
        while (it.next()) |l| {
            const x = std.json.parseFromSliceLeaky(Line, a, l, .{ .ignore_unknown_fields = true }) catch continue;
            if (x.root) |r| {
                u.log_root = r;
                if (x.id_len) |n| if (std.mem.eql(u8, r, u.root)) {
                    u.id_len = n;
                };
            }
            if (x.link) |k| u.link = k;
            if (x.step) |k| {
                var here_ = k;
                if (!std.mem.eql(u8, u.log_root, u.root)) here_.root = u.log_root;
                try u.steps.append(a, here_);
                u.undone.clearRetainingCapacity();
            }
            if (x.undone) |r| try move(a, r, &u.steps, &u.undone);
            if (x.redone) |r| try move(a, r, &u.undone, &u.steps);
            if (x.all) |r| for (u.steps.items) |*k| {
                k.row = r;
            };
        }
    }

    /// The conversation goes on in a new one (`how`), and the open exchange with it: its steps,
    /// from `row` on in the old one, go over.
    pub fn cut(u: *Undo, link: Link) !void {
        var held: std.heap.ArenaAllocator = .init(u.gpa);
        defer held.deinit();
        const a = held.allocator();
        var over: std.ArrayList(Step) = .empty;
        var i = u.steps.items.len;
        while (i > 0 and u.steps.items[i - 1].row >= link.row) i -= 1;
        for (u.steps.items[i..]) |s| try over.append(a, try copied(a, s));
        var aside: [std.fs.max_path_bytes]u8 = undefined; // their clones wait here while the folders change
        for (over.items) |s| for (s.changes) |c| for ([_]State{ c.was, c.now }) |st| if (st == .file and st.file.big != 0) {
            var b: [std.fs.max_path_bytes]u8 = undefined;
            cwd().rename(try u.bigPath(&b, st.file.big), cwd(), try u.passing(&aside, st.file.big), u.io) catch {};
        };
        if (over.items.len > 0) u.rest();
        const pack = if (over.items.len > 0) u.pack else null;
        if (pack != null) u.pack = null; // still read below
        defer if (pack) |p| p.close(u.io);
        if (over.items.len > 0 and u.writes()) u.write(.{ .undone = over.items.len }) catch {};
        const kept: Link = .{ .from = try a.dupe(u8, link.from), .how = link.how, .row = link.row };
        u.leave();
        const own = u.arena.allocator();
        u.link = .{ .from = try own.dupe(u8, kept.from), .how = kept.how, .row = kept.row };
        for (over.items) |*s| {
            for (@constCast(s.changes)) |*c| for ([_]*State{ &c.was, &c.now }) |st| if (st.* == .file and st.file.big != 0) {
                st.file.big = u.keepFile(try u.passing(&aside, st.file.big), st.file.size) catch 0;
                if (st.file.big == 0) st.file.no = .lost;
            } else if (st.* == .file) if (st.file.at) |at| {
                st.file.at = null;
                const p = pack orelse continue;
                const b = try u.gpa.alloc(u8, @intCast(st.file.size));
                defer u.gpa.free(b);
                if ((p.readPositionalAll(u.io, b, at) catch 0) == b.len) st.file.at = u.keep(b) catch null;
                if (st.file.at == null) st.file.no = .lost;
            };
            try u.add(s.*);
        }
    }

    fn passing(u: *const Undo, b: []u8, n: u64) ![]const u8 {
        return std.fmt.bufPrint(b, "{s}/pass-{x}", .{ u.base, n });
    }

    /// The exchange that goes on stands at another place now.
    pub fn renumber(u: *Undo, row: usize) void {
        u.row = row;
        for (u.steps.items) |*s| s.row = row;
        if (u.writes() and u.steps.items.len > 0) u.write(.{ .all = row }) catch {};
    }

    /// The oldest contents go, down to half: the log and the pack are written anew.
    fn trim(u: *Undo) !void {
        const a = u.arena.allocator();
        var room: u64 = u.max_pack / 2;
        var i = u.steps.items.len;
        var list: std.ArrayList(*State) = .empty;
        while (i > 0) : (i -= 1) for (@constCast(u.steps.items[i - 1].changes)) |*c| for ([_]*State{ &c.was, &c.now }) |st| if (st.* == .file and st.file.at != null) {
            if (st.file.size > room) {
                room = 0;
                st.file.at = null;
                st.file.no = .old;
            } else {
                room -= st.file.size;
                try list.append(a, st);
            }
        };
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const p = try std.fmt.bufPrint(&b, "{s}", .{try u.path("pack")});
        cwd().deleteFile(u.io, p) catch {}; // the open file still has it
        const new = try cwd().createFile(u.io, p, .{ .read = true, .permissions = private.file_perm, .lock = .exclusive, .lock_nonblocking = true });
        const old = u.pack.?;
        defer old.close(u.io);
        u.pack = new;
        u.end = 0;
        for (list.items) |st| {
            const s = try u.gpa.alloc(u8, @intCast(st.file.size));
            defer u.gpa.free(s);
            const n = old.readPositionalAll(u.io, s, st.file.at.?) catch 0;
            st.file.at = if (n == s.len) u.keep(s) catch null else null;
            if (st.file.at == null) st.file.no = .lost;
        }
        u.rest();
        try u.log.?.setLength(u.io, 0);
        u.log_end = 0;
        u.log_root = "";
        if (u.link) |l| try u.write(.{ .link = l });
        for (u.steps.items) |s| {
            const r = s.root orelse u.root;
            if (!std.mem.eql(u8, r, u.log_root)) try u.write(.{ .root = r, .id_len = if (s.root == null) u.idLen() else null });
            u.log_root = r;
            try u.write(.{ .step = s });
        }
    }
};

fn copied(a: Allocator, x: Step) !Step {
    const changes = try a.dupe(Change, x.changes);
    for (changes) |*c| {
        c.path = try a.dupe(u8, c.path);
        for ([_]*State{ &c.was, &c.now }) |s| switch (s.*) {
            .link => |*l| l.* = try a.dupe(u8, l.*),
            .file => |*f| if (f.oid) |o| {
                f.oid = try a.dupe(u8, o);
            },
            else => {},
        };
    }
    const left = try a.dupe(Left, x.left);
    for (left) |*l| l.path = try a.dupe(u8, l.path);
    const stays = try a.dupe(Stay, x.stays);
    for (stays) |*s| switch (s.*) {
        .commit => |*k| k.* = .{ .id = try a.dupe(u8, k.id), .what = try a.dupe(u8, k.what) },
        .git => |*k| k.what = try a.dupe(u8, k.what),
        .push, .outside => |*k| k.* = try a.dupe(u8, k.*),
        .stash, .staged, .init, .not_kept => {},
    };
    return .{ .row = x.row, .changes = changes, .left = left, .stays = stays };
}

/// When a chat opens: what is too old or too much goes, what a crashed chat left, and what
/// belonged to a conversation that was deleted (`chats`: where those are).
pub fn sweep(gpa: Allocator, io: std.Io, base: []const u8, chats: []const u8, now: i96) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var d = cwd().openDir(io, base, .{ .iterate = true }) catch return;
    defer d.close(io);
    const low = copies_zig.isLow(d.handle);
    const One = struct { name: []const u8, at: i96, size: u64, big: u64 = 0, bigs: []const []const u8 = &.{} };
    var all: std.ArrayList(One) = .empty;
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        const name = try a.dupe(u8, e.name);
        if (e.kind != .directory) { // who works where (undo_lanes.zig), or a clone that did not arrive (cut)
            const st = d.statFile(io, name, .{}) catch continue;
            if (st.size > 1 << 20 or now - st.mtime.nanoseconds > std.time.ns_per_day) d.deleteFile(io, name) catch {};
            continue;
        }
        if (std.mem.startsWith(u8, name, "new-")) {
            const pid = std.fmt.parseInt(i32, std.mem.sliceTo(name[4..], '-'), 10) catch 0;
            if (!alive(pid)) d.deleteTree(io, name) catch {};
            continue;
        }
        const log = d.statFile(io, try std.fs.path.join(a, &.{ name, "log" }), .{}) catch {
            d.deleteTree(io, name) catch {};
            continue;
        };
        const gone = if (chats.len == 0) false else if (cwd().access(io, try std.fmt.allocPrint(a, "{s}/{s}.jsonl", .{ chats, std.mem.sliceTo(name, '@') }), .{})) false else |x| x == error.FileNotFound;
        if (gone or now - log.mtime.nanoseconds > max_age) {
            d.deleteTree(io, name) catch {};
            continue;
        }
        const pack = d.statFile(io, try std.fs.path.join(a, &.{ name, "pack" }), .{}) catch continue;
        var one: One = .{ .name = name, .at = log.mtime.nanoseconds, .size = pack.size };
        var bigs: std.ArrayList([]const u8) = .empty;
        var own = d.openDir(io, name, .{ .iterate = true }) catch continue;
        defer own.close(io);
        var o = own.iterate();
        while (o.next(io) catch null) |x| if (std.mem.startsWith(u8, x.name, "big-")) {
            const p = try std.fs.path.join(a, &.{ name, x.name });
            const st = d.statFile(io, p, .{}) catch continue;
            if (low or now - st.ctime.nanoseconds > max_age_clones) { // (its last change is when it came here)
                d.deleteFile(io, p) catch {};
                continue;
            }
            one.big += st.size;
            try bigs.append(a, p);
        };
        one.bigs = bigs.items;
        try all.append(a, one);
    }
    std.mem.sort(One, all.items, {}, struct {
        fn newer(_: void, x: One, y: One) bool {
            return x.at > y.at;
        }
    }.newer);
    var sum: u64 = 0;
    var big: u64 = 0;
    for (all.items) |x| {
        sum += x.size;
        big += x.big;
        if (sum > max_all) d.deleteTree(io, x.name) catch {} else if (big > max_clones_all) for (x.bigs) |p| d.deleteFile(io, p) catch {};
    }
}

pub fn alive(pid: i32) bool {
    if (builtin.os.tag == .windows) return true; // it stays until its age ends it
    if (pid <= 0) return false;
    const rc = libc.kill(pid, @fromBackingInt(@intCast(0)));
    return rc == 0 or libc.errno(rc) == .PERM;
}
