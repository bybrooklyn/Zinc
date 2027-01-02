//! Every file of the project as it is at one moment: undo (undo_watch.zig) takes one before a
//! command and one after it. Left out: folders and large files that git ignores, and folders a build
//! makes again (`again`). A file whose times are those in git's index is one git holds, so nobody has to copy it.
//! Linux and macOS. 5,000 files take about 4 ms.
const std = @import("std");
const linux = if (@import("builtin").os.tag == .macos) @import("../../operating_systems/mac/mac_linux.zig") else std.os.linux;
/// Where a command's changes can be seen.
const dos = @import("builtin").os.tag == .windows;
pub const works = @import("builtin").os.tag == .linux or @import("builtin").os.tag == .macos;
const Index = @import("../git/git_index.zig");
const Rules = @import("../files/ignore.zig").Rules;
const Allocator = std.mem.Allocator;
const ns = std.time.ns_per_s;
/// A file's times can be this much behind the clock.
pub const tick = 10 * std.time.ns_per_ms;

/// Folders that a program makes again, whatever the project is. No one keeps work in them.
pub const build_dirs = [_][]const u8{ "node_modules", "zig-out", ".zig-cache", "zig-cache", "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", ".venv", ".next", ".turbo", ".gradle" };
/// Names that builds use, and people for their results and scripts: only where git ignores the
/// folder, or a build has left its mark in it.
const maybe_dirs = [_][]const u8{ "target", "dist", "build", "out", "coverage", "venv" };
const marks = [_][:0]const u8{ "CACHEDIR.TAG", "pyvenv.cfg", "CMakeCache.txt" }; // cargo and others; Python; CMake
pub const build_ends = [_][]const u8{ ".o", ".pyc", ".class", ".gcda", ".gcno" };
const maybe_ends = [_][]const u8{ ".a", ".so", ".obj" }; // a library somebody was given has them too, and a 3D model

/// Why there is no copy of a file.
pub const Why = enum {
    none,
    large, // over max_file
    much, // the others filled the room for copies
    full, // the drive has no room
    lost, // it went away while it was read, or git has it no more
    old, // so many copies came after it that this one had to go
    fresh, // large, and not on the drive yet: a copy would have waited for that
};

pub const Entry = struct {
    path: []const u8, // from the project's folder
    kind: enum { file, link, dir, other },
    out: enum { no, ignored, build } = .no,
    mode: u16,
    size: u64,
    ino: u64,
    mtime: i64,
    ctime: i64,
    born: i64, // 0: the drive does not say
    to: []const u8 = "", // where a link leads
    oid: []const u8 = "", // git's name for what is in it
    racy: bool = false, // it changed in the moment the index was written: `oid` may be the one before
    at: ?u64 = null, // its copy (undo_copies.zig)
    clone: u32 = 0, // or the number of its clone
    no: Why = .none,

    pub fn why(x: *const Entry) @FieldType(@import("undo.zig").Left, "why") {
        return if (x.out == .build) .build else .ignored;
    }

    pub fn same(x: *const Entry, y: *const Entry) bool {
        return x.kind == y.kind and x.mode == y.mode and ((x.kind == .dir and x.out == .no) or (x.size == y.size and x.ino == y.ino and x.mtime == y.mtime and x.ctime == y.ctime));
    }
};

pub const List = struct {
    all: std.ArrayList(Entry) = .empty,
    over: bool = false, // too many files, or too slow a drive: it is not whole
    shut: std.ArrayList([]const u8) = .empty, // folders that let nobody in (chmod -R 644)
    index: u64 = 0, // which contents git's index names, as a hash
};

