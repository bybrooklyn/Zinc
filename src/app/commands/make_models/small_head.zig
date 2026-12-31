//! The small MTP head (engine/models/qwen4/mtp_file.zig) where drafts run on the processor and the experts are pages
//! of the model's file (a Mac): found by itself, and its pages looked after like the experts'.
const std = @import("std");
const engine = @import("../../../engine/models/qwen4/model.zig");
const config = @import("../../../config.zig");
const os = @import("../../../operating_systems/os.zig");
const xtier = @import("../../../engine/experts/loading/small_ram/xtier.zig");
const xpaged = @import("../../../engine/experts/loading/mac/xpaged.zig");
const xahead = @import("../../../engine/experts/loading/small_ram/xahead.zig");
const metal_drafts = @import("../../../engine/speculative_decoding/drafters/metal_drafts.zig");
const mount = @import("../../../model_files/packages/mount.zig");
const stamp = @import("../../../model_files/packages/stamp.zig");
const setup = @import("../../setup/setup.zig");
const small_pull = @import("../download/small_pull.zig");

pub const name = "mtp-small.safetensors";

/// The head to draft with when nobody named a drafter: beside the model, else where the other heads are.
/// Null on other machines, and when the trunk is on the GPU (but for metal_drafts.zig).
pub fn find(io: std.Io, arena: std.mem.Allocator, home: []const u8, model_dir: []const u8, gpu: bool) !?[]const u8 {
    if ((gpu and !metal_drafts.asked()) or xtier.filePages() == null) return null;
    return there(io, arena, home, model_dir);
}

pub fn there(io: std.Io, arena: std.mem.Allocator, home: []const u8, model_dir: []const u8) !?[]const u8 {
    for ([_][]const u8{
        try std.fmt.allocPrint(arena, "{s}/" ++ name, .{model_dir}),
        try std.fmt.allocPrint(arena, "{s}/{s}/models/" ++ name, .{ home, config.dataDirName(io, home) }),
    }) |p| if (std.Io.Dir.cwd().access(io, p, .{})) return p else |_| {};
    return null;
}

pub const Where = struct { home: []const u8, data_dir: []const u8, pkg: []const u8, free_gib: f64, busy: bool, ram: u64, from: ?small_pull.From = null };
/// Memory free that making it asks for: 1 GiB for the work, and 2 more (another window may have a model loaded).
const ram_needed = 3 << 30;
/// Makes the file `dst` from the package's full head; false: it did not work, and said so.
pub const Make = *const fn (io: std.Io, a: std.mem.Allocator, pkg: []const u8, dst: []const u8, out: *std.Io.Writer) bool;

/// `zn setup` on a Mac: make the small head from the installed package, if the user wants it. Only a typed yes (or --yes).
pub fn offer(io: std.Io, a: std.mem.Allocator, ask: setup.Ask, w: Where, make: Make, out: *std.Io.Writer) !void {
    const dst = try std.fmt.allocPrint(a, "{s}/models/" ++ name, .{w.data_dir});
    const part = try std.fmt.allocPrint(a, "{s}.tmp", .{dst});
    std.Io.Dir.cwd().deleteFile(io, part) catch {}; // (of a run that was broken off)
    if (try there(io, a, w.home, w.pkg)) |p| return out.print("  small draft head: {s}\n", .{p});
    if (!hasHead(io, a, w.pkg)) if (w.from) |f| if (w.free_gib >= 1 and try small_pull.offer(io, a, f, ask, w.data_dir, out)) return;
    if (!hasHead(io, a, w.pkg)) return if (try headBytes(io, a, w.pkg)) |n|
        out.print("  no small draft head: this package was installed without the full one that it is made from. `zn pull` fetches that ({d:.2} GB), then `zn setup` again\n", .{@as(f64, @floatFromInt(n)) / 1e9})
    else
        out.writeAll("  no small draft head: this package was made without the full one that it is made from\n");
    if (w.busy) return out.writeAll("  no small draft head yet: a model is loaded. `zn stop`, then `zn setup` again\n");
    if (w.ram != 0 and w.ram < ram_needed) return out.print("  no small draft head yet: making it needs 3 GB of free memory and {d:.1} are free. Close what is large (a model in another window?), then `zn setup` again\n", .{@as(f64, @floatFromInt(w.ram)) / (1 << 30)});
    if (w.free_gib < 1) return out.writeAll("  no small draft head yet: it takes 0.48 GB, and less than 1 GB is free on this disk\n");
    if (!try ask.download(out, "Make a small draft head from the package (0.48 GB more on the disk)? Replies were 3 to 26 % faster with it on an M4 with 16 GB")) return;
    try out.flush();
    if (make(io, a, w.pkg, dst, out)) return;
    std.Io.Dir.cwd().deleteFile(io, part) catch {};
    try out.writeAll("zn: the small draft head was not made; Zinc works without it, and `zn setup` tries again\n");
}

