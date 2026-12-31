//! `zn pull --drafter`: Tencent's DSpine2 for Qwen4-35B-A3B (1.1 GB, Apache-2.0). It guesses the
//! next words and the model checks them, which writes faster on an NVIDIA card. `zn setup` gets
//! it by itself; `zn serve` takes it where it finds it. The version is the one that was measured
//! here, by its commit and its checksums: the repo has changed its files since.
const std = @import("std");
const pull = @import("pull.zig");
const sums = @import("pull_sums.zig");

const repo = "tencent/Qwen4-35B-A3B-DSpine2-b8";
const commit = "60dd5415d026ce536751f2d1c8891b51689006c2"; // Tencent's second design (dspine2_design.zig)
/// Its folder. Small letters: versions of Zinc that cannot run it look for "DSpine2" and would take it.
const name = "Qwen4-35B-A3B-dspine2-60dd541";

pub const File = struct { name: []const u8, size: u64, sha256: sums.Sum };
/// The weights come last: a folder without them is no drafter (find).
const files = [_]File{
    .{ .name = "config.json", .size = 2692, .sha256 = "a14008d3d3c814c53f125e384449ea89c6912ad2a9fe8ec0c444734769bac7ad".* },
    .{ .name = "model.safetensors", .size = 1_122_088_024, .sha256 = "a2fce3be9c800aac4d8e429abcf5898e362614666bbd4d1337a045e5ee6b1af2".* },
};

/// Where setup gets it: an NVIDIA card with the 8 GB it was measured on, RTX 20-series or newer.
pub fn pays(vram_total: u64, gen: @import("../../../engine/hardware/pool.zig").NvidiaGen) bool {
    return vram_total >= 7 << 30 and switch (gen) {
        .pascal_sm61, .volta_sm70, .legacy => false,
        else => true,
    };
}

fn whole(io: std.Io, a: std.mem.Allocator, dir: []const u8) !bool {
    for (files) |f| std.Io.Dir.cwd().access(io, try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, f.name }), .{}) catch return false;
    return true;
}

/// The version `run` gets, if it is there.
pub fn newest(io: std.Io, a: std.mem.Allocator, data_dir: []const u8) !?[]const u8 {
    const dir = try std.fmt.allocPrint(a, "{s}/models/drafters/{s}", .{ data_dir, name });
    return if (try whole(io, a, dir)) dir else null;
}

/// A DSpine2 checkpoint in `data_dir`/models/drafters: the newest version, else the one that is
/// there (an older download, or whoever put it there), the first by name.
pub fn find(io: std.Io, a: std.mem.Allocator, data_dir: []const u8) !?[]const u8 {
    if (try newest(io, a, data_dir)) |d| return d;
    const root = try std.fmt.allocPrint(a, "{s}/models/drafters", .{data_dir});
    var d = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return null;
    defer d.close(io);
    var it = d.iterate();
    var got: ?[]const u8 = null;
    while (it.next(io) catch null) |e| {
        if (std.mem.indexOf(u8, e.name, "DSpine2") == null) continue;
        const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, e.name });
        if (got) |g| if (!std.mem.lessThan(u8, dir, g)) continue;
        if (try whole(io, a, dir)) got = dir;
    }
    return got;
}

pub fn run(io: std.Io, a: std.mem.Allocator, data_dir: []const u8, out: *std.Io.Writer) !void {
    if (try newest(io, a, data_dir)) |d| return out.print("zn pull --drafter: already there, {s}\n", .{d});
    const old = try find(io, a, data_dir);
    try out.print("zn pull --drafter: {s}, 1.1 GB, by Tencent (Apache-2.0)\n", .{repo});
    try out.flush();
    const dir = try std.fmt.allocPrint(a, "{s}/models/drafters/{s}", .{ data_dir, name });
    try from(io, a, "https://huggingface.co/" ++ repo ++ "/resolve/" ++ commit ++ "/", dir, &files);
    try out.print("zn pull --drafter: done, {s}. zn serve uses it from its next start\n", .{dir});
    if (old) |d| try out.print("zn pull --drafter: the older drafter in {s} is no longer used; you can delete it\n", .{d});
}

/// Each file goes to NAME.part, is checked, and only then gets its name: what was cut off goes on
/// the next time, and nothing half or changed is ever loaded.
pub fn from(io: std.Io, a: std.mem.Allocator, base: []const u8, dir: []const u8, list: []const File) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    for (list) |f| {
        const dest = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, f.name });
        const part = try std.fmt.allocPrint(a, "{s}.part", .{dest});
        var wrong = false;
        for (0..pull.shard_tries) |_| {
            _ = pull.runCurl(io, try pull.curlArgvFrom(a, &.{ "-C", "-", "--progress-bar" }, base, f.name, part));
            const n = if (cwd.statFile(io, part, .{})) |st| st.size else |_| 0;
            if (n < f.size) continue; // from where it stopped
            if (n == f.size and std.mem.eql(u8, &try sums.ofFile(io, a, part), &f.sha256)) break;
            wrong = true;
            cwd.deleteFile(io, part) catch {}; // afresh
        } else return if (wrong) error.WrongChecksum else error.DownloadFailed;
        try cwd.rename(part, cwd, dest, io);
    }
}

