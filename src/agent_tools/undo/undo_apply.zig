//! Puts files back (undo.zig), and brings the changes in again for /redo. Each file is looked at
//! first: one that is not as this chat left it belongs to somebody else by now and stays. A file
//! is written beside its place and then takes it, so a crash leaves whole files, and doing the
//! same again goes on where it stopped: what is back already is passed over.
const std = @import("std");
const builtin = @import("builtin");
const undo_zig = @import("undo.zig");
const Undo = undo_zig.Undo;
const State = undo_zig.State;
const File = undo_zig.File;
const Step = undo_zig.Step;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// A path on its way from one state to another.
pub const Item = struct {
    path: []const u8,
    from: State, // as this chat left it
    to: State,
    mixed: bool = false, // somebody else changed it between two of our steps: it goes back to theirs
    now: State = .none,
    did: enum {
        waits,
        nothing, // it is as it should be
        back,
        removed,
        moved, // back to its old name
        changed, // by somebody else since: it stays
        no_copy, // `to.file.no` says why
        full, // a folder with other things in it: it stays
        failed,
    } = .waits,
    old: ?*Item = null, // the file is still there under this one's name
    taken: bool = false, // and here it is the other way round
    twin: bool = false, // it had another name (a hard link), which keeps the change
    err: ?anyerror = null,
};

/// What takes the exchanges from `row` on back, by path.
pub fn plan(u: *const Undo, a: Allocator, row: usize) ![]Item {
    var out: std.ArrayList(Item) = .empty;
    var at: std.StringHashMapUnmanaged(usize) = .empty;
    var i = u.steps.items.len;
    while (i > 0 and u.steps.items[i - 1].row >= row) {
        i -= 1;
        const s = &u.steps.items[i];
        if (s.root != null) continue; // in another folder
        for (s.changes) |c| {
            const g = try at.getOrPut(a, c.path);
            if (!g.found_existing) {
                g.value_ptr.* = out.items.len;
                try out.append(a, .{ .path = c.path, .from = c.now, .to = c.was });
                continue;
            }
            const x = &out.items[g.value_ptr.*];
            if (x.mixed) continue;
            if (c.now.same(x.to) or (x.to == .dir and c.now == .dir)) x.to = c.was else x.mixed = true;
        }
    }
    return out.items;
}

