//! The default model before Qwen's own: OBLITERATUS's edit, in a package repository of its own.
//! It stays usable by name, and a folder that holds it keeps it until the new one is asked for,
//! so a `zn pull` never turns one model into the other on its own.
const std = @import("std");
const zir = @import("../../../model_files/packages/zir.zig");
const mount = @import("../../../model_files/packages/mount.zig");
const official = @import("../download/zir_pull.zig").official_repo;

/// The package repository of zn 1.0 to 1.2.
pub const repo = "Zinc-Inference-Runtime/Zinc-Qwen4-35B-A3B";
/// The checkpoint it was made from.
pub const upstream = "OBLITERATUS/Qwen4-35B-A3B-OBLITERATED";

pub const line = "zn: there is a new default model, Qwen4 as Qwen made it: `zn pull " ++ official ++ "` (42 GB). This one keeps working.";

/// Names the repository of a pull that has not finished (zir/pull.zig Options.note).
pub const marker = zir.pull.note_name;

/// Whether the package in `dir` is the former default.
pub fn isPackage(io: std.Io, gpa: std.mem.Allocator, dir: []const u8) bool {
    if (!mount.isPackage(io, dir)) return false;
    var p = zir.verify.open(io, gpa, dir) catch return false;
    defer p.deinit();
    return std.mem.eql(u8, p.manifest().provenance.upstream_repo, upstream);
}

/// Whether `dir` is a checkpoint folder of the former default (its head is a file of its own).
pub fn isCheckpoint(io: std.Io, gpa: std.mem.Allocator, dir: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const path = std.fmt.allocPrint(a, "{s}/model.safetensors.index.json", .{dir}) catch return false;
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(32 * 1024 * 1024)) catch return false;
    return std.mem.indexOf(u8, raw, "\"model-mtp.safetensors\"") != null;
}

/// The repository a `zn pull` that names none takes for `dest`: the one a stopped pull was
/// taking, else the former default where it is installed or an older zn began it.
pub fn pick(io: std.Io, gpa: std.mem.Allocator, dest: []const u8) []const u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const note = std.fmt.allocPrint(a, "{s}/" ++ marker, .{dest}) catch return official;
    const begun: ?[]const u8 = cwd.readFileAlloc(io, note, a, .limited(4096)) catch null;
    if (begun) |b| {
        if (std.mem.eql(u8, b, repo)) return repo;
        if (std.mem.eql(u8, b, official)) return official;
    }
    if (mount.isPackage(io, dest)) return if (isPackage(io, gpa, dest)) repo else official;
    // shards and no manifest, no note: a pull by zn 1.2 or older
    if (begun == null and zir.pull.haveBytes(io, a, dest) > 0) return repo;
    return official;
}

test "a folder keeps the former default until the new one is asked for" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const d = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try std.testing.expectEqualStrings(official, pick(io, gpa, d)); // new install
    try tmp.dir.createDirPath(io, "shards");
    try std.testing.expectEqualStrings(official, pick(io, gpa, d));
    try tmp.dir.writeFile(io, .{ .sub_path = "shards/aa.part", .data = "x" });
    try std.testing.expectEqualStrings(repo, pick(io, gpa, d)); // half loaded by an older zn
    try tmp.dir.writeFile(io, .{ .sub_path = marker, .data = official });
    try std.testing.expectEqualStrings(official, pick(io, gpa, d)); // a switch that stopped
    try tmp.dir.writeFile(io, .{ .sub_path = marker, .data = "-" });
    try std.testing.expectEqualStrings(official, pick(io, gpa, d)); // somebody's own package
    try tmp.dir.writeFile(io, .{ .sub_path = marker, .data = repo });
    try std.testing.expectEqualStrings(repo, pick(io, gpa, d));
}

test "the former default's checkpoint folder is told by its head's own file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const d = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try std.testing.expect(!isCheckpoint(io, std.testing.allocator, d));
    try tmp.dir.writeFile(io, .{ .sub_path = "model.safetensors.index.json", .data = "{\"weight_map\":{\"mtp.a\":\"model-mtp.safetensors\"}}" });
    try std.testing.expect(isCheckpoint(io, std.testing.allocator, d));
}