/// `zn mtp-small` in a process of its own.
pub fn makeIt(io: std.Io, a: std.mem.Allocator, pkg: []const u8, dst: []const u8, out: *std.Io.Writer) bool {
    return setup.runSelf(io, a, &.{ "mtp-small", "--model", pkg, "--mtp", pkg, "--out", dst }, out);
}

/// Why a Mac drafts without the head: no file of it where `there` looks, and `zn setup` can
/// fetch it (the package has no full one) or make it (it has). Null: it is there, or `pkg` is no package.
pub const Lack = enum { fetch, make };

pub fn lack(io: std.Io, a: std.mem.Allocator, home: []const u8, pkg: []const u8) !?Lack {
    if (!mount.isPackage(io, pkg) or try there(io, a, home, pkg) != null) return null;
    return if (hasHead(io, a, pkg)) .make else .fetch;
}

pub fn lackLine(l: Lack) []const u8 {
    return switch (l) {
        .fetch => "No small draft head on this Mac, so replies are slower. `zn setup` offers to download it (0.48 GB).",
        .make => "No small draft head on this Mac, so replies are slower. `zn setup` offers to make it from the model (0.48 GB on the disk).",
    };
}

test "a Mac without the small head is told how to get it, one with it is told nothing" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = try @import("../../../model_files/packages/mount_test.zig").HeadPkg.init(true);
    defer f.deinit();
    const home = try std.fmt.allocPrint(a, "{s}/no-home", .{f.pkg});
    try t.expectEqual(Lack.make, (try lack(t.io, a, home, f.pkg)).?);
    try f.leaveOut();
    try t.expectEqual(Lack.fetch, (try lack(t.io, a, home, f.pkg)).?);
    try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/" ++ name, .{f.pkg}), .data = "x" });
    try t.expect(try lack(t.io, a, home, f.pkg) == null);
    try t.expect(try lack(t.io, a, home, "no-package") == null);
}

/// The download that a head left out by `zn pull --no-mtp` would be; null: the package has none to fetch.
fn headBytes(io: std.Io, gpa: std.mem.Allocator, pkg: []const u8) !?u64 {
    var p = @import("../../../model_files/packages/verify.zig").open(io, gpa, pkg) catch return null;
    defer p.deinit();
    const m = p.manifest();
    for (m.components, 0..) |c, i| if (std.mem.eql(u8, c.name, "mtp")) {
        const use = try stamp.used(gpa, m, @as(stamp.Set, 1) << @intCast(i));
        defer gpa.free(use);
        var n: u64 = 0;
        for (m.shards, use) |s, u| n += if (u) s.bytes else 0;
        return n;
    };
    return null;
}

pub fn hasHead(io: std.Io, gpa: std.mem.Allocator, pkg: []const u8) bool {
    var ck = mount.openOnly(io, gpa, pkg, "mtp") catch return false;
    defer ck.deinit();
    return mount.present(&ck, "mtp");
}

