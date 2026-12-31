//! The project's own text search for `zn chat`, in process on every system: no command, no
//! sandbox, nothing to ask. It reads what git would show (ignore rules, no hidden or build
//! folders, no binary files), never leaves the folder, and gives the model few tokens.
//! pattern.zig matches; this walks, reads on several threads and writes the answer.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tool = @import("../tool.zig");
const beneath = @import("../files/beneath.zig");
const files = @import("../files/files.zig");
const letters = @import("../files/letters.zig");
const listing = @import("../undo/listing.zig");
const pattern = @import("pattern.zig");
const vm = @import("pattern_vm.zig");
const out = @import("search_out.zig");
const Rules = @import("../files/ignore.zig").Rules;
const Dir = std.Io.Dir;

pub const Stop = struct { f: *const fn (*anyopaque) bool, ctx: *anyopaque };

pub const Query = struct {
    pattern: []const u8 = "",
    path: []const u8 = "", // a folder or a file; "": the project
    glob: []const u8 = "", // "*.zig": names, or paths when it has a "/"
    stop: ?Stop = null,
    ms: u32 = 5000,
    threads: usize = 0, // 0: as many as fit
};

pub const Hit = struct { path: []const u8, line: u32, text: []const u8 };

pub const Report = struct {
    hits: []const Hit = &.{}, // the ones to show, by file
    total: usize = 0, // lines found, in the files read
    in_files: usize = 0, // files with a hit
    shown_files: usize = 0,
    searched: usize = 0, // files looked at
    big: usize = 0, // files left out for their size
    names: []const []const u8 = &.{}, // no pattern: the files by glob
    names_all: usize = 0,
    plain: bool = false, // the pattern did not parse
    folded: ?usize = null, // no hit: lines found with case ignored
    why: enum { done, user, time, enough } = .done,
    pat: []const u8 = "",
    narrow: bool = false, // a path or glob was given
    left: []const []const u8 = &.{}, // hidden files and folders and those of builds, not searched
};

const max_file = 2 << 20;
const max_files = 200_000;
const max_left = 8;
const show_all = 100;
const show_file = 30;
const stop_at = 2000;

/// One search. `a` keeps the report (an arena).
pub fn run(a: Allocator, io: std.Io, root: Dir, root_path: []const u8, q: Query) !Report {
    var r: Report = .{ .pat = q.pattern, .narrow = q.path.len > 0 or q.glob.len > 0 };
    const t0 = std.Io.Clock.awake.now(io).nanoseconds;
    const deadline = t0 + @as(i96, q.ms) * std.time.ns_per_ms;
    var w: Walk = .{ .a = a, .io = io, .glob = q.glob, .rules = .{ .a = a }, .deadline = deadline, .stop = q.stop };
    try w.start(root, root_path, q.path);
    r.left = w.left.items;
    if (q.pattern.len == 0) {
        try names(a, io, root, w.found.items, &r);
        return r;
    }
    const fold = !hasUpper(q.pattern);
    const m = try a.create(pattern.Matcher);
    m.* = try pattern.Matcher.init(a, q.pattern, fold);
    r.plain = m.plain;
    var s = try scan(a, io, root, w.found.items, m, q, deadline, stop_at);
    if (w.over and s.why == .done) s.why = w.why;
    r.why = s.why;
    r.total = s.total;
    r.in_files = s.in_files;
    r.searched = s.searched;
    r.big = s.big;
    r.hits = s.hits;
    r.shown_files = s.shown_files;
    if (s.total == 0 and !m.fold and s.why == .done) {
        const m2 = try a.create(pattern.Matcher);
        m2.* = try pattern.Matcher.init(a, q.pattern, true);
        const s2 = try scan(a, io, root, w.found.items, m2, q, deadline, 1000);
        if (s2.total > 0) r.folded = s2.total;
    }
    return r;
}

/// Smart case: a capital letter in the pattern (not after a "\") makes case count.
fn hasUpper(p: []const u8) bool {
    var i: usize = 0;
    while (i < p.len) : (i += 1) {
        if (p[i] == '\\') i += 1 else if (std.ascii.isUpper(p[i])) return true;
    }
    return false;
}

