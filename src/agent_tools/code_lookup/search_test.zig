//! The search over a small project: what it reads, what it leaves out, what it says.
const std = @import("std");
const builtin = @import("builtin");
const search = @import("search.zig");
const out = @import("search_out.zig");
const testing = std.testing;
const io = testing.io;

const Fx = struct {
    tmp: std.testing.TmpDir,
    ar: std.heap.ArenaAllocator,
    root: []const u8,
    dir: std.Io.Dir,

    fn init() !Fx {
        var f: Fx = .{ .tmp = std.testing.tmpDir(.{}), .ar = .init(testing.allocator), .root = undefined, .dir = undefined };
        const a = f.ar.allocator();
        const d = f.tmp.dir;
        try d.createDirPath(io, "w/sub");
        try d.createDirPath(io, "w/.hidden");
        try d.createDirPath(io, "w/node_modules");
        try d.createDirPath(io, "w/other");
        f.dir = try d.openDir(io, "w", .{ .iterate = true });
        const w = f.dir;
        try w.writeFile(io, .{ .sub_path = "a.zig", .data = "const x = 1;\nfn main() void {}\n// Main again\n" });
        try w.writeFile(io, .{ .sub_path = "sub/c.zig", .data = "pub fn main2() void {}\r\nno\n" });
        try w.writeFile(io, .{ .sub_path = "b.txt", .data = "main in text\n" });
        try w.writeFile(io, .{ .sub_path = ".hidden/h.zig", .data = "main hidden\n" });
        try w.writeFile(io, .{ .sub_path = "node_modules/n.js", .data = "main node\n" });
        try w.writeFile(io, .{ .sub_path = "x.log", .data = "main log\n" });
        try w.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.log\nother/\n" });
        try w.writeFile(io, .{ .sub_path = "other/o.zig", .data = "main other\n" });
        try w.writeFile(io, .{ .sub_path = "bin.dat", .data = "main\x00binary\n" });
        try w.writeFile(io, .{ .sub_path = "long.txt", .data = try std.mem.concat(a, u8, &.{ &@as([300]u8, @splat('z')), "needle", &@as([300]u8, @splat('y')), "\n" }) });
        try d.writeFile(io, .{ .sub_path = "secret.txt", .data = "main secret\n" });
        if (builtin.os.tag != .windows) {
            try w.symLink(io, "../secret.txt", "link.txt", .{});
            try w.symLink(io, "b.txt", "inner.txt", .{});
            try w.symLink(io, "..", "up", .{});
        }
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        f.root = try a.dupe(u8, buf[0..try w.realPath(io, &buf)]);
        return f;
    }

    fn deinit(f: *Fx) void {
        f.dir.close(io);
        f.ar.deinit();
        f.tmp.cleanup();
    }

    fn go(f: *Fx, q: search.Query) !search.Report {
        return search.run(f.ar.allocator(), io, f.dir, f.root, q);
    }
};

fn paths(a: std.mem.Allocator, r: search.Report) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    var last: []const u8 = "";
    for (r.hits) |h| {
        if (!std.mem.eql(u8, last, h.path)) try b.print(a, "{s} ", .{h.path});
        last = h.path;
    }
    return std.mem.trim(u8, b.items, " ");
}

test "search: ignored, hidden, build, binary files and links out are left alone" {
    var f = try Fx.init();
    defer f.deinit();
    const a = f.ar.allocator();
    const r = try f.go(.{ .pattern = "main" });
    try testing.expectEqualStrings(if (builtin.os.tag == .windows) "a.zig b.txt sub/c.zig" else "a.zig b.txt sub/c.zig", try paths(a, r));
    try testing.expectEqual(@as(usize, 4), r.total); // fn main, // Main again, main2, main in text
    try testing.expectEqual(@as(u32, 2), r.hits[0].line);
    try testing.expectEqualStrings("fn main() void {}", r.hits[0].text);
    const t = try out.text(a, r);
    try testing.expect(std.mem.startsWith(u8, t, "a.zig\n2: fn main() void {}\n3: // Main again\nb.txt\n1: main in text\nsub/c.zig\n1: pub fn main2() void {}\n"));
    try testing.expectEqualStrings("Searched \"main\": 4 hits in 3 files", try out.summary(a, r));
}