/// The repository the project is in, or is.
pub const Repo = struct {
    dir: []const u8, // this checkout's own git folder
    shared: []const u8, // the main one's, for a worktree
    prefix: []const u8, // the project's folder in it: "" or "sub/"
    top: []const u8,
    hash: usize,

    pub fn find(a: Allocator, io: std.Io, root: []const u8) !?Repo {
        const cwd = std.Io.Dir.cwd();
        var top = root;
        while (true) : (top = std.fs.path.dirname(top) orelse return null) {
            const dot = try std.fs.path.join(a, &.{ top, ".git" });
            const st = cwd.statFile(io, dot, .{ .follow_symlinks = false }) catch continue;
            var dir: []const u8 = dot;
            if (st.kind != .directory) {
                const t = cwd.readFileAlloc(io, dot, a, .limited(4096)) catch return null;
                if (!std.mem.startsWith(u8, t, "gitdir:")) return null;
                dir = try std.fs.path.resolve(a, &.{ top, std.mem.trim(u8, t[7..], " \r\n") });
            }
            var shared = dir;
            if (cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ dir, "commondir" }), a, .limited(4096))) |t|
                shared = try std.fs.path.resolve(a, &.{ dir, std.mem.trim(u8, t, " \r\n") })
            else |_| {}
            const conf = cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ shared, "config" }), a, .limited(1 << 20)) catch "";
            const sha256 = if (std.ascii.findIgnoreCase(conf, "objectformat")) |i| std.ascii.findIgnoreCase(std.mem.sliceTo(conf[i..], '\n'), "sha256") != null else false;
            const prefix = if (top.len == root.len) "" else try std.mem.concat(a, u8, &.{ std.mem.trimStart(u8, root[top.len..], if (dos) "/\\" else "/"), "/" });
            if (dos) std.mem.replaceScalar(u8, @constCast(prefix), '\\', '/'); // (git's names have it so)
            return .{ .dir = dir, .shared = shared, .prefix = prefix, .top = top, .hash = if (sha256) 32 else 20 };
        }
    }
};

/// Asked while a project is looked through, some hundred times a second: true ends it.
pub const Halt = struct {
    ctx: *anyopaque,
    f: *const fn (*anyopaque) bool,

    pub fn now(h: ?Halt) bool {
        return if (h) |x| x.f(x.ctx) else false;
    }
};

pub const Limits = struct {
    files: usize = 100_000,
    ms: i64 = 2000,
    stop: ?*std.atomic.Value(bool) = null,
    halt: ?Halt = null,
    ignored: u64 = 64 << 10, // a file git ignores counts like any other up to this size (.env: git cannot bring it back)
};