const Walk = struct {
    a: Allocator,
    io: std.Io,
    glob: []const u8,
    rules: Rules,
    deadline: i96,
    stop: ?Stop,
    found: std.ArrayList([]const u8) = .empty,
    over: bool = false,
    left: std.ArrayList([]const u8) = .empty,
    why: @FieldType(Report, "why") = .time,

    /// The folder or file `path` names, below the project's `root` (links may not lead out).
    fn start(w: *Walk, root: Dir, root_path: []const u8, path: []const u8) !void {
        var rel = std.mem.trim(u8, path, " \t\r\n");
        if (std.fs.path.isAbsolute(rel)) {
            const in = if (@import("builtin").os.tag == .windows) @import("../../app/terminal_chat/permissions/places_win.zig").within(rel, root_path) else std.mem.startsWith(u8, rel, root_path);
            if (!in) return error.BadPath;
            rel = std.mem.trimStart(u8, rel[root_path.len..], "/\\");
        }
        rel = std.mem.trimEnd(u8, rel, "/\\");
        if (std.mem.eql(u8, rel, ".")) rel = "";
        if (rel.len > 0) rel = try files.cleanPath(w.a, rel);
        var at: []const u8 = "."; // `rel` without the links in it
        if (rel.len > 0) {
            const real = root.realPathFileAlloc(w.io, rel, w.a) catch return error.FileNotFound;
            if (!std.mem.startsWith(u8, real, root_path) or (real.len > root_path.len and !std.fs.path.isSep(real[root_path.len]))) return error.BadPath;
            if (real.len > root_path.len) at = std.mem.trimStart(u8, real[root_path.len..], "/\\");
            const st = try root.statFile(w.io, rel, .{});
            if (st.kind == .file) {
                try w.found.append(w.a, rel);
                return;
            }
            try w.above(root, rel);
        } else try w.above(root, "");
        var d = try beneath.names(w.io, root, at);
        defer d.close(w.io);
        try w.dir(d, if (rel.len > 0) try std.mem.concat(w.a, u8, &.{ rel, "/" }) else "", 0);
    }

    /// The rules of the folders over the one searched.
    fn above(w: *Walk, root: Dir, rel: []const u8) !void {
        try w.ignore(root, "", 0);
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, rel, i, '/')) |e| : (i = e + 1) try w.ignore(root, rel[0 .. e + 1], e + 1);
    }

    fn ignore(w: *Walk, root: Dir, folder: []const u8, from: usize) !void {
        const p = try std.mem.concat(w.a, u8, &.{ folder, ".gitignore" });
        if (root.readFileAlloc(w.io, p, w.a, .limited(1 << 20))) |t| try w.rules.add(t, from) else |_| {}
    }

    fn late(w: *Walk) bool {
        if (std.Io.Clock.awake.now(w.io).nanoseconds > w.deadline) return true;
        if (w.stop) |s| if (s.f(s.ctx)) {
            w.why = .user;
            return true;
        };
        return false;
    }

    /// Not searched, though git does not ignore it: a search without a hit names these.
    fn leave(w: *Walk, rel: []const u8, name: []const u8, folder: bool) !void {
        const full = try std.mem.concat(w.a, u8, &.{ rel, name });
        if (w.left.items.len < max_left and !w.rules.out(full, name, folder)) try w.left.append(w.a, full);
    }

    /// `rel`: the folder's path, ending in "/".
    fn dir(w: *Walk, d: Dir, rel: []const u8, depth: usize) !void {
        if (w.found.items.len >= max_files or depth > 40 or w.late()) {
            w.over = true;
            return;
        }
        const mark = w.rules.list.items.len;
        defer w.rules.list.shrinkRetainingCapacity(mark);
        if (d.readFileAlloc(w.io, ".gitignore", w.a, .limited(1 << 20))) |t| try w.rules.add(t, rel.len) else |_| {}
        const Entry = struct { name: []const u8, dir: bool };
        var all: std.ArrayList(Entry) = .empty;
        var it = d.iterate();
        while (try it.next(w.io)) |x| {
            if (x.name.len == 0) continue;
            if (x.name[0] == '.') { // hidden
                if (!std.mem.eql(u8, x.name, ".git") and !std.mem.eql(u8, x.name, ".gitignore")) try w.leave(rel, x.name, x.kind == .directory);
                continue;
            }
            var kind = x.kind;
            if (kind == .unknown) kind = (d.statFile(w.io, x.name, .{ .follow_symlinks = false }) catch continue).kind;
            if (kind != .directory and kind != .file) continue; // a link may lead anywhere
            try all.append(w.a, .{ .name = try w.a.dupe(u8, x.name), .dir = kind == .directory });
        }
        std.mem.sort(Entry, all.items, {}, struct {
            fn lt(_: void, x: Entry, y: Entry) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);
        for (all.items) |e| {
            const full = try std.mem.concat(w.a, u8, &.{ rel, e.name });
            if (w.rules.out(full, e.name, e.dir)) continue;
            if (!e.dir) {
                if (w.fits(full, e.name)) try w.found.append(w.a, full);
                continue;
            }
            if (listing.isBuild(e.name) or (listing.may(e.name) and listing.hasMark(w.io, d, e.name))) {
                try w.leave(rel, e.name, true);
                continue;
            }
            var sub = d.openDir(w.io, e.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
            defer sub.close(w.io);
            try w.dir(sub, try std.mem.concat(w.a, u8, &.{ full, "/" }), depth + 1);
            if (w.over) return;
        }
    }

    fn fits(w: *const Walk, path: []const u8, name: []const u8) bool {
        if (w.glob.len == 0) return true;
        const s = if (std.mem.indexOfScalar(u8, w.glob, '/') != null) path else name;
        if (globs(w.glob, s)) return true;
        if (letters.plain(w.glob) or letters.plain(s)) return false;
        var b: [2][2048]u8 = undefined;
        return globs(letters.apart(&b[0], w.glob) orelse return false, letters.apart(&b[1], s) orelse return false);
    }
};

/// A shell pattern, with {a,b} for either.
pub fn globs(g: []const u8, s: []const u8) bool {
    if (std.mem.indexOfScalar(u8, g, '{')) |o| if (std.mem.indexOfScalarPos(u8, g, o, '}')) |c| {
        var it = std.mem.splitScalar(u8, g[o + 1 .. c], ',');
        var b: [512]u8 = undefined;
        while (it.next()) |alt| {
            const n = std.fmt.bufPrint(&b, "{s}{s}{s}", .{ g[0..o], alt, g[c + 1 ..] }) catch return false;
            if (globs(n, s)) return true;
        }
        return false;
    };
    return @import("../files/ignore.zig").match(g, s);
}

/// With no pattern: the files that fit, the newest first.
fn names(a: Allocator, io: std.Io, root: Dir, found: []const []const u8, r: *Report) !void {
    const Item = struct { path: []const u8, t: i96 };
    var l: std.ArrayList(Item) = .empty;
    for (found[0..@min(found.len, 5000)]) |p| {
        const st = root.statFile(io, p, .{ .follow_symlinks = false }) catch continue;
        try l.append(a, .{ .path = p, .t = st.mtime.nanoseconds });
    }
    std.mem.sort(Item, l.items, {}, struct {
        fn lt(_: void, x: Item, y: Item) bool {
            return if (x.t != y.t) x.t > y.t else std.mem.lessThan(u8, x.path, y.path);
        }
    }.lt);
    const top = try a.alloc([]const u8, @min(l.items.len, show_all));
    for (top, l.items) |*o, x| o.* = x.path;
    r.names = top;
    r.names_all = found.len;
}

const Slot = struct { count: u32 = 0, hits: []const Hit = &.{} };

const Stats = struct { total: usize = 0, in_files: usize = 0, searched: usize = 0, big: usize = 0, shown_files: usize = 0, hits: []const Hit = &.{}, why: @FieldType(Report, "why") = .done };

const Job = struct {
    io: std.Io,
    dir: Dir,
    m: *const pattern.Matcher,
    list: []const []const u8,
    slots: []Slot,
    deadline: i96,
    stop: ?Stop,
    cap: usize,
    next: std.atomic.Value(usize) = .init(0),
    halt: std.atomic.Value(bool) = .init(false),
    why: std.atomic.Value(u8) = .init(0),
    total: std.atomic.Value(usize) = .init(0),
    big: std.atomic.Value(usize) = .init(0),
    read: std.atomic.Value(usize) = .init(0),

    fn stopFor(j: *Job, why: u8) void {
        _ = j.why.cmpxchgStrong(0, why, .acq_rel, .acquire);
        j.halt.store(true, .release);
    }

    fn work(j: *Job, main: bool, arena: *std.heap.ArenaAllocator) void {
        var v = j.m.scratch(arena.allocator()) catch return j.stopFor(3);
        var buf: []u8 = &.{};
        defer std.heap.page_allocator.free(buf);
        while (!j.halt.load(.acquire)) {
            const k = j.next.fetchAdd(1, .monotonic);
            if (k >= j.list.len) break;
            if (main) if (j.stop) |s| if (s.f(s.ctx)) return j.stopFor(1);
            if (k % 8 == 0 and std.Io.Clock.awake.now(j.io).nanoseconds > j.deadline) return j.stopFor(2);
            j.one(k, &v, &buf, arena) catch {};
        }
    }

    fn one(j: *Job, k: usize, v: *?vm.Vm, buf: *[]u8, arena: *std.heap.ArenaAllocator) !void {
        const f = try beneath.openRead(j.io, j.dir, j.list[k]);
        defer f.close(j.io);
        const size = (try f.stat(j.io)).size;
        if (size > max_file) {
            _ = j.big.fetchAdd(1, .monotonic);
            return;
        }
        if (buf.len < size) {
            std.heap.page_allocator.free(buf.*);
            buf.* = &.{};
            buf.* = try std.heap.page_allocator.alloc(u8, @max(size, 64 << 10));
        }
        var rb: [4096]u8 = undefined;
        var rd = f.reader(j.io, &rb);
        const n = try rd.interface.readSliceShort(buf.*[0..size]);
        const text = buf.*[0..n];
        _ = j.read.fetchAdd(1, .monotonic);
        if (std.mem.indexOfScalar(u8, text[0..@min(n, 8192)], 0) != null) return;
        const a = arena.allocator();
        var hits: std.ArrayList(Hit) = .empty;
        var count: u32 = 0;
        var pos: usize = 0;
        var line: u32 = 1;
        var upto: usize = 0;
        while (pos < n) {
            const ln = j.m.next(v, text, pos) orelse break;
            line += @intCast(std.mem.countScalar(u8, text[upto..ln.start], '\n'));
            upto = ln.start;
            count += 1;
            if (hits.items.len < show_file) try hits.append(a, .{ .path = "", .line = line, .text = try out.snippet(a, text[ln.start..ln.end], ln.at) });
            pos = ln.end + 1;
            if (j.total.fetchAdd(1, .monotonic) + 1 >= j.cap) {
                j.stopFor(4);
                break;
            }
        }
        j.slots[k] = .{ .count = count, .hits = hits.items };
    }
};

/// Read the files on as many threads as pay off; the hits come back in the files' order.
fn scan(a: Allocator, io: std.Io, root: Dir, list: []const []const u8, m: *const pattern.Matcher, q: Query, deadline: i96, cap: usize) !Stats {
    var j: Job = .{ .io = io, .dir = root, .m = m, .list = list, .slots = try a.alloc(Slot, list.len), .deadline = deadline, .stop = q.stop, .cap = cap };
    @memset(j.slots, .{});
    const cpus = std.Thread.getCpuCount() catch 1;
    const want = if (q.threads > 0) q.threads else @min(cpus, 8, @max(1, list.len / 24));
    var ts: [8]std.Thread = undefined;
    var arenas: [8]std.heap.ArenaAllocator = @splat(std.heap.ArenaAllocator.init(std.heap.page_allocator));
    defer for (&arenas) |*x| x.deinit();
    var n: usize = 0;
    while (n + 1 < want) : (n += 1) ts[n] = std.Thread.spawn(.{}, Job.work, .{ &j, false, &arenas[n + 1] }) catch break;
    j.work(true, &arenas[0]);
    for (ts[0..n]) |t| t.join();
    var s: Stats = .{ .big = j.big.load(.monotonic), .searched = j.read.load(.monotonic) };
    s.why = switch (j.why.load(.acquire)) {
        1 => .user,
        2 => .time,
        4 => .enough,
        else => .done,
    };
    var shown: std.ArrayList(Hit) = .empty;
    for (j.slots, list) |sl, path| {
        if (sl.count == 0) continue;
        s.total += sl.count;
        s.in_files += 1;
        if (shown.items.len >= show_all) continue;
        s.shown_files += 1;
        for (sl.hits) |h| {
            if (shown.items.len >= show_all) break;
            try shown.append(a, .{ .path = path, .line = h.line, .text = try a.dupe(u8, h.text) });
        }
    }
    s.hits = shown.items;
    return s;
}

test {
    _ = letters;
    _ = @import("pattern_test.zig");
    _ = @import("search_test.zig");
}
