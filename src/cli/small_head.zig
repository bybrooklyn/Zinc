//! The small MTP head (engine/mtp_file.zig) where drafts run on the processor and the experts are pages
//! of the model's file (a Mac): found by itself, and its pages looked after like the experts'.
const std = @import("std");
const engine = @import("../engine/model.zig");
const config = @import("../config.zig");
const os = @import("../sys/os.zig");
const xtier = @import("../engine/xtier.zig");
const xpaged = @import("../engine/xpaged.zig");
const xahead = @import("../engine/xahead.zig");
const metal_drafts = @import("../engine/metal_drafts.zig");

pub const name = "mtp-small.safetensors";

/// The head to draft with when nobody named a drafter: beside the model, else where the other heads are.
/// Null on other machines, and when the trunk is on the GPU (but for metal_drafts.zig).
pub fn find(io: std.Io, arena: std.mem.Allocator, home: []const u8, model_dir: []const u8, gpu: bool) !?[]const u8 {
    if ((gpu and !metal_drafts.asked()) or xtier.filePages() == null) return null;
    return there(io, arena, home, model_dir);
}

fn there(io: std.Io, arena: std.mem.Allocator, home: []const u8, model_dir: []const u8) !?[]const u8 {
    for ([_][]const u8{
        try std.fmt.allocPrint(arena, "{s}/" ++ name, .{model_dir}),
        try std.fmt.allocPrint(arena, "{s}/{s}/models/" ++ name, .{ home, config.dataDirName(io, home) }),
    }) |p| if (std.Io.Dir.cwd().access(io, p, .{})) return p else |_| {};
    return null;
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