/// Do it. The items say afterwards what came of each. Returned: the way back.
pub fn apply(u: *Undo, a: Allocator, items: []Item) ![]Item {
    std.mem.sort(Item, items, {}, byPath);
    var back: std.ArrayList(Item) = .empty;
    var git: std.ArrayList(*Item) = .empty;
    var goes: std.AutoHashMapUnmanaged(u64, *Item) = .empty; // files by their number, and by what is in them: one may be another's old self
    for (items) |*x| {
        if (x.to == .file and x.to.file.big != 0 and !u.hasBig(x.to.file.big)) {
            x.to.file.big = 0;
            x.to.file.no = .old;
        }
        x.now = look(u, a, x.path, (x.from == .file and x.from.file.hash != 0) or (x.to == .file and x.to.file.hash != 0));
        // (`.other` as `from` was only seen as its kind: what stands there now in another kind is not
        // this chat's to take. `.hidden` only says it could not be seen then, in a folder the chat
        // shut: seen again once that folder is open, it is still the chat's.)
        const outsider = x.from != .hidden and !x.now.same(x.from);
        if (x.now.same(x.to)) x.did = .nothing else if (outsider and !(x.now == .dir and x.from == .dir)) x.did = .changed;
        if (x.did == .waits and x.now == .dir and x.to == .dir and x.to.dir & 0o700 == 0o700) { // now, or what is in it cannot be seen
            try back.append(a, .{ .path = x.path, .from = x.to, .to = x.now });
            run(x, modeOf(u, x));
        }
        if (x.did == .waits and x.now == .file and !(x.to == .file and x.now.file.sameBytes(x.to.file))) {
            try goes.put(a, x.now.file.ino, x);
            if (x.now.file.hash != 0) try goes.put(a, ~x.now.file.hash, x);
        }
    }
    for (items) |*x| if (x.did == .waits and x.to == .file and !x.to.file.kept() and !(x.now == .file and x.now.file.sameBytes(x.to.file))) {
        const there = for ([_]u64{ x.to.file.ino, ~x.to.file.hash }) |k| {
            const y = goes.get(k) orelse continue;
            if (!y.now.file.sameBytes(x.to.file) or (x.to.file.oid != null and y.now.file.ino != x.to.file.ino)) continue; // (git has the contents: a copy of it is no move)
            if (!y.taken) break y;
            if (alike(items, x.to.file)) |z| break z;
        } else null;
        if (there != null) {
            const f = there.?.now.file; // no old self, just the same bytes: its other names are not ours to change
            if (x.now == .dir or there.?.to == .dir or (f.ino != x.to.file.ino and f.mode != x.to.file.mode)) { // or it lies in the folder that goes first, or where one comes
                x.to.file = saved(u, there.?.path, x.to.file);
                if (!x.to.file.kept()) x.did = .no_copy;
            } else {
                x.old = there;
                there.?.taken = true;
            }
        } else {
            if (x.to.file.oid == null) if (copyOf(u, x.to.file)) |f| {
                x.to.file.at = f.at;
                x.to.file.big = f.big;
                x.to.file.oid = f.oid;
                x.to.file.hash = f.hash;
            };
            if (x.to.file.kept()) continue;
            if (x.to.file.oid != null) {
                try git.append(a, x);
                continue;
            }
            x.did = .no_copy;
            if (x.to.file.no == .none) x.to.file.no = .lost;
        }
    };
    if (comptime @import("listing.zig").works) if (git.items.len > 0) @import("undo_git.zig").fetch(u, a, git.items) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    for (git.items) |x| if (x.to.file.at == null) {
        x.did = .no_copy;
        x.to.file.no = .lost;
    };
    for (items) |*x| if (x.did == .waits) { // the way back holds what is about to go
        const over = x.now == .file and !x.taken and !(x.to == .file and x.now.file.sameBytes(x.to.file));
        try back.append(a, .{ .path = x.path, .from = x.to, .to = if (over) .{ .file = saved(u, x.path, x.now.file) } else x.now });
    };
    // what goes; new folders; files that go back by name; folders that go, the deepest first; contents
    for (items) |*x| if (x.did == .waits and !x.taken and (x.now == .file or x.now == .link or (x.now == .other and x.from == .other)) and (x.to == .none or x.to == .dir)) run(x, remove(u, x.path));
    for (items) |*x| if (x.to == .dir and x.now != .dir and (x.did == .waits or x.did == .back)) run(x, folder(u, x));
    renames(u, items);
    var i = items.len;
    while (i > 0) {
        i -= 1;
        const x = &items[i];
        if (x.now != .dir or x.to == .dir or x.did != .waits) continue;
        if (removeDir(u, x.path)) |_| {
            if (x.to == .none) x.did = .removed;
        } else |e| {
            x.did = if (e == error.DirNotEmpty) .full else .failed;
            x.err = e;
        }
    }
    for (items) |*x| if (x.did == .waits and x.to == .file and x.old == null) run(x, file(u, items, x));
    for (items) |*x| if (x.did == .waits and x.to == .link) run(x, link(u, x));
    i = items.len; // modes last: they may shut a folder
    while (i > 0) {
        i -= 1;
        const x = &items[i];
        if (x.to == .dir and (x.did == .waits or (x.did == .back and x.now != .dir))) run(x, modeOf(u, x));
    }
    for (items) |*x| if (x.did == .waits) {
        x.did = .failed;
    };
    return back.items;
}

/// Another file that goes and has the same in it.
fn alike(items: []Item, f: File) ?*Item {
    for (items) |*z| if (z.did == .waits and !z.taken and z.now == .file and z.now.file.sameBytes(f) and !(z.to == .file and z.to.file.sameBytes(f))) return z;
    return null;
}

/// Files that only lie under another name go back by it. One whose own place is still another's
/// old self waits for that one; where they go round in a circle, a copy opens it.
fn renames(u: *Undo, items: []Item) void {
    while (true) {
        var went = false;
        var stuck: ?*Item = null;
        for (items) |*x| if (x.old) |y| if (x.did == .waits) {
            if (x.taken) {
                stuck = x;
                continue;
            }
            run(x, rename(u, y.path, x.path, x.to.file.mode));
            if (x.did != .back) continue;
            went = true;
            x.did = .moved;
            y.now = .none;
            y.taken = false;
            if (y.to == .none) y.did = .nothing; // it is told with the other
        };
        if (went) continue;
        const x = stuck orelse return;
        x.to.file = saved(u, x.old.?.path, x.to.file);
        x.old.?.taken = false;
        x.old = null;
        if (!x.to.file.kept()) x.did = .no_copy;
    }
}

fn byPath(_: void, x: Item, y: Item) bool {
    return std.mem.lessThan(u8, x.path, y.path);
}

fn run(x: *Item, r: anyerror!void) void {
    if (r) |_| x.did = if (x.to == .none) .removed else .back else |e| {
        x.did = .failed;
        x.err = e;
    }
}

