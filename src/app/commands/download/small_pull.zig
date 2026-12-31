//! The small draft head (small_head.zig) as a download of its own, for Macs: 0.48 GB in place of the full
//! head's 1.72. It lies beside the packages on Hugging Face and is taken only when it is the file named here,
//! by its checksum. Where it is not there, is another one or does not arrive whole, all goes as without it.
const std = @import("std");
const drafter = @import("pull_drafter.zig");
const sums = @import("pull_sums.zig");
const small_head = @import("../make_models/small_head.zig");
const setup = @import("../../setup/setup.zig");

/// Both default models have the same head, Qwen's own, so one copy serves them: in the former repository.
pub const base = "https://huggingface.co/" ++ @import("../make_models/former.zig").repo ++ "/resolve/main/mac/";
pub const file: drafter.File = .{ .name = small_head.name, .size = 477_074_944, .sha256 = "8a14e17efffe8b4bc39cb5ba50722a2a982e6d74fab1f4e9bc1f56984d110e13".* };

/// Where from and what; the tests have a server of their own.
pub const From = struct { base: []const u8 = base, file: drafter.File = file };

/// Whether exactly this file can be had there now.
fn ready(io: std.Io, a: std.mem.Allocator, f: From) bool {
    const h = sums.head(io, a, f.base, f.file.name) catch return false;
    return if (h.sha256) |s| std.mem.eql(u8, &s, &f.file.sha256) else false;
}

fn get(io: std.Io, a: std.mem.Allocator, f: From, models: []const u8, out: *std.Io.Writer) !bool {
    try out.writeAll("  the small draft head for Macs (0.48 GB)\n");
    try out.flush();
    drafter.from(io, a, f.base, models, &.{f.file}) catch |e| {
        std.Io.Dir.cwd().deleteFile(io, try std.fmt.allocPrint(a, "{s}/{s}.part", .{ models, f.file.name })) catch {};
        try out.print("zn: it did not arrive ({s}); Zinc goes on without it\n", .{@errorName(e)});
        return false;
    };
    return true;
}

/// `zn pull` on a Mac: whether the small head is here now, so that the package's full one can stay away.
/// `pkg`: a package that is installed already; one with the full head keeps it.
pub fn instead(io: std.Io, a: std.mem.Allocator, f: From, home: []const u8, data_dir: []const u8, pkg: []const u8, out: *std.Io.Writer) !bool {
    if (small_head.hasHead(io, a, pkg)) return false;
    if (try small_head.there(io, a, home, pkg) != null) return true;
    if (!ready(io, a, f)) return false;
    return get(io, a, f, try std.fmt.allocPrint(a, "{s}/models", .{data_dir}), out);
}

/// `zn setup` with a package that has no full head to make the small one from. Only a typed yes (or --yes).
pub fn offer(io: std.Io, a: std.mem.Allocator, f: From, ask: setup.Ask, data_dir: []const u8, out: *std.Io.Writer) !bool {
    if (!ready(io, a, f)) return false;
    if (!try ask.download(out, "Download the small draft head (0.48 GB)? Replies were 3 to 26 % faster with it on an M4 with 16 GB")) return true;
    _ = try get(io, a, f, try std.fmt.allocPrint(a, "{s}/models", .{data_dir}), out);
    return true;
}

const testing = std.testing;

