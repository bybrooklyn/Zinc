//! What a command did to the project's files, for undo.zig: the listing before it against the
//! one after it. Files git does not hold as they are get copied before the command, once
//! (undo_copies.zig). For the others git's name for the contents is enough: /undo asks git for
//! them (undo_git.zig). Nothing of the user's repository is written.
//! 5,000 files cost about 8 ms a command, and 15 more the first time when git holds none of them.
const std = @import("std");
const linux = if (@import("builtin").os.tag == .macos) @import("../../operating_systems/mac/mac_linux.zig") else std.os.linux;
const libc = @import("../../operating_systems/pc.zig").c;
const listing = @import("listing.zig");
const copies = @import("undo_copies.zig");
const lanes_zig = @import("undo_lanes.zig");
const undo_zig = @import("undo.zig");
const Undo = undo_zig.Undo;
const Entry = listing.Entry;
const Change = undo_zig.Change;
const Left = undo_zig.Left;
const State = undo_zig.State;
const Stay = undo_zig.Stay;
const Allocator = std.mem.Allocator;
const works = listing.works;

const max_file = undo_zig.max_file;
const max_step = copies.max_copies; // old contents one command leaves in the pack: all that were copied
const max_made = 8 << 20; // new files that are read: past that one is known by its number, size and time
const tick = listing.tick;

pub const Watch = struct {
    ar: std.heap.ArenaAllocator,
    t0: i64,
    list: listing.List,
    repo: ?listing.Repo,
    head: u64 = 0, // how long git's own account of this checkout was
    stash: u64 = 0,
    since: ?usize = null, // in the background: what the steps from this one on changed is theirs (chat/behind.zig)
    next: ?u64 = null, // macOS: a file with a smaller number was there before

    fn before(w: *const Watch, e: *const Entry) bool {
        return if (w.next) |n| e.ino < n else e.born != 0 and e.born < w.t0 - tick;
    }
};

/// Before a command that may write. Null: there is nothing to watch it with.
pub fn begin(u: *Undo) !?*Watch {
    return beginUntil(u, null);
}

/// The same; `halt` ends the look at the project, which then counts as too large.
pub fn beginUntil(u: *Undo, halt: ?listing.Halt) !?*Watch {
    if (comptime !works) return null;
    if (u.base.len == 0) return null;
    u.copies.halt = halt;
    defer u.copies.halt = null;
    var look = u.look;
    look.halt = halt;
    const wait = u.copies.settle(u.io, u.copies.wait);
    if (copies.isLow(u.dir.handle)) try u.dropBigs();
    var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    errdefer ar.deinit();
    const w = try ar.allocator().create(Watch);
    const a = ar.allocator();
    const t0 = listing.clock(.REALTIME_COARSE);
    lanes_zig.lane(u, .{ .p = libc.getpid(), .s = t0 });
    const repo = try listing.Repo.find(a, u.io, u.root);
    w.* = .{ .ar = undefined, .t0 = t0, .repo = repo, .list = try listing.take(a, u.io, u.dir, repo, u.home, look) };
    if (!w.list.over) try u.copies.fill(u, a, w.list.all.items, @intCast(@max(20, wait)));
    if (repo) |r| {
        w.head = try size(u, a, r.dir, "logs/HEAD");
        w.stash = try size(u, a, r.shared, "logs/refs/stash");
    }
    if (comptime @import("builtin").os.tag == .macos) w.next = linux.nextNumber(u.dir.handle, u.base);
    w.ar = ar;
    return w;
}

pub fn drop(w: *Watch) void {
    var ar = w.ar;
    ar.deinit();
}

const Pair = struct {
    was: ?*Entry,
    now: ?*Entry,
    hidden: bool = false, // what is there now cannot be seen
    known: bool = false, // the file that is there now was here before the command
    old: State = .none,
    new: State = .none,
    moved: ?*Pair = null, // where the old file seems to lie now
    same: bool = false,
};

/// After it. `stays_in`: what the chat knows it did elsewhere.
pub fn end(u: *Undo, w: *Watch, stays_in: []const Stay) !void {
    return endUntil(u, w, stays_in, null);
}