/// The same contents in another step: a file moved or got another mode, and was changed later.
fn copyOf(u: *const Undo, f: File) ?File {
    for (u.steps.items) |s| for (s.changes) |c| for ([_]State{ c.was, c.now }) |x|
        if (x == .file and (x.file.at != null or x.file.oid != null or (x.file.big != 0 and u.hasBig(x.file.big))) and x.file.sameBytes(f)) return x.file;
    return null;
}

/// `f`, which stands at `path`, with a copy in the pack.
fn saved(u: *Undo, path: []const u8, f: File) File {
    var x = f;
    x.no = .large;
    if (f.size > undo_zig.max_file) {
        const at = At.of(u, path) catch return x;
        defer at.close(u);
        x.big = u.keepClone(at.d, at.name, f.size) catch |e| {
            if (e == error.DriveLow) x.no = .full;
            return x;
        };
        x.no = .none;
        return x;
    }
    x.no = .lost;
    const s = bytesOf(u, path) orelse return x;
    defer u.gpa.free(s);
    x.hash = u.hash(s);
    x.at = u.keep(s) catch null;
    x.no = if (x.at == null) .full else .none;
    return x;
}

/// The folder a path is in, opened without following a link, and the name in it.
const At = struct {
    d: Dir,
    name: []const u8,
    own: bool,

    fn of(u: *const Undo, path: []const u8) !At {
        const up = std.fs.path.dirname(path) orelse return .{ .d = u.dir, .name = path, .own = false };
        const name = std.fs.path.basename(path);
        if (comptime !@import("listing.zig").works) return .{ .d = try u.dir.openDir(u.io, up, .{ .follow_symlinks = false }), .name = name, .own = true };
        const fd = try @import("listing.zig").openIn(u.dir.handle, up, .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true });
        return .{ .d = .{ .handle = fd }, .name = name, .own = true };
    }

    fn close(x: At, u: *const Undo) void {
        if (x.own) x.d.close(u.io);
    }
};

/// What stands at `path` now; `deep`: with a hash of what is in it.
pub fn look(u: *Undo, a: Allocator, path: []const u8, deep: bool) State {
    const at = At.of(u, path) catch return .none;
    defer at.close(u);
    const st = at.d.statFile(u.io, at.name, .{ .follow_symlinks = false }) catch |e| return if (e == error.FileNotFound or e == error.NotDir) .none else .other;
    const mode: u16 = if (builtin.os.tag == .windows) 0 else @intCast(st.permissions.toMode() & 0o7777);
    switch (st.kind) {
        .directory => return .{ .dir = mode },
        .sym_link => {
            var b: [std.fs.max_path_bytes]u8 = undefined;
            const n = at.d.readLink(u.io, at.name, &b) catch return .other;
            return .{ .link = a.dupe(u8, b[0..n]) catch return .other };
        },
        .file => {
            var f: File = .{ .size = st.size, .mode = mode, .mtime = @intCast(st.mtime.nanoseconds), .ino = @intCast(st.inode) };
            if (u.put_back.get(.{ f.ino, @bitCast(f.mtime) })) |x| {
                f.ino = x[0];
                f.mtime = @bitCast(x[1]);
            }
            if (deep and st.size <= undo_zig.max_file) if (bytesOf(u, path)) |s| {
                f.hash = u.hash(s);
                u.gpa.free(s);
            };
            return .{ .file = f };
        },
        else => return .other,
    }
}

/// The same with a copy of the file in the account, for a change that comes now.
pub fn copied(u: *Undo, a: Allocator, path: []const u8) State {
    const s = look(u, a, path, true);
    return if (s == .file) .{ .file = saved(u, path, s.file) } else s;
}

fn bytesOf(u: *const Undo, path: []const u8) ?[]const u8 {
    const at = At.of(u, path) catch return null;
    defer at.close(u);
    // (a link in its place by now leads to a file that is not the project's)
    if (comptime !@import("listing.zig").works) return at.d.readFileAlloc(u.io, at.name, u.gpa, .limited(undo_zig.max_file + 1)) catch null;
    const f: std.Io.File = .{ .handle = @import("listing.zig").openIn(at.d.handle, at.name, .{ .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true }) catch return null, .flags = .{ .nonblocking = false } };
    defer f.close(u.io);
    if ((f.stat(u.io) catch return null).kind != .file) return null;
    var b: [4096]u8 = undefined;
    var r = f.reader(u.io, &b);
    return r.interface.allocRemaining(u.gpa, .limited(undo_zig.max_file + 1)) catch null;
}