/// `a` keeps all of it: an arena.
pub fn take(a: Allocator, io: std.Io, root: std.Io.Dir, repo: ?Repo, home: []const u8, lim: Limits) !List {
    if (comptime !works) return .{ .over = true };
    var w: Walk = .{ .a = a, .lim = lim, .t0 = clock(.MONOTONIC), .rules = .{ .a = a }, .git = repo != null };
    if (repo) |r| {
        try w.index(io, r);
        if (r.prefix.len == 0 or w.held.items.len > 0) { // else a repository over it (dotfiles in HOME) has no say here
            @memcpy(w.path[0..r.prefix.len], r.prefix);
            w.top = r.prefix.len;
            try w.above(io, r, home);
        }
    }
    const rc = linux.openat(root.handle, ".", .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.NoFolder;
    try w.folder(@intCast(rc), w.top, false);
    return w.list;
}

const Walk = struct {
    a: Allocator,
    lim: Limits,
    t0: i64,
    rules: Rules,
    list: List = .{},
    known: std.StringHashMapUnmanaged(u32) = .empty,
    held: std.ArrayList(Index.Entry) = .empty, // git's, in its order
    index_at: i64 = 0, // when the index was written
    git: bool,
    top: usize = 0, // the project's own path in the repository ends here
    path: [std.fs.max_path_bytes]u8 = undefined,
    buf: [32 << 10]u8 align(8) = undefined,

    fn index(w: *Walk, io: std.Io, r: Repo) !void {
        const p = try std.fs.path.join(w.a, &.{ r.dir, "index" });
        const st = std.Io.Dir.cwd().statFile(io, p, .{}) catch return;
        w.index_at = @intCast(st.mtime.nanoseconds);
        const s = std.Io.Dir.cwd().readFileAlloc(io, p, w.a, .limited(256 << 20)) catch return;
        var it: Index.Index = .init(w.a, s, r.hash);
        try w.known.ensureTotalCapacity(w.a, it.left);
        while (try it.next()) |e| {
            if (!std.mem.startsWith(u8, e.path, r.prefix) or e.isRepo()) continue;
            w.list.index = std.hash.Wyhash.hash(std.hash.Wyhash.hash(w.list.index +% e.mode, e.oid), e.path);
            w.known.putAssumeCapacity(e.path, @intCast(w.held.items.len));
            try w.held.append(w.a, e);
        }
    }

    /// The rules that stand over the project's folder: the user's, the repository's own, and
    /// those of the folders above it.
    fn above(w: *Walk, io: std.Io, r: Repo, home: []const u8) !void {
        const cwd = std.Io.Dir.cwd();
        for ([_][]const []const u8{ &.{ home, ".config/git/ignore" }, &.{ r.shared, "info/exclude" } }) |p|
            if (cwd.readFileAlloc(io, try std.fs.path.join(w.a, p), w.a, .limited(1 << 20))) |t| try w.rules.add(t, 0) else |_| {};
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, r.prefix, i, '/')) |e| : (i = e + 1)
            if (cwd.readFileAlloc(io, try std.fs.path.join(w.a, &.{ r.top, r.prefix[0..i], ".gitignore" }), w.a, .limited(1 << 20))) |t| try w.rules.add(t, i) else |_| {};
    }

    /// The time is over, or it is wanted no more.
    fn late(w: *Walk) bool {
        const stop = if (w.lim.stop) |s| s.load(.acquire) else false;
        if (stop or clock(.MONOTONIC) - w.t0 > w.lim.ms * std.time.ns_per_ms or Halt.now(w.lim.halt)) w.list.over = true;
        return w.list.over;
    }

    /// Everything in the folder `fd` (closed here), whose path is the first `len` bytes.
    /// `aside`: it is left out but for the files git holds.
    fn folder(w: *Walk, fd: i32, len: usize, aside: bool) !void {
        defer _ = linux.close(fd);
        if (w.late()) return;
        const rules = w.rules.list.items.len;
        defer w.rules.list.shrinkRetainingCapacity(rules);
        if (!aside) if (try small(w.a, fd, ".gitignore")) |t| try w.rules.add(t, len);
        var subs: std.ArrayList(struct { name: [:0]const u8, aside: bool }) = .empty;
        while (true) {
            const rc = linux.getdents64(fd, &w.buf, w.buf.len);
            if (linux.errno(rc) != .SUCCESS or rc == 0) break;
            var i: usize = 0;
            while (i < rc) {
                const d: *align(1) const linux.dirent64 = @ptrCast(&w.buf[i]);
                const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&d.name)), 0);
                i += d.reclen;
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or std.mem.eql(u8, name, ".git")) continue;
                if (len + name.len + 1 >= w.path.len) continue;
                if (d.type != linux.DT.DIR and d.type != linux.DT.REG and d.type != linux.DT.LNK and d.type != linux.DT.UNKNOWN and d.type != linux.DT.FIFO and d.type != linux.DT.SOCK and d.type != linux.DT.CHR and d.type != linux.DT.BLK) continue;
                @memcpy(w.path[len..][0..name.len], name);
                const full = w.path[0 .. len + name.len];
                var e = stat(fd, name) orelse {
                    if (linux.errno(linux.faccessat(fd, ".", linux.X_OK, 0)) == .SUCCESS) continue;
                    try w.list.shut.append(w.a, try w.a.dupe(u8, w.path[@min(w.top, len)..len]));
                    break;
                };
                if (w.list.all.items.len >= w.lim.files) {
                    w.list.over = true;
                    return;
                }
                if (w.list.all.items.len % 512 == 511 and w.late()) return; // (a folder can hold all of them)
                const git: ?*const Index.Entry = if (w.known.get(full)) |k| &w.held.items[k] else null;
                const dir = e.kind == .dir;
                if (git == null) {
                    const left = w.rules.out(full, name, dir);
                    const again_ = made(name, dir, left and w.git) or (dir and may(name) and marked(fd, name));
                    e.out = if (dir and again_) .build else if (aside or (left and (dir or e.size > w.lim.ignored))) .ignored else if (again_) .build else .no;
                }
                e.path = try w.a.dupe(u8, full[w.top..]);
                if (dir) {
                    const some = e.out != .no and w.holdsIn(len + name.len);
                    if (e.out == .no or some) try subs.append(w.a, .{ .name = try w.a.dupeSentinel(u8, name, 0), .aside = some });
                } else {
                    if (e.kind == .link) {
                        var b: [std.fs.max_path_bytes]u8 = undefined;
                        const n = linux.readlinkat(fd, name, &b, b.len);
                        if (linux.errno(n) != .SUCCESS) continue;
                        e.to = try w.a.dupe(u8, b[0..n]);
                    }
                    if (git) |g| if (g.mtime == e.mtime and g.ctime == e.ctime and g.size == @as(u32, @truncate(e.size)) and g.ino == @as(u32, @truncate(e.ino))) {
                        e.oid = g.oid;
                        e.racy = e.mtime >= w.index_at;
                    };
                }
                try w.list.all.append(w.a, e);
            }
        }
        for (subs.items) |s| {
            const rc = linux.openat(fd, s.name, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
            @memcpy(w.path[len..][0..s.name.len], s.name);
            w.path[len + s.name.len] = '/';
            if (linux.errno(rc) == .ACCES) try w.list.shut.append(w.a, try w.a.dupe(u8, w.path[w.top .. len + s.name.len + 1]));
            if (linux.errno(rc) != .SUCCESS) continue;
            try w.folder(@intCast(rc), len + s.name.len + 1, s.aside);
        }
    }

    /// Whether git holds a file in the folder `path[0..len]`.
    fn holdsIn(w: *Walk, len: usize) bool {
        w.path[len] = '/';
        const p = w.path[0 .. len + 1];
        const Ctx = struct {
            fn order(want: []const u8, e: Index.Entry) std.math.Order {
                return std.mem.order(u8, want, e.path);
            }
        };
        const i = std.sort.lowerBound(Index.Entry, w.held.items, @as([]const u8, p), Ctx.order);
        return i < w.held.items.len and std.mem.startsWith(u8, w.held.items[i].path, p);
    }
};