const testing = std.testing;

test "drafter: half a folder is none, another folder's name neither" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try testing.expect(try find(testing.io, a, data) == null);
    for ([_][]const u8{ "Qwen4-Dflash2/config.json", "Qwen4-Dflash2/model.safetensors", "Qwen4-DSpine2-b8/config.json" }) |f| {
        const at = try std.fmt.allocPrint(a, "models/drafters/{s}", .{f});
        try tmp.dir.createDirPath(testing.io, std.fs.path.dirname(at).?);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = at, .data = "{}" });
    }
    try testing.expect(try find(testing.io, a, data) == null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "models/drafters/Qwen4-DSpine2-b8/model.safetensors", .data = "" });
    try testing.expect(std.mem.endsWith(u8, (try find(testing.io, a, data)).?, "/Qwen4-DSpine2-b8"));
}

test "drafter: the newest version goes first, an older one is taken when only that is there" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const put = struct {
        fn put(t: *std.testing.TmpDir, al: std.mem.Allocator, folder: []const u8, list: []const []const u8) !void {
            try t.dir.createDirPath(testing.io, try std.fmt.allocPrint(al, "models/drafters/{s}", .{folder}));
            for (list) |f| try t.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(al, "models/drafters/{s}/{s}", .{ folder, f }), .data = "{}" });
        }
    }.put;
    const both = [_][]const u8{ "config.json", "model.safetensors" };
    try put(&tmp, a, "b-DSpine2", &both);
    try put(&tmp, a, "Qwen4-35B-A3B-DSpine2-b8", &both); // the older download, by name before the other
    try put(&tmp, a, name, both[0..1]); // its weights are still on the way
    try testing.expect(try newest(testing.io, a, data) == null);
    try testing.expect(std.mem.endsWith(u8, (try find(testing.io, a, data)).?, "/Qwen4-35B-A3B-DSpine2-b8"));
    try put(&tmp, a, name, &both);
    try testing.expect(std.mem.endsWith(u8, (try find(testing.io, a, data)).?, "/" ++ name));
    // a Zinc that cannot run it takes folders with this in their name
    try testing.expect(std.mem.indexOf(u8, name, "DSpine2") == null);
}

test "drafter: setup gets it for NVIDIA cards of 8 GB and more, from the 20-series on" {
    try testing.expect(pays(8 << 30, .ampere_sm80) and pays(16 << 30, .ada_sm89));
    try testing.expect(pays((8 << 30) - (200 << 20), .ampere_sm80)); // what a card of 8 GB says it has
    try testing.expect(!pays(6 << 30, .ampere_sm80) and !pays(8 << 30, .pascal_sm61));
}

test "drafter: a download that was cut off goes on, a changed file is fetched again and never taken" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // the test server is POSIX
    const Server = @import("../../../model_files/packages/test_server.zig").Server;
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try tmp.dir.createDirPath(testing.io, "repo/shards");
    try tmp.dir.createDirPath(testing.io, "got");
    const body = "the weights of a small drafter";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "repo/shards/model.safetensors", .data = body });
    var srv: Server = .{ .root = try std.fmt.allocPrint(a, "{s}/repo", .{root}), .gpa = testing.allocator };
    try srv.start();
    defer srv.stop();
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/shards/", .{srv.port});
    const got = try std.fmt.allocPrint(a, "{s}/got", .{root});
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &sum, .{});
    const right: File = .{ .name = "model.safetensors", .size = body.len, .sha256 = std.fmt.bytesToHex(sum, .lower) };

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "got/model.safetensors.part", .data = body[0..7] });
    from(testing.io, a, base, got, &.{right}) catch |e| if (e == error.DownloadFailed) return error.SkipZigTest else return e; // no curl here
    try testing.expectEqualStrings(body, try tmp.dir.readFileAlloc(testing.io, "got/model.safetensors", a, .unlimited));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "got/model.safetensors.part", .{}));

    // begun from another version: whole, but not the file
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "got/model.safetensors.part", .data = "THE wei" });
    try from(testing.io, a, base, got, &.{right});
    try testing.expectEqualStrings(body, try tmp.dir.readFileAlloc(testing.io, "got/model.safetensors", a, .unlimited));

    var other = right;
    other.name = "config.json";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "repo/shards/config.json", .data = "THE weights of a small drafter" });
    try testing.expectError(error.WrongChecksum, from(testing.io, a, base, got, &.{other}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "got/config.json", .{}));
}