test "search: smart case, and the hint when case would have found it" {
    var f = try Fx.init();
    defer f.deinit();
    const a = f.ar.allocator();
    const r = try f.go(.{ .pattern = "MAIN" });
    try testing.expectEqual(@as(usize, 0), r.total);
    try testing.expectEqual(@as(?usize, 4), r.folded);
    try testing.expect(std.mem.indexOf(u8, try out.text(a, r), "With case ignored: 4 hits") != null);
    const c = try f.go(.{ .pattern = "Main" });
    try testing.expectEqual(@as(usize, 1), c.total);
}

test "search: path and glob narrow it, a file by name is searched even when ignored" {
    var f = try Fx.init();
    defer f.deinit();
    const a = f.ar.allocator();
    try testing.expectEqualStrings("sub/c.zig", try paths(a, try f.go(.{ .pattern = "main", .path = "sub" })));
    try testing.expectEqualStrings("a.zig sub/c.zig", try paths(a, try f.go(.{ .pattern = "main", .glob = "*.zig" })));
    try testing.expectEqualStrings("sub/c.zig", try paths(a, try f.go(.{ .pattern = "main", .glob = "sub/*.{zig,txt}" })));
    try testing.expectEqualStrings("x.log", try paths(a, try f.go(.{ .pattern = "main", .path = "x.log" })));
    try testing.expectEqualStrings("sub/c.zig", try paths(a, try f.go(.{ .pattern = "main", .path = try std.fmt.allocPrint(a, "{s}/sub", .{f.root}) })));
    try testing.expectError(error.BadPath, f.go(.{ .pattern = "main", .path = "../w" }));
    if (builtin.os.tag != .windows) try testing.expectError(error.BadPath, f.go(.{ .pattern = "main", .path = "up" }));
    try testing.expectError(error.FileNotFound, f.go(.{ .pattern = "main", .path = "nope" }));
    const none = try f.go(.{ .pattern = "main", .glob = "*.rs" });
    try testing.expect(std.mem.indexOf(u8, try out.text(a, none), "No files to search") != null);
}

test "search: long lines are cut around the match, control bytes become spaces" {
    var f = try Fx.init();
    defer f.deinit();
    const a = f.ar.allocator();
    const r = try f.go(.{ .pattern = "needle", .glob = "long.txt" });
    try testing.expectEqual(@as(usize, 1), r.total);
    const t = r.hits[0].text;
    try testing.expect(t.len < 210 and std.mem.startsWith(u8, t, "...zzz") and std.mem.endsWith(u8, t, "yyy..."));
    try testing.expect(std.mem.indexOf(u8, t, "needle") != null);
    try testing.expectEqualStrings("a b", try out.snippet(a, "  a\x1bb\r", 0));
}

test "search: only a glob lists the files, the newest first" {
    var f = try Fx.init();
    defer f.deinit();
    const a = f.ar.allocator();
    const r = try f.go(.{ .glob = "*.zig" });
    try testing.expectEqual(@as(usize, 2), r.names.len);
    const t = try out.text(a, r);
    try testing.expect(std.mem.endsWith(u8, t, "(newest first)\n"));
    try testing.expectEqualStrings("Listed 2 files", try out.summary(a, r));
}

test "search: a glob finds a name whose marks stand on their own, as macOS writes them, and the other way round" {
    var f = try Fx.init();
    defer f.deinit();
    try f.dir.createDirPath(io, "Mu\u{308}sli");
    try f.dir.writeFile(io, .{ .sub_path = "Mu\u{308}sli/cafe\u{301}.md", .data = "x\n" });
    try f.dir.writeFile(io, .{ .sub_path = "straße é.md", .data = "x\n" });
    for ([_][]const u8{ "café*", "Müsli/*", "caf*.md", "*e\u{301}.md" }, [_]usize{ 1, 1, 1, 2 }) |g, n| {
        errdefer std.debug.print("{s}\n", .{g});
        try testing.expectEqual(n, (try f.go(.{ .glob = g })).names.len);
    }
}

