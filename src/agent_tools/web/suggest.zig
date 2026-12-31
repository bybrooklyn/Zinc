//! "Did you mean ...?" for a path that is not there: the files and folders in the project
//! whose last name is the one given, so the model's next call is not a guess. The walk is
//! search's (search.zig): hidden, ignored and build folders are left out, no link is
//! followed, and it stops after a few thousand entries or about 50 ms.
const std = @import("std");
const Allocator = std.mem.Allocator;
const files = @import("../files/files.zig");
const listing = @import("../undo/listing.zig");
const Rules = @import("../files/ignore.zig").Rules;
const Dir = std.Io.Dir;

pub var max_entries: usize = 5000; // a test can lower it (project.zig read_bytes)
const max_ms = 50;
const max_depth = 40; // as search

const Cand = struct { path: []const u8, tier: u8 };

/// " Did you mean: a, b?" for `wanted` in the project at `root_path` (opened as `root`),
/// or "" when nothing fits, or the path is not in the project. At most three, the best
/// first, then the shortest.
pub fn suffix(a: Allocator, in_io: std.Io, root: Dir, root_path: []const u8, wanted: []const u8) ![]const u8 {
    const want = (try normalize(a, root_path, wanted)) orelse return "";
    const base = if (std.mem.lastIndexOfScalar(u8, want, '/')) |i| want[i + 1 ..] else want;
    var w: Walk = .{
        .a = a,
        .io = in_io,
        .rules = .{ .a = a },
        .deadline = std.Io.Clock.awake.now(in_io).nanoseconds + @as(i96, max_ms) * std.time.ns_per_ms,
        .want = want,
        .base = base,
    };
    // the caller's handle may not allow listing (BADF): one of its own
    var listable = root.openDir(in_io, ".", .{ .iterate = true }) catch return "";
    defer listable.close(in_io);
    try w.dir(listable, "", 0);
    if (w.found.items.len == 0) return "";
    std.mem.sort(Cand, w.found.items, {}, struct {
        fn lt(_: void, x: Cand, y: Cand) bool {
            return if (x.tier != y.tier) x.tier < y.tier else if (x.path.len != y.path.len) x.path.len < y.path.len else std.mem.lessThan(u8, x.path, y.path);
        }
    }.lt);
    const top = w.found.items[0..@min(3, w.found.items.len)];
    var names: std.ArrayList([]const u8) = .empty;
    for (top) |c| try names.append(a, c.path);
    return std.fmt.allocPrint(a, " Did you mean: {s}?", .{try std.mem.join(a, ", ", names.items)});
}

/// `wanted` as a path in the project, or null: outside it, or no last name to look for.
fn normalize(a: Allocator, root_path: []const u8, wanted: []const u8) !?[]const u8 {
    var rel = std.mem.trim(u8, wanted, " \t\r\n");
    if (std.fs.path.isAbsolute(rel)) {
        const inside = if (@import("builtin").os.tag == .windows)
            @import("../../app/terminal_chat/permissions/places_win.zig").within(rel, root_path)
        else
            root_path.len > 0 and std.mem.startsWith(u8, rel, root_path) and (rel.len == root_path.len or std.fs.path.isSep(rel[root_path.len]));
        if (!inside or rel.len <= root_path.len) return null;
        rel = std.mem.trimStart(u8, rel[root_path.len..], "/\\");
    }
    rel = std.mem.trimEnd(u8, rel, "/\\");
    if (rel.len == 0 or std.mem.eql(u8, rel, ".")) return null;
    return files.cleanPath(a, rel) catch |e| if (e == error.OutOfMemory) return e else return null;
}

/// How well `full` (its last part `name`) fits what was wanted: the same path but for its
/// leading folders first, then the same last name, then the two ignoring case.
fn tier(want: []const u8, base: []const u8, full: []const u8, name: []const u8) ?u8 {
    if (isSuffix(want, full, false) or isSuffix(full, want, false)) return 0;
    if (std.mem.eql(u8, base, name)) return 1;
    if (isSuffix(want, full, true) or isSuffix(full, want, true)) return 2;
    if (std.ascii.eqlIgnoreCase(base, name)) return 3;
    return null;
}