/// The same, with somebody who hears that it takes a while (`halt` as in `beginUntil`).
pub fn endUntil(u: *Undo, w: *Watch, stays_in: []const Stay, halt: ?listing.Halt) !void {
    if (comptime !works) return;
    var look = u.look;
    look.halt = halt;
    defer drop(w);
    const a = w.ar.allocator();
    const t1 = listing.clock(.REALTIME_COARSE);
    defer lanes_zig.lane(u, .{ .p = libc.getpid(), .s = w.t0, .e = t1 });
    defer if (u.copies.short) copies.readAhead(u);
    var stays: std.ArrayList(Stay) = .empty;
    try stays.appendSlice(a, stays_in);
    const repo = w.repo orelse try listing.Repo.find(a, u.io, u.root);
    if (w.repo == null and repo != null) try stays.append(a, .init);
    const after = try listing.take(a, u.io, u.dir, repo, u.home, look);
    if (w.list.over or after.over) {
        try stays.append(a, .{ .not_kept = .over });
        return u.add(.{ .stays = stays.items });
    }
    const moved = if (w.repo) |r| try gitDid(u, a, w, r, after.index != w.list.index, &stays) else null;
    var left: std.ArrayList(Left) = .empty;
    const pairs = try compare(u, a, w, &after, &left);

    const lanes = try lanes_zig.others(u, a);
    var files: usize = 0; // that came with a branch
    var n: usize = 0;
    for (pairs) |p| {
        const e = p.now orelse p.was.?;
        if (w.since) |k| if (changedBy(u, k, e.path)) continue;
        if (lanes.len > 0) switch (lanes_zig.whose(lanes, e.path, if (p.now) |x| x.ctime else folderTime(&after, e.path) orelse t1, w.t0)) {
            .ours => {},
            .theirs => continue,
            .unclear => {
                try left.append(a, .{ .path = e.path, .why = .other_chat });
                continue;
            },
        };
        if (moved != null and (e.kind == .dir or ((p.was == null or p.was.?.oid.len > 0) and (p.now == null or p.now.?.oid.len > 0)))) {
            files += @intFromBool(e.kind != .dir);
            continue;
        }
        pairs[n] = p;
        n += 1;
    }
    if (moved) |what| try stays.append(a, .{ .git = .{ .what = what, .files = files } });
    try contents(u, a, pairs[0..n]);
    var out: std.ArrayList(Change) = .empty;
    for (pairs[0..n]) |p| if (!p.same) try out.append(a, .{ .path = (p.now orelse p.was.?).path, .was = p.old, .now = p.new });
    std.mem.sort(Change, out.items, {}, struct {
        fn less(_: void, x: Change, y: Change) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.less);
    try u.add(.{ .changes = out.items, .left = left.items, .stays = stays.items });
}

fn changedBy(u: *const Undo, from: usize, path: []const u8) bool {
    for (u.steps.items[@min(from, u.steps.items.len)..]) |s| for (s.changes) |x| if (std.mem.eql(u8, x.path, path)) return true;
    return false;
}

/// Two listings: what is different, and in `left` what changed where nothing is kept.
fn compare(u: *Undo, a: Allocator, w: *Watch, after: *const listing.List, left: *std.ArrayList(Left)) ![]Pair {
    const before = w.list.all.items;
    var map: std.StringHashMapUnmanaged(u32) = .empty;
    try map.ensureTotalCapacity(a, @intCast(before.len));
    for (before, 0..) |*e, i| map.putAssumeCapacity(e.path, @intCast(i));
    const seen = try a.alloc(bool, before.len);
    @memset(seen, false);
    var pairs: std.ArrayList(Pair) = .empty;
    var made: std.ArrayList(*Entry) = .empty;
    for (after.all.items) |*e| if (map.get(e.path)) |i| {
        const b = &before[i];
        seen[i] = true;
        if (b.same(e)) continue;
        if (b.out == .no) try pairs.append(a, .{ .was = b, .now = e }) else try left.append(a, .{ .path = e.path, .why = b.why() });
    } else try made.append(a, e);
    for (before, seen) |*b, s| if (!s) {
        var now: ?*Entry = null;
        if (listing.statIn(u.dir.handle, b.path)) |x| { // still there, in a folder that is left out since
            if (b.same(&x)) continue;
            now = try a.create(Entry);
            now.?.* = x;
            now.?.path = b.path;
        }
        const hidden = for (after.shut.items) |d| {
            if (std.mem.startsWith(u8, b.path, d)) break true;
        } else false;
        if (b.out == .no) try pairs.append(a, .{ .was = b, .now = now, .hidden = hidden }) else if (hidden) continue else if (now == null) try left.append(a, .{ .path = b.path, .why = b.why(), .how = .gone });
    };
    var inos: std.AutoHashMapUnmanaged(u64, void) = .empty;
    if (made.items.len > 0) for (before) |*b| try inos.put(a, b.ino, {});
    for (made.items) |e| {
        const known = inos.contains(e.ino); // it was here under another name
        if (!known and e.ctime < w.t0 - tick) continue; // it only shows now: a rule that hid it went, or it lies in a folder moved here
        if (under(before, &map, e.path)) |b| { // in a folder that was left out
            if (left.items.len == 0 or !std.mem.eql(u8, left.items[left.items.len - 1].path, b.path)) try left.append(a, .{ .path = b.path, .why = b.why() });
        } else if (e.out != .no) {
            try left.append(a, .{ .path = e.path, .why = e.why(), .how = .made });
        } else {
            if (!known and w.before(e)) { // older than the command: moved here
                try left.append(a, .{ .path = e.path, .why = .from_there, .how = .made });
                continue;
            }
            try pairs.append(a, .{ .was = null, .now = e, .known = known });
        }
    }
    return pairs.items;
}

/// The folder over `path` that was left out before.
fn under(before: []Entry, map: *const std.StringHashMapUnmanaged(u32), path: []const u8) ?*Entry {
    var p = path;
    while (std.fs.path.dirname(p)) |d| : (p = d) if (map.get(d)) |i| return if (before[i].out != .no and before[i].kind == .dir) &before[i] else null;
    return null;
}

fn folderTime(l: *const listing.List, path: []const u8) ?i64 {
    var p = path;
    while (std.fs.path.dirname(p)) |d| : (p = d) for (l.all.items) |*e| if (std.mem.eql(u8, e.path, d)) return e.ctime;
    return null;
}

/// Both sides as states. The old contents go into the pack; of what git holds only its name for
/// them is kept. A file that just has another name now goes back by its name.
fn contents(u: *Undo, a: Allocator, pairs: []Pair) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(u.gpa);
    std.mem.sort(Pair, pairs, {}, struct { // when not all fits: the most files
        fn less(_: void, x: Pair, y: Pair) bool {
            return (if (x.was) |e| e.size else 0) < (if (y.was) |e| e.size else 0);
        }
    }.less);
    var moved: std.AutoHashMapUnmanaged(u64, *Pair) = .empty;
    for (pairs) |*p| if (p.was == null and p.now.?.kind == .file) try moved.put(a, p.now.?.ino, p);
    var room: u64 = max_step;
    var read: [2]u64 = .{ max_made, max_step };
    for (pairs) |*p| if (p.now) |e| {
        p.new = state(e);
        const left = &read[@intFromBool(p.was != null or p.known)];
        if (e.kind == .file and e.size <= @min(left.*, max_file)) if (try readIn(u, &buf, e)) |s| {
            left.* -= e.size;
            p.new.file.hash = u.hash(s);
        };
    };
    for (pairs) |*p| {
        if (p.hidden) p.new = .hidden;
        const b = p.was orelse continue;
        p.old = state(b);
        if (b.kind != .file) {
            p.same = p.old.same(p.new);
            continue;
        }
        if (moved.get(b.ino)) |m| if (m.now.?.size == b.size and m.now.?.mtime == b.mtime) {
            p.moved = m;
            _ = moved.remove(b.ino); // two names of one file: only one of them can take it back
        };
        if (b.at == null and b.oid.len == u.idLen() and !b.racy) {
            p.old.file.oid = try std.fmt.allocPrint(a, "{x}", .{b.oid});
            p.old.file.hash = @max(1, std.mem.readInt(u64, b.oid[0..8], .big));
            p.same = p.old.same(p.new);
            continue;
        }
        if (b.clone != 0) {
            cloned(u, p) catch |e| {
                if (e == error.OutOfMemory) return e;
                p.old.file.no = if (e == error.NotKept) .large else .full;
            };
            continue;
        }
        if (b.size > max_file and p.old.file.no == .none) p.old.file.no = .large;
        if (p.old.file.no != .none) { // its number, size and time have to do
            p.same = p.old.same(p.new);
            continue;
        }
        if (p.moved == null and !(p.new == .file and p.old.file.sameBytes(p.new.file))) { // else it is only compared
            if (b.size > room) {
                p.old.file.no = .much;
                continue;
            }
            room -= b.size;
        }
        const at = b.at orelse {
            p.old.file.no = .lost;
            continue;
        };
        try buf.resize(u.gpa, @intCast(b.size));
        const n = u.copies.file.?.readPositionalAll(u.io, buf.items, at) catch 0;
        settle(u, p, if (n == b.size) buf.items else null);
    }
}