test "search: a pattern that does not parse is searched as text and says so; the user can stop it" {
    var f = try Fx.init();
    defer f.deinit();
    const a = f.ar.allocator();
    const r = try f.go(.{ .pattern = "main2(" });
    try testing.expect(r.plain and r.total == 1);
    try testing.expect(std.mem.startsWith(u8, try out.text(a, r), "Not a valid pattern: searched as plain text.\n"));
    const T = struct {
        fn yes(_: *anyopaque) bool {
            return true;
        }
    };
    var x: u8 = 0;
    const s = try f.go(.{ .pattern = "main", .stop = .{ .f = T.yes, .ctx = &x } });
    try testing.expect(s.why == .user and s.total == 0);
}

test "search: more hits than are shown say how many" {
    var f = try Fx.init();
    defer f.deinit();
    const a = f.ar.allocator();
    var big: std.ArrayList(u8) = .empty;
    for (0..250) |i| try big.print(a, "line {d} hit\n", .{i});
    try f.dir.writeFile(io, .{ .sub_path = "many.txt", .data = big.items });
    const r = try f.go(.{ .pattern = "hit" });
    try testing.expectEqual(@as(usize, 250), r.total);
    try testing.expectEqual(@as(usize, 30), r.hits.len);
    try testing.expect(std.mem.indexOf(u8, try out.text(a, r), "[220 more hits") != null);
}

// ZN_SEARCH_BENCH=/some/folder: times of a few searches, for the notes (not a test otherwise).
test "search: bench" {
    const root = std.c.getenv("ZN_SEARCH_BENCH") orelse return error.SkipZigTest;
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const path = std.mem.span(root);
    var d = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer d.close(io);
    const real = try d.realPathFileAlloc(io, ".", a);
    const qs = [_]search.Query{
        .{ .pattern = "fn main" },
        .{ .pattern = "fn \\w+\\(.*\\) void" },
        .{ .pattern = "u[0-9]+_t\\b" },
        .{ .pattern = "(foo|bar)baz" },
        .{ .pattern = "Zinc" },
        .{ .pattern = "qzxjv" },
        .{ .pattern = "fn main", .threads = 1 },
        .{ .glob = "*.zig" },
    };
    for (qs) |q| {
        var best: i96 = std.math.maxInt(i96);
        var r: search.Report = undefined;
        for (0..5) |_| {
            const t0 = std.Io.Clock.awake.now(io).nanoseconds;
            r = try search.run(a, io, d, real, q);
            best = @min(best, std.Io.Clock.awake.now(io).nanoseconds - t0);
        }
        std.debug.print("bench {s} {s} threads={d}: {d:.1} ms, {d} hits, {d} files read\n", .{ q.pattern, q.glob, q.threads, @as(f64, @floatFromInt(best)) / 1e6, r.total, r.searched });
    }
}

test "search: without a hit it names what it left out; a tracked build folder is searched" {
    var f = try Fx.init();
    defer f.deinit();
    const a = f.ar.allocator();
    for ([_][]const u8{ ".github/workflows", "build", "target", ".cache" }) |d| try f.dir.createDirPath(io, d);
    for ([_][2][]const u8{ .{ ".github/workflows/ci.yml", "node-version: 18\n" }, .{ "build/make.sh", "make it\n" }, .{ "target/CACHEDIR.TAG", "x" }, .{ "target/t", "made it\n" }, .{ ".gitignore", "*.log\nother/\n.cache\n" } }) |x| try f.dir.writeFile(io, .{ .sub_path = x[0], .data = x[1] });
    try testing.expectEqualStrings("build/make.sh", try paths(a, try f.go(.{ .pattern = "ma[dk]e it" })));
    const none = try out.text(a, try f.go(.{ .pattern = "node-version" }));
    for ([_][]const u8{ "No match", "hidden and build files are not searched: ", ".github", ".hidden", "node_modules", "target", "Name one in path" }) |s| try testing.expect(std.mem.indexOf(u8, none, s) != null);
    for ([_][]const u8{ ".cache", ".gitignore" }) |s| try testing.expect(std.mem.indexOf(u8, none, s) == null);
    try testing.expect(std.mem.indexOf(u8, try out.text(a, try f.go(.{ .glob = "*.yml" })), ".github") != null);
    try testing.expectEqualStrings(".github/workflows/ci.yml", try paths(a, try f.go(.{ .pattern = "node-version", .path = ".github" })));
    try testing.expect(std.mem.indexOf(u8, try out.text(a, try f.go(.{ .pattern = "main" })), "not searched") == null); // it costs tokens
}