/// `zn serve` drafts with no head although it could: said at one start only, and only where setup can help.
pub fn tell(io: std.Io, a: std.mem.Allocator, data_dir: []const u8, ck: *const engine.Checkpoint, gpu: bool, out: *std.Io.Writer) !void {
    if (gpu or xtier.filePages() == null or !ck.package or !mount.present(ck, "mtp")) return;
    return tellOnce(io, a, data_dir, out);
}

fn tellOnce(io: std.Io, a: std.mem.Allocator, data_dir: []const u8, out: *std.Io.Writer) !void {
    const said = try std.fmt.allocPrint(a, "{s}/small-head.told", .{data_dir});
    // (the mark first: where it cannot be written, the line would come at every start)
    const f = std.Io.Dir.cwd().createFile(io, said, .{ .exclusive = true }) catch return;
    f.close(io);
    try out.writeAll("zn: replies can be faster on this Mac with a small draft head (0.48 GB): `zn stop`, then `zn setup` makes it from the model\n");
}

/// The head is loaded: its file is read now (a draft would fetch it 16 KB at a time), its experts are
/// asked for at each use like the model's, and the model's own make room for it.
pub fn keep(head: *const engine.Mtp, ck: *const engine.Checkpoint) void {
    const t = xtier.filePages() orelse return;
    const l = head.bp orelse return;
    xpaged.beside.store(ck.file_bytes, .monotonic);
    if (t.ahead) |a| a.setOther(l);
    if (comptime !os.darwin) return;
    const piece = 1 << 20;
    for (ck.mappings.items) |m| {
        var at: usize = 0;
        while (at < m.len) : (at += piece) xahead.advise(m[at..@min(m.len, at + piece)]);
    }
}

/// Before the head and its file go.
pub fn drop() void {
    metal_drafts.close();
    xpaged.beside.store(0, .monotonic);
    if (xtier.current) |t| if (t.ahead) |a| a.setOther(null);
}

test "the small head is taken from the model's folder first, then from the models folder" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try std.fmt.allocPrint(a, "{s}/{s}", .{ t.TmpDir.parent_dir_path, tmp.sub_path });
    const model = try std.fmt.allocPrint(a, "{s}/pkg", .{home});
    try tmp.dir.createDirPath(t.io, "pkg");
    const models = try std.fmt.allocPrint(a, "{s}/models", .{config.dataDirName(t.io, home)});
    try tmp.dir.createDirPath(t.io, models);
    try t.expect(try there(t.io, a, home, model) == null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/" ++ name, .{models}), .data = "x" });
    try t.expect(std.mem.indexOf(u8, (try there(t.io, a, home, model)).?, "/models/" ++ name) != null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pkg/" ++ name, .data = "x" });
    try t.expect(std.mem.endsWith(u8, (try there(t.io, a, home, model)).?, "/pkg/" ++ name));
    try t.expect(try find(t.io, a, home, model, true) == null); // the trunk on the GPU: not this one
}

const Fake = struct {
    var calls: usize = 0;
    var works = true;
    fn make(io: std.Io, a: std.mem.Allocator, _: []const u8, dst: []const u8, _: *std.Io.Writer) bool {
        calls += 1;
        const part = std.fmt.allocPrint(a, "{s}.tmp", .{dst}) catch return false;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = if (works) dst else part, .data = "x" }) catch return false;
        return works;
    }
};