/// A file of which there is a clone: it goes to the conversation when the file changed or went.
fn cloned(u: *Undo, p: *Pair) !void {
    const b = p.was.?;
    const f = &p.old.file;
    p.same = p.old.same(p.new); // by number, size and time
    if (p.same or (p.new == .file and f.sameBytes(p.new.file))) return;
    if (p.moved) |m| if (m.new.file.ino == f.ino and m.new.file.mtime == f.mtime and m.new.file.size == f.size) return;
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const from = try copies.Copies.clonePath(u, &path, b.clone);
    if (p.new == .file and p.new.file.size == b.size and p.new.file.hash != 0) { // touched, or written anew with the same
        const s = try std.Io.Dir.cwd().readFileAlloc(u.io, from, u.gpa, .limited(max_file + 1));
        defer u.gpa.free(s);
        if (u.hash(s) == p.new.file.hash) {
            f.hash = p.new.file.hash;
            p.same = p.old.same(p.new);
            return;
        }
    }
    f.big = try u.keepFile(from, b.size);
    u.copies.forget(u.gpa, b.path);
}

/// The old contents of `p`, or that they are not to be had. The same size and time prove
/// nothing (`cp -p`), the bytes do.
fn settle(u: *Undo, p: *Pair, bytes: ?[]const u8) void {
    const f = &p.old.file;
    const s = bytes orelse {
        f.no = .lost;
        return;
    };
    f.hash = u.hash(s);
    if (p.new == .file and p.new.file.sameBytes(f.*)) {
        p.same = p.old.same(p.new); // else only its mode changed
        return;
    }
    if (p.moved) |m| if (m.new.file.hash == f.hash) return;
    f.at = u.keep(s) catch {
        f.no = .full;
        return;
    };
}