fn remove(u: *const Undo, path: []const u8) !void {
    const at = try At.of(u, path);
    defer at.close(u);
    try at.d.deleteFile(u.io, at.name);
}

fn removeDir(u: *const Undo, path: []const u8) !void {
    const at = try At.of(u, path);
    defer at.close(u);
    try at.d.deleteDir(u.io, at.name);
}

fn folder(u: *const Undo, x: *const Item) !void {
    const at = try At.of(u, x.path);
    defer at.close(u);
    try at.d.createDir(u.io, at.name, .default_dir);
}

fn modeOf(u: *const Undo, x: *const Item) !void {
    const at = try At.of(u, x.path);
    defer at.close(u);
    try setMode(u, at, x.to.dir);
}

fn setMode(u: *const Undo, at: At, mode: u16) !void {
    if (builtin.os.tag != .windows and mode != 0) try at.d.setFilePermissions(u.io, at.name, .fromMode(mode), .{ .follow_symlinks = false });
}

fn rename(u: *Undo, old: []const u8, new: []const u8, mode: u16) !void {
    try parents(u, new);
    const from = try At.of(u, old);
    defer from.close(u);
    const to = try At.of(u, new);
    defer to.close(u);
    try from.d.rename(from.name, to.d, to.name, u.io);
    try setMode(u, to, mode);
}

/// The folders over a file that has to come back, when somebody took them away since.
fn parents(u: *Undo, path: []const u8) !void {
    const up = std.fs.path.dirname(path) orelse return;
    const at = At.of(u, path) catch {
        try parents(u, up);
        const top = try At.of(u, up);
        defer top.close(u);
        return top.d.createDir(u.io, top.name, .default_dir);
    };
    at.close(u);
}

fn file(u: *Undo, items: []const Item, x: *Item) !void {
    const f = x.to.file;
    try parents(u, x.path);
    const at = try At.of(u, x.path);
    defer at.close(u);
    // its time stays now: a build has to see that it changed
    const same = x.now == .file and x.now.file.sameBytes(f);
    if (same and (try at.d.statFile(u.io, at.name, .{ .follow_symlinks = false })).nlink < 2) return setMode(u, at, f.mode);
    const s = if (same) bytesOf(u, x.path) orelse return error.NotKept else ""; // (another name of the file keeps its mode)
    defer if (same) u.gpa.free(s);
    var b: [32]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&b, ".zn-undo-{x}", .{u.hash(x.path)});
    {
        at.d.deleteFile(u.io, tmp) catch {}; // from a crash
        const t = try at.d.createFile(u.io, tmp, .{ .exclusive = true, .permissions = @import("../../operating_systems/private.zig").file_perm });
        defer t.close(u.io);
        errdefer at.d.deleteFile(u.io, tmp) catch {};
        if (builtin.os.tag != .windows and x.now == .file) if (at.d.openFile(u.io, at.name, .{ .follow_symlinks = false })) |old| {
            defer old.close(u.io);
            const st = try old.stat(u.io);
            @import("../files/whole.zig").alike(u.io, old, t, st) catch {}; // its ACL and attributes, as far as they go
            // (another number than before: a command put a link to some other file here)
            if (!same and st.nlink > 1 and (f.ino == 0 or f.ino == x.now.file.ino)) {
                var n: u64 = 0;
                for (items) |*y| n += @intFromBool(y.now == .file and y.now.file.ino == x.now.file.ino and y.to == .file);
                x.twin = st.nlink > n;
            }
        } else |_| {};
        if (same) try t.writeStreamingAll(u.io, s) else try u.give(f, t);
        if (f.hash == 0) { // it is known by its number and time, and gets new ones here
            const st = try t.stat(u.io);
            try u.put_back.put(u.gpa, .{ @intCast(st.inode), @bitCast(@as(i64, @intCast(st.mtime.nanoseconds))) }, .{ f.ino, @bitCast(f.mtime) });
        }
        if (builtin.os.tag != .windows) try t.setPermissions(u.io, .fromMode(if (f.mode == 0) 0o644 else f.mode));
    }
    errdefer at.d.deleteFile(u.io, tmp) catch {};
    if (x.now == .link) try at.d.deleteFile(u.io, at.name); // (a rename puts the file over the link; Windows does not)
    try at.d.rename(tmp, at.d, at.name, u.io);
}

fn link(u: *Undo, x: *const Item) !void {
    try parents(u, x.path);
    const at = try At.of(u, x.path);
    defer at.close(u);
    if (x.now == .file or x.now == .link) try at.d.deleteFile(u.io, at.name);
    try at.d.symLink(u.io, x.to.link, at.name, .{});
}