/// `short` stands at the end of `long`, on a "/" boundary (or stands for all of it).
fn isSuffix(long: []const u8, short: []const u8, fold: bool) bool {
    if (short.len > long.len) return false;
    const at = long.len - short.len;
    if (at > 0 and long[at - 1] != '/') return false;
    return if (fold) std.ascii.eqlIgnoreCase(long[at..], short) else std.mem.eql(u8, long[at..], short);
}

const Walk = struct {
    a: Allocator,
    io: std.Io,
    rules: Rules,
    deadline: i96,
    want: []const u8,
    base: []const u8,
    found: std.ArrayList(Cand) = .empty,
    seen: usize = 0,
    over: bool = false,

    fn late(w: *Walk) bool {
        if (std.Io.Clock.awake.now(w.io).nanoseconds > w.deadline) {
            w.over = true;
            return true;
        }
        return false;
    }

    /// `rel`: the folder's path, ending in "/".
    fn dir(w: *Walk, d: Dir, rel: []const u8, depth: usize) !void {
        if (w.over or depth > max_depth or w.late()) return;
        const mark = w.rules.list.items.len;
        defer w.rules.list.shrinkRetainingCapacity(mark);
        if (d.readFileAlloc(w.io, ".gitignore", w.a, .limited(1 << 20))) |t| try w.rules.add(t, rel.len) else |_| {}
        const Entry = struct { name: []const u8, dir: bool };
        var all: std.ArrayList(Entry) = .empty;
        var it = d.iterate();
        while (try it.next(w.io)) |x| {
            if (x.name.len == 0 or x.name[0] == '.') continue; // hidden, as search
            var kind = x.kind;
            if (kind == .unknown) kind = (d.statFile(w.io, x.name, .{ .follow_symlinks = false }) catch continue).kind;
            if (kind != .directory and kind != .file) continue; // a link is not followed
            w.seen += 1;
            if (w.seen > max_entries or (w.seen % 256 == 0 and w.late())) {
                w.over = true;
                return;
            }
            try all.append(w.a, .{ .name = try w.a.dupe(u8, x.name), .dir = kind == .directory });
        }
        std.mem.sort(Entry, all.items, {}, struct {
            fn lt(_: void, x: Entry, y: Entry) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);
        for (all.items) |e| {
            if (w.over) return;
            const full = try std.mem.concat(w.a, u8, &.{ rel, e.name });
            if (w.rules.out(full, e.name, e.dir)) continue;
            if (e.dir and (listing.isBuild(e.name) or (listing.may(e.name) and listing.hasMark(w.io, d, e.name)))) continue;
            if (tier(w.want, w.base, full, e.name)) |t| try w.found.append(w.a, .{ .path = full, .tier = t });
            if (!e.dir) continue;
            var sub = d.openDir(w.io, e.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
            defer sub.close(w.io);
            try w.dir(sub, try std.mem.concat(w.a, u8, &.{ full, "/" }), depth + 1);
        }
    }
};

test {
    _ = files;
    _ = listing;
}

const testing = std.testing;
const io = testing.io;

/// A small project; `root` is its folder, opened.
const Fx = struct {
    tmp: testing.TmpDir,
    ar: std.heap.ArenaAllocator,
    root: []const u8,
    dir: Dir,

    fn init() !Fx {
        var f: Fx = .{ .tmp = testing.tmpDir(.{}), .ar = .init(testing.allocator), .root = undefined, .dir = undefined };
        const a = f.ar.allocator();
        try f.tmp.dir.createDirPath(io, "w/src/widgets");
        try f.tmp.dir.createDirPath(io, "w/lib");
        try f.tmp.dir.createDirPath(io, "w/a/b");
        try f.tmp.dir.createDirPath(io, "w/ignored");
        try f.tmp.dir.createDirPath(io, "w/node_modules");
        try f.tmp.dir.createDirPath(io, "w/.hidden");
        try f.tmp.dir.createDirPath(io, "w/target");
        const w = try f.tmp.dir.openDir(io, "w", .{ .iterate = true });
        f.dir = w;
        for ([_][]const u8{ "main.zig", "src/main.zig", "src/Util.zig", "lib/main.zig", "a/b/main.zig", "ignored/main.zig", "node_modules/main.zig", ".hidden/main.zig", "target/main.zig", "x.log", ".gitignore", "target/CACHEDIR.TAG" }) |p| {
            const data: []const u8 = if (std.mem.eql(u8, p, ".gitignore")) "ignored/\n*.log\n" else "x\n";
            try w.writeFile(io, .{ .sub_path = p, .data = data });
        }
        if (@import("builtin").os.tag != .windows) {
            try w.symLink(io, "src/main.zig", "linkmain.zig", .{});
            try w.symLink(io, "src", "linkdir", .{});
        }
        f.root = try w.realPathFileAlloc(io, ".", a);
        return f;
    }

    fn deinit(f: *Fx) void {
        f.dir.close(io);
        f.ar.deinit();
        f.tmp.cleanup();
    }

    fn hint(f: *Fx, wanted: []const u8) ![]const u8 {
        return suffix(f.ar.allocator(), io, f.dir, f.root, wanted);
    }
};

test "suggest: the same last name elsewhere, the shortest first, at most three" {
    var f = try Fx.init();
    defer f.deinit();
    // the wanted folder stands before "src": with it and without it fits best
    try testing.expectEqualStrings(" Did you mean: main.zig, src/main.zig, a/b/main.zig?", try f.hint("wrong/src/main.zig"));
    // in ignored, hidden and build folders stands no candidate a search would read
    try testing.expectEqualStrings(" Did you mean: main.zig, a/b/main.zig, lib/main.zig?", try f.hint("x/main.zig"));
    try testing.expectEqualStrings("", try f.hint("x.log")); // ignored by *.log
    try testing.expectEqualStrings("", try f.hint("linkmain.zig")); // a link: not followed, not named
    // a folder is named too
    try testing.expectEqualStrings(" Did you mean: src/widgets?", try f.hint("widgets"));
    // nothing fits, and a path out of the project gets none
    try testing.expectEqualStrings("", try f.hint("nope.zzz"));
    try testing.expectEqualStrings("", try f.hint("../main.zig"));
    const a = f.ar.allocator();
    try testing.expectEqualStrings("", try f.hint(try std.fmt.allocPrint(a, "{s}2/main.zig", .{f.root})));
    try testing.expectEqualStrings(" Did you mean: main.zig, a/b/main.zig, lib/main.zig?", try f.hint(try std.fmt.allocPrint(a, "{s}/wrong/main.zig", .{f.root})));
}

test "suggest: the same name in another case" {
    var f = try Fx.init();
    defer f.deinit();
    try testing.expectEqualStrings(" Did you mean: src/Util.zig?", try f.hint("src/util.zig"));
    try testing.expectEqualStrings(" Did you mean: src/Util.zig?", try f.hint("UTIL.ZIG"));
}

test "suggest: the walk stops after a few thousand entries" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.createDirPath(io, "w/z");
    const w = try tmp.dir.openDir(io, "w", .{ .iterate = true });
    defer w.close(io);
    for ([_][]const u8{ "a.txt", "b.txt", "c.txt" }) |n| try w.writeFile(io, .{ .sub_path = n, .data = "x" });
    try w.writeFile(io, .{ .sub_path = "z/target.txt", .data = "x" });
    const root = try w.realPathFileAlloc(io, ".", a);
    const saved = max_entries;
    max_entries = 3; // the fourth entry of the folder ends the walk, before z/
    defer max_entries = saved;
    try testing.expectEqualStrings("", try suffix(a, io, w, root, "target.txt"));
}