fn state(e: *const Entry) State {
    return switch (e.kind) {
        .dir => .{ .dir = e.mode },
        .link => .{ .link = e.to },
        .file => .{ .file = .{ .size = e.size, .mode = e.mode, .mtime = e.mtime, .ino = e.ino, .no = e.no } },
        .other => .other,
    };
}

/// What the command did in the repository, by git's own account of it (the reflog). Returned:
/// a move to other commits, with which files came and went.
fn gitDid(u: *Undo, a: Allocator, w: *Watch, r: listing.Repo, staged: bool, stays: *std.ArrayList(Stay)) !?[]const u8 {
    var moved: ?[]const u8 = null;
    var from: []const u8 = "";
    var quiet = true;
    for (try grown(u, a, r.dir, "logs/HEAD", w.head)) |l| { // "old new Name <mail> time zone\twhat: more"
        quiet = false;
        const tab = std.mem.indexOfScalar(u8, l, '\t') orelse continue;
        const hex = 2 * r.hash;
        if (l.len < 2 * hex + 2 or tab < 2 * hex + 2) continue;
        const what = l[tab + 1 ..];
        const id = l[hex + 1 ..][0..hex];
        if (std.mem.startsWith(u8, what, "commit")) {
            const c = std.mem.indexOf(u8, what, ": ") orelse continue;
            try stays.append(a, .{ .commit = .{ .id = id[0..7], .what = what[c + 2 ..] } });
        } else if (std.mem.startsWith(u8, what, "checkout: moving from ")) {
            const t = what["checkout: moving from ".len..];
            const to = std.mem.indexOf(u8, t, " to ") orelse continue;
            if (from.len == 0) from = t[0..to];
            if (std.mem.eql(u8, l[0..hex], id)) continue; // a new branch where it stood: no file came or went with it
            moved = if (std.mem.eql(u8, from, t[to + 4 ..])) null else try std.fmt.allocPrint(a, "checkout: moving from {s} to {s}", .{ from, t[to + 4 ..] });
        } else if (!std.mem.eql(u8, l[0..hex], id)) moved = what; // (a stash resets to the same commit)
    }
    const stash = (try grown(u, a, r.shared, "logs/refs/stash", w.stash)).len > 0;
    if (stash) try stays.append(a, .stash);
    if (quiet and staged and !stash) try stays.append(a, .staged);
    return moved;
}

/// The lines a file of git's got since it was `from` long.
fn grown(u: *Undo, a: Allocator, dir: []const u8, name: []const u8, from: u64) ![]const []const u8 {
    const f = std.Io.Dir.cwd().openFile(u.io, try std.fs.path.join(a, &.{ dir, name }), .{}) catch return &.{};
    defer f.close(u.io);
    const len = f.length(u.io) catch return &.{};
    if (len <= from or len - from > 1 << 20) return &.{};
    const s = try a.alloc(u8, @intCast(len - from));
    const n = f.readPositionalAll(u.io, s, from) catch return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, s[0..n], '\n');
    while (it.next()) |l| try out.append(a, l);
    return out.items;
}

fn size(u: *Undo, a: Allocator, dir: []const u8, name: []const u8) !u64 {
    const st = std.Io.Dir.cwd().statFile(u.io, try std.fs.path.join(a, &.{ dir, name }), .{}) catch return 0;
    return st.size;
}

// The project's files, never through a link.

/// The bytes of a file, if they are still those of the listing.
fn readIn(u: *Undo, buf: *std.ArrayList(u8), e: *const Entry) !?[]const u8 {
    const fd = listing.openIn(u.dir.handle, e.path, .{ .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true }) catch return null;
    defer _ = linux.close(fd);
    try buf.resize(u.gpa, @intCast(e.size));
    const f: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    const n = f.readPositionalAll(u.io, buf.items, 0) catch return null;
    const now = listing.stat(fd, "") orelse return null;
    return if (n == e.size and now.mtime == e.mtime and now.size == e.size) buf.items else null;
}
