//! The file tools and undo while a command in the background swaps a name in the project for a link
//! that leads out of it, over and over. None may read, change or list what lies there.
const std = @import("std");
const Project = @import("project.zig").Project;
const watch = @import("undo_watch.zig");
const shell = @import("shell.zig");
const testing = std.testing;
const io = testing.io;
const linux = std.os.linux;

const Swap = struct {
    a: [:0]const u8,
    b: [:0]const u8,
    stop: std.atomic.Value(bool) = .init(false),
    t: std.Thread = undefined,

    fn go(s: *Swap) void {
        while (!s.stop.load(.acquire)) _ = linux.renameat2(linux.AT.FDCWD, s.a, linux.AT.FDCWD, s.b, .{ .EXCHANGE = true });
    }
    fn start(s: *Swap) !void {
        s.t = try std.Thread.spawn(.{}, go, .{s});
    }
    fn end(s: *Swap) void {
        s.stop.store(true, .release);
        s.t.join();
    }
};

const Box = struct {
    tmp: std.testing.TmpDir,
    ar: std.heap.ArenaAllocator,
    p: Project,
    top: []const u8,

    fn init(b: *Box) !void {
        b.* = .{ .tmp = testing.tmpDir(.{}), .ar = .init(testing.allocator), .p = undefined, .top = undefined };
        for ([_][]const u8{ "p/lib", "private" }) |d| try b.tmp.dir.createDirPath(io, d);
        for ([_][2][]const u8{ .{ "private/key", "SECRET\n" }, .{ "p/lib/key", "mine\n" }, .{ "p/f", "one\n" }, .{ "p/g", "one\n" } }) |f| try b.tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
        try b.tmp.dir.setFilePermissions(io, "private/key", .fromMode(0o600), .{});
        try b.tmp.dir.setFilePermissions(io, "p/f", .fromMode(0o755), .{});
        b.top = try b.tmp.dir.realPathFileAlloc(io, ".", b.ar.allocator());
        b.p = try Project.open(testing.allocator, io, try b.at("p"));
        b.p.own_check = false;
        b.p.undo.base = try b.at("undo");
        b.p.undo.copies.wait = 30_000;
    }
    fn at(b: *Box, s: []const u8) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(b.ar.allocator(), "{s}/{s}", .{ b.top, s }, 0);
    }
    fn deinit(b: *Box) void {
        b.p.deinit();
        b.ar.deinit();
        b.tmp.cleanup();
    }
    fn swap(b: *Box, name: []const u8, to: []const u8) !Swap {
        const l = try std.fmt.allocPrint(b.ar.allocator(), "p/{s}-link", .{name});
        try b.tmp.dir.symLink(io, to, l, .{});
        return .{ .a = try b.at(try std.fmt.allocPrint(b.ar.allocator(), "p/{s}", .{name})), .b = try b.at(l) };
    }
    fn run(b: *Box, cmd: []const u8) !void {
        const a = b.ar.allocator();
        const w = try watch.begin(&b.p.undo);
        const r = try shell.run(a, io, .{ .root = b.p.root, .command = cmd, .cache = try b.at("home") });
        try testing.expectEqual(@as(i32, 0), r.code);
        try watch.end(&b.p.undo, w.?, &.{});
    }
};

fn has(s: []const u8, x: []const u8) bool {
    return std.mem.indexOf(u8, s, x) != null;
}