/// Whether a build makes it again; `left`: git ignores it.
fn made(name: []const u8, dir: bool, left: bool) bool {
    if (dir) return isBuild(name) or (left and may(name));
    for (build_ends) |b| if (std.mem.endsWith(u8, name, b)) return true;
    if (left) for (maybe_ends) |b| if (std.mem.endsWith(u8, name, b)) return true;
    return false;
}

pub fn isBuild(name: []const u8) bool {
    for (build_dirs) |b| if (std.mem.eql(u8, name, b)) return true;
    return false;
}

/// A name that says it only together with git or a mark.
pub fn may(name: []const u8) bool {
    for (maybe_dirs) |b| if (std.mem.eql(u8, name, b)) return true;
    return false;
}

/// Whether the folder `name` in `dir` has the mark of a build.
fn marked(dir: i32, name: []const u8) bool {
    var b: [300:0]u8 = undefined;
    for (marks) |m| {
        const p = std.fmt.bufPrintSentinel(&b, "{s}/{s}", .{ name, m }, 0) catch return false;
        if (linux.errno(linux.faccessat(dir, p, linux.F_OK, linux.AT.SYMLINK_NOFOLLOW)) == .SUCCESS) return true;
    }
    return false;
}

/// The same on every system.
pub fn hasMark(io: std.Io, dir: std.Io.Dir, name: []const u8) bool {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    for (marks) |m| if (dir.access(io, std.fmt.bufPrint(&b, "{s}/{s}", .{ name, m }) catch return false, .{ .follow_symlinks = false })) |_| return true else |_| {};
    return false;
}

/// Whether a build makes the folder `rel` of the project again: by its name, by git, by its mark.
pub fn again(a: Allocator, io: std.Io, root: []const u8, home: []const u8, rel: []const u8) !bool {
    const name = std.fs.path.basename(rel);
    if (isBuild(name)) return true;
    if (!may(name)) return false;
    if (hasMark(io, std.Io.Dir.cwd(), try std.fs.path.join(a, &.{ root, rel }))) return true;
    return ignores(a, io, root, home, rel) catch |e| if (e == error.OutOfMemory) e else false;
}

/// Whether git ignores the folder `rel` of the project at `root`, or one it is in.
fn ignores(a: Allocator, io: std.Io, root: []const u8, home: []const u8, rel: []const u8) !bool {
    const r = try Repo.find(a, io, root) orelse return false;
    if (r.prefix.len > 0) { // a repository over it that holds nothing of it (dotfiles in HOME) has no say here
        const s = std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ r.dir, "index" }), a, .limited(256 << 20)) catch return false;
        var it: Index.Index = .init(a, s, r.hash);
        while (try it.next()) |e| {
            if (std.mem.startsWith(u8, e.path, r.prefix)) break;
        } else return false;
    }
    var rules: Rules = .{ .a = a };
    const cwd = std.Io.Dir.cwd();
    for ([_][]const []const u8{ &.{ home, ".config/git/ignore" }, &.{ r.shared, "info/exclude" } }) |p|
        if (cwd.readFileAlloc(io, try std.fs.path.join(a, p), a, .limited(1 << 20))) |t| try rules.add(t, 0) else |_| {};
    const full = try std.mem.concat(a, u8, &.{ r.prefix, rel });
    var i: usize = 0;
    while (true) {
        if (cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ r.top, full[0..i], ".gitignore" }), a, .limited(1 << 20))) |t| try rules.add(t, i) else |_| {}
        const e = std.mem.indexOfScalarPos(u8, full, i, '/') orelse full.len;
        if (rules.out(full[0..e], full[i..e], true)) return true;
        if (e == full.len) return false;
        i = e + 1;
    }
}