test "setup on a Mac makes the small head only on a yes, and leaves no half of it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // (no pipe to answer from)
    const t = std.testing;
    const libc = @import("../../../operating_systems/pc.zig").c;
    var f = try @import("../../../model_files/packages/mount_test.zig").HeadPkg.init(true);
    defer f.deinit();
    const a = f.fx.arena.allocator();
    const data = try std.fmt.allocPrint(a, "{s}/{s}", .{ f.home, config.dataDirName(t.io, f.home) });
    const dst = try std.fmt.allocPrint(a, "{s}/models/" ++ name, .{data});
    const part = try std.fmt.allocPrint(a, "{s}.tmp", .{dst});
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(t.io, std.fs.path.dirname(dst).?);
    const Case = struct { answer: []const u8, busy: bool = false, ram: u64 = 8 << 30, free: f64 = 50, works: bool = true, calls: usize, says: []const u8 };
    for ([_]Case{
        .{ .answer = "\n", .calls = 0, .says = "0.48 GB" }, // Enter: no
        .{ .answer = "y\n", .busy = true, .calls = 0, .says = "a model is loaded" },
        .{ .answer = "y\n", .ram = 1932735283, .calls = 0, .says = "needs 3 GB of free memory and 1.8" }, // a chat in another window
        .{ .answer = "y\n", .ram = (3 << 30) - 1, .calls = 0, .says = "needs 3 GB" },
        .{ .answer = "y\n", .free = 0.7, .calls = 0, .says = "less than 1 GB is free" },
        .{ .answer = "y\n", .works = false, .calls = 1, .says = "was not made" },
        .{ .answer = "y\n", .calls = 1, .says = "[y/N]" },
        .{ .answer = "y\n", .calls = 0, .says = "small draft head: " }, // it is there
    }) |c| {
        var fd: [2]c_int = undefined;
        try t.expectEqual(0, libc.pipe(&fd));
        defer _ = libc.close(fd[0]);
        _ = libc.write(fd[1], c.answer.ptr, c.answer.len);
        _ = libc.close(fd[1]);
        try cwd.writeFile(t.io, .{ .sub_path = part, .data = "half" });
        Fake.calls = 0;
        Fake.works = c.works;
        var o: std.Io.Writer.Allocating = .init(a);
        try offer(t.io, a, .{ .fd = fd[0] }, .{ .home = f.home, .data_dir = data, .pkg = f.pkg, .free_gib = c.free, .busy = c.busy, .ram = c.ram }, Fake.make, &o.writer);
        try t.expectEqual(c.calls, Fake.calls);
        try t.expect(std.mem.indexOf(u8, o.written(), c.says) != null);
        try t.expectError(error.FileNotFound, cwd.access(t.io, part, .{}));
    }
    try cwd.access(t.io, dst, .{});
}

test "a package without the full head: setup says so in a line, how to get it where it can be had, and asks nothing" {
    const t = std.testing;
    for ([_]bool{ false, true }) |left_out| { // made without it; left out when it was installed
        var f = try @import("../../../model_files/packages/mount_test.zig").HeadPkg.init(left_out);
        defer f.deinit();
        const a = f.fx.arena.allocator();
        if (left_out) try f.leaveOut();
        Fake.calls = 0;
        var o: std.Io.Writer.Allocating = .init(a);
        try offer(t.io, a, .{ .fd = -1, .auto = true }, .{ .home = f.home, .data_dir = f.home, .pkg = f.pkg, .free_gib = 50, .busy = false, .ram = 8 << 30 }, Fake.make, &o.writer);
        try t.expectEqual(0, Fake.calls);
        try t.expectEqual(1, std.mem.count(u8, o.written(), "\n"));
        try t.expect(std.mem.indexOf(u8, o.written(), "without the full one") != null);
        try t.expectEqual(left_out, std.mem.indexOf(u8, o.written(), "`zn pull` fetches that (0.") != null);
    }
}

test "serve tells of the small head at one start only" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ t.TmpDir.parent_dir_path, tmp.sub_path });
    var o: std.Io.Writer.Allocating = .init(a);
    for (0..3) |_| try tellOnce(t.io, a, dir, &o.writer);
    try t.expectEqual(1, std.mem.count(u8, o.written(), "zn setup"));
    try tellOnce(t.io, a, try std.fmt.allocPrint(a, "{s}/none", .{dir}), &o.writer); // no folder for the mark: silent
    try t.expectEqual(1, std.mem.count(u8, o.written(), "\n"));
}