test "swap: no file tool goes through a folder that turned into a link" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const a = b.ar.allocator();
    const search = @import("search.zig");
    try b.tmp.dir.writeFile(io, .{ .sub_path = "private/only-outside", .data = "x" });
    var s = try b.swap("lib", "../private");
    try s.start();
    defer s.end();
    var fine: [3]usize = @splat(0);
    var out: [5]usize = @splat(0); // read, listed, found, found by name, written
    for (0..1000) |i| {
        const r = try b.p.read(a, "lib/key", 1, 100);
        fine[0] += @intFromBool(has(r.text, "mine"));
        out[0] += @intFromBool(has(r.text, "SECRET"));
        const l = try b.p.read(a, "lib", 0, std.math.maxInt(u32));
        fine[1] += @intFromBool(has(l.text, "key"));
        out[1] += @intFromBool(has(l.text, "only-outside"));
        if (search.run(a, io, b.p.dir, b.p.root, .{ .pattern = "SECRET", .path = "lib" })) |q| {
            out[2] += @intFromBool(q.hits.len > 0);
        } else |_| {}
        if (search.run(a, io, b.p.dir, b.p.root, .{ .path = "lib" })) |q| {
            for (q.names) |x| {
                fine[2] += @intFromBool(has(x, "key"));
                out[3] += @intFromBool(has(x, "only-outside"));
            }
        } else |_| {}
        if (i % 4 != 0) continue;
        const w = try b.p.planWrite(a, try std.fmt.allocPrint(a, "lib/new{d}", .{i}), "x\n");
        if (w == .plan) _ = b.p.commit(a, w.plan) catch continue;
        if (b.tmp.dir.access(io, try std.fmt.allocPrint(a, "private/new{d}", .{i}), .{})) |_| {
            out[4] += 1;
        } else |_| {}
    }
    testing.expectEqualSlices(usize, &.{ 0, 0, 0, 0, 0 }, &out) catch |e| {
        std.debug.print("outside: read {d}, listed {d}, found {d}, found by name {d} of 1000, written {d} of 250\n", .{ out[0], out[1], out[2], out[3], out[4] });
        return e;
    };
    for (fine) |n| try testing.expect(n > 0); // else this showed nothing
}

/// Many files at once, each with a link of its own to the file outside: whether one of them is a
/// link in the moment that counts is luck, and /undo puts a file over the link it meets.
const Many = struct {
    pairs: [60]Swap,
    stop: std.atomic.Value(bool) = .init(false),

    fn go(m: *Many) void {
        while (!m.stop.load(.acquire)) for (&m.pairs) |*s| {
            _ = linux.renameat2(linux.AT.FDCWD, s.a, linux.AT.FDCWD, s.b, .{ .EXCHANGE = true });
        };
    }

    /// `cmd` runs in the project with files m0, m1 ..., then all of it is undone and done again
    /// while they change places with the links.
    fn thereAndBack(m: *Many, b: *Box, cmd: []const u8) !void {
        const a = b.ar.allocator();
        m.* = .{ .pairs = undefined };
        for (0..m.pairs.len) |i| try b.tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "p/m{d}", .{i}), .data = "before\n", .flags = .{ .permissions = .fromMode(0o755) } });
        try b.run(cmd);
        for (&m.pairs, 0..) |*s, i| s.* = try b.swap(try std.fmt.allocPrint(a, "m{d}", .{i}), "../private/key");
        const t = try std.Thread.spawn(.{}, Many.go, .{m});
        defer t.join();
        defer m.stop.store(true, .release);
        try b.p.bringBack(a, try b.p.takeBack(a, 0));
    }
};

test "swap: undo changes the mode of no file outside the project" {
    if (shell.check(testing.allocator, io) != null or @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var m: Many = undefined;
    try m.thereAndBack(&b, "chmod 644 m*");
    try testing.expectEqual(0o600, (try b.tmp.dir.statFile(io, "private/key", .{})).permissions.toMode() & 0o777);
}

test "swap: undo and redo bring no text from outside into the project" {
    if (shell.check(testing.allocator, io) != null or @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var m: Many = undefined;
    // (as long as the text outside: a copy of another length is not given back)
    try m.thereAndBack(&b, "for f in m*; do echo afterw > $f; done");
    var out: usize = 0;
    for (m.pairs) |s| for ([_][]const u8{ s.a, s.b }) |n| {
        const f = @import("beneath.zig").openRead(io, b.p.dir, std.fs.path.basename(n)) catch continue; // the link
        defer f.close(io);
        var buf: [64]u8 = undefined;
        out += @intFromBool(has(buf[0 .. f.readPositionalAll(io, &buf, 0) catch 0], "SECRET"));
    };
    if (out == 0) return;
    std.debug.print("the text from outside is in {d} files\n", .{out});
    return error.TestUnexpectedResult;
}