/// What stands at `name` in a folder (or, for "", the open `dir` itself); null: nothing a file,
/// a folder or a link would be.
pub fn stat(dir: i32, name: [:0]const u8) ?Entry {
    return statWith(dir, name, linux.AT.SYMLINK_NOFOLLOW | linux.AT.EMPTY_PATH);
}

fn statWith(dir: i32, name: [*:0]const u8, flags: u32) ?Entry {
    var st: linux.Statx = undefined;
    const want: linux.STATX = .{ .TYPE = true, .MODE = true, .MTIME = true, .CTIME = true, .INO = true, .SIZE = true, .BTIME = true };
    if (linux.errno(linux.statx(dir, name, flags, want, &st)) != .SUCCESS) return null;
    return .{
        .path = "",
        .kind = switch (st.mode & linux.S.IFMT) {
            linux.S.IFREG => .file,
            linux.S.IFLNK => .link,
            linux.S.IFDIR => .dir,
            else => .other,
        },
        .mode = st.mode & 0o7777,
        .size = st.size,
        .ino = st.ino,
        .mtime = st.mtime.sec * ns + st.mtime.nsec,
        .ctime = st.ctime.sec * ns + st.ctime.nsec,
        .born = if (st.mask.BTIME) st.btime.sec * ns + st.btime.nsec else 0,
    };
}

/// What stands at `path` under `dir`, by no link on the way.
pub fn statIn(dir: i32, path: []const u8) ?Entry {
    if (comptime @import("builtin").os.tag == .macos) {
        var z: [std.fs.max_path_bytes:0]u8 = undefined;
        if (path.len >= z.len) return null;
        @memcpy(z[0..path.len], path);
        z[path.len] = 0;
        return statWith(dir, &z, linux.AT.SYMLINK_NOFOLLOW | linux.AT.NOFOLLOW_ANY);
    }
    const fd = openIn(dir, path, .{ .PATH = true, .NOFOLLOW = true, .CLOEXEC = true }) catch return null;
    defer _ = linux.close(fd);
    return stat(fd, "");
}

/// A file or folder under `dir`, by no link on the way.
pub fn openIn(dir: i32, path: []const u8, f: linux.O) !i32 {
    var z: [std.fs.max_path_bytes:0]u8 = undefined;
    if (path.len >= z.len) return error.NameTooLong;
    @memcpy(z[0..path.len], path);
    z[path.len] = 0;
    if (comptime @import("builtin").os.tag == .macos) {
        const m = linux.openIn(dir, &z, f);
        return if (linux.errno(m) == .SUCCESS) @intCast(m) else error.NotThere;
    }
    const How = extern struct { flags: u64, mode: u64 = 0, resolve: u64 };
    const how: How = .{ .flags = @as(u32, @bitCast(f)), .resolve = 0x08 | 0x04 | 0x02 }; // beneath, no links, no magic links
    const r = linux.syscall4(.openat2, @as(usize, @bitCast(@as(isize, dir))), @intFromPtr(&z), @intFromPtr(&how), @sizeOf(How));
    return if (linux.errno(r) == .SUCCESS) @intCast(r) else error.NotThere;
}

fn small(a: Allocator, dir: i32, name: [:0]const u8) !?[]const u8 {
    const rc = linux.openat(dir, name, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var out: std.ArrayList(u8) = .empty;
    while (out.items.len < 1 << 20) {
        try out.ensureUnusedCapacity(a, 4096);
        const s = out.unusedCapacitySlice();
        const n = linux.read(fd, s.ptr, s.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        out.items.len += n;
    }
    return out.items;
}

pub fn clock(id: linux.clockid_t) i64 {
    var t: linux.timespec = undefined;
    _ = linux.clock_gettime(id, &t);
    return @as(i64, t.sec) * ns + t.nsec;
}