/// A home, a server with the file as `served`, and the file as Zinc knows it.
const Env = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    srv: @import("../../../model_files/packages/test_server.zig").Server,
    root: []const u8,
    data: []const u8,
    from: From,
    out: std.Io.Writer.Allocating,

    const body = "a small draft head, by its checksum";

    fn init(e: *Env, served: ?[]const u8) !void {
        if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // the test server is POSIX
        const io = testing.io;
        const r = std.process.run(testing.allocator, io, .{ .argv = &.{ "curl", "--version" } }) catch return error.SkipZigTest;
        testing.allocator.free(r.stdout);
        testing.allocator.free(r.stderr);
        e.arena = .init(testing.allocator);
        e.tmp = testing.tmpDir(.{});
        const a = e.arena.allocator();
        e.root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{e.tmp.sub_path});
        e.data = try std.fmt.allocPrint(a, "{s}/.zinc", .{e.root});
        for ([_][]const u8{ "repo/shards", ".zinc/models" }) |d| try e.tmp.dir.createDirPath(io, d);
        if (served) |s| try e.tmp.dir.writeFile(io, .{ .sub_path = "repo/shards/" ++ small_head.name, .data = s });
        e.srv = .{ .root = try std.fmt.allocPrint(a, "{s}/repo", .{e.root}), .gpa = testing.allocator, .etags = true };
        try e.srv.start();
        var sum: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(body, &sum, .{});
        e.from = .{ .base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/shards/", .{e.srv.port}), .file = .{ .name = small_head.name, .size = body.len, .sha256 = std.fmt.bytesToHex(sum, .lower) } };
        e.out = .init(a);
    }

    fn deinit(e: *Env) void {
        e.srv.stop();
        e.tmp.cleanup();
        e.arena.deinit();
    }

    fn pull(e: *Env, pkg: []const u8) !bool {
        return instead(testing.io, e.arena.allocator(), e.from, e.root, e.data, pkg, &e.out.writer);
    }

    /// What lies in the models folder: the file, whole, or nothing at all.
    fn here(e: *Env) !bool {
        const a = e.arena.allocator();
        try testing.expectError(error.FileNotFound, e.tmp.dir.access(testing.io, ".zinc/models/" ++ small_head.name ++ ".part", .{}));
        const got = e.tmp.dir.readFileAlloc(testing.io, ".zinc/models/" ++ small_head.name, a, .unlimited) catch return false;
        try testing.expectEqualStrings(body, got);
        return true;
    }
};

test "small head: it is fetched once, checked, and then takes the full one's place" {
    var e: Env = undefined;
    try e.init(Env.body);
    defer e.deinit();
    e.srv.cut_at = 9; // the line drops twice on the way
    e.srv.cuts.store(2, .release);
    try testing.expect(try e.pull("none") and try e.here());
    const n = e.srv.requests.load(.acquire);
    try testing.expect(try e.pull("none"));
    try testing.expectEqual(n, e.srv.requests.load(.acquire)); // nothing is asked again
}

test "small head: missing, another file, changed on the way or broken off, the full head comes as before" {
    const Case = struct { served: ?[]const u8, corrupt: bool = false, broken: bool = false, said: bool };
    for ([_]Case{
        .{ .served = null, .said = false },
        .{ .served = "another small head of another day...", .said = false },
        .{ .served = Env.body, .corrupt = true, .said = true },
        .{ .served = Env.body, .broken = true, .said = true },
    }) |c| {
        var e: Env = undefined;
        try e.init(c.served);
        defer e.deinit();
        if (c.corrupt) e.srv.corrupt = small_head.name;
        if (c.broken) {
            e.srv.cut_at = 0;
            e.srv.cuts.store(1000, .release);
        }
        try testing.expect(!try e.pull("none"));
        try testing.expect(!try e.here());
        try testing.expectEqual(c.said, std.mem.indexOf(u8, e.out.written(), "goes on without it") != null);
        if (!c.said) try testing.expectEqualStrings("", e.out.written());
    }
}

test "small head: no server at all, the full head comes as before" {
    var e: Env = undefined;
    try e.init(Env.body);
    defer e.deinit();
    e.from.base = "http://127.0.0.1:1/shards/";
    try testing.expect(!try e.pull("none") and !try e.here());
}

test "small head: a package with the full one keeps it, one without is offered the download" {
    var e: Env = undefined;
    try e.init(Env.body);
    defer e.deinit();
    for ([_]bool{ true, false }) |full| {
        var f = try @import("../../../model_files/packages/mount_test.zig").HeadPkg.init(true);
        defer f.deinit();
        if (!full) try f.leaveOut();
        try testing.expectEqual(!full, try e.pull(f.pkg));
        try testing.expectEqual(!full, try e.here());
    }
    try e.tmp.dir.deleteFile(testing.io, ".zinc/models/" ++ small_head.name);
    const a = e.arena.allocator();
    try testing.expect(try offer(testing.io, a, e.from, .{ .fd = -1 }, e.data, &e.out.writer) and !try e.here()); // no yes
    try testing.expect(try offer(testing.io, a, e.from, .{ .fd = -1, .auto = true }, e.data, &e.out.writer) and try e.here());
    e.from.file.sha256 = @splat('a');
    try testing.expect(!try offer(testing.io, a, e.from, .{ .fd = -1, .auto = true }, e.data, &e.out.writer));
}
