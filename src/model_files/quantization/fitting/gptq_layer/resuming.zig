//! Layers that are done, kept so that a stopped run goes on.
const std = @import("std");
pub const Model = @import("../../../../engine/models/qwen4/model.zig").Model;
pub const xfile = @import("../../../../engine/experts/loading/file/xfile.zig");
const gptq_layer = @import("../gptq_layer.zig");
const Options = gptq_layer.Options;
const Target = gptq_layer.Target;

/// Identity of a streamed run for its per-layer checkpoints: the model fingerprint,
/// the full token ids' hash, the walk shape, every quantizer knob that changes codes,
/// and the target plan. A checkpoint of a different run never matches this seed.
pub const ckptSeedForTest = ckptSeed;

pub fn ckptSeed(m: *const Model, ids: []const u32, o: Options, target: Target) u64 {
    var h = std.hash.Wyhash.init(0x9e37);
    h.update(std.mem.asBytes(&xfile.fingerprint(m)));
    h.update(std.mem.asBytes(&@as(u64, @intCast(ids.len))));
    var ih = std.hash.Wyhash.init(0xc0ffee);
    for (ids) |t| ih.update(std.mem.asBytes(&t));
    h.update(std.mem.asBytes(&ih.final()));
    h.update(std.mem.asBytes(&@as(u64, @intCast(o.window))));
    h.update(std.mem.asBytes(&@as(u64, @intCast(o.chunk))));
    h.update(std.mem.asBytes(&@as(u64, @intCast(o.cap))));
    if (o.cap > 0) h.update("even"); // how the capped tokens are chosen
    h.update(std.mem.asBytes(&@as(f32, o.damp)));
    h.update(std.mem.asBytes(&@as(f32, o.prior)));
    h.update(std.mem.asBytes(&@as(u64, o.min_tokens)));
    h.update(std.mem.asBytes(&@as(u64, o.rot_seed orelse 0)));
    h.update(std.mem.asBytes(&@as(u8, o.refine)));
    h.update(std.mem.asBytes(&@as(u8, @intFromBool(o.scale_tune))));
    h.update(std.mem.asBytes(&@as(u8, @intFromBool(o.gptaq))));
    h.update(std.mem.asBytes(&@as(u8, @intFromBool(o.awq))));
    h.update(std.mem.asBytes(&@as(u8, @backingInt(o.round))));
    h.update(std.mem.asBytes(&@as(u16, o.iters)));
    h.update(std.mem.asBytes(&@as(u16, o.batch)));
    if (o.damp_tokens != 0) h.update(std.mem.asBytes(&o.damp_tokens));
    if (o.trellis > 0) h.update(&.{ 't', o.trellis });
    switch (target) {
        .bpx => |l| {
            h.update("bpx");
            for (0..l.layers) |i| {
                h.update(std.mem.asBytes(&l.plan.gu[i].code()));
                h.update(std.mem.asBytes(&l.plan.dn[i].code()));
            }
            // per-expert kinds too: expert 0's pair does not name them
            if (l.plan.perExpert()) {
                h.update("bpx-e");
                for (l.plan.gu_e) |g| h.update(std.mem.asBytes(&g.code()));
                h.update("bpx-d");
                for (l.plan.dn_e) |d| h.update(std.mem.asBytes(&d.code()));
            }
        },
        .xfile => |l| {
            h.update("xfile");
            h.update(std.mem.asBytes(&@as(u8, l.gate_up.bits)));
            h.update(std.mem.asBytes(&@as(u16, l.gate_up.levels)));
            h.update(std.mem.asBytes(&@as(u16, l.gate_up.group)));
            h.update(std.mem.asBytes(&@as(u8, l.down.bits)));
            h.update(std.mem.asBytes(&@as(u16, l.down.levels)));
            h.update(std.mem.asBytes(&@as(u16, l.down.group)));
        },
    }
    return h.final();
}

fn ckptPath(gpa: std.mem.Allocator, dir: []const u8, li: usize, seed: u64) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/layer{d}-{x:0>12}.bin", .{ dir, li, seed });
}

pub fn layerCkpt(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, li: usize, seed: u64, want: usize) !?[]u8 {
    const p = try ckptPath(gpa, dir, li, seed);
    defer gpa.free(p);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(@intCast(want + 1))) catch |e| switch (e) {
        error.FileNotFound, error.StreamTooLong => return null,
        else => return e,
    };
    if (bytes.len != want) {
        gpa.free(bytes);
        return null;
    }
    return bytes;
}

pub fn putCkpt(io: std.Io, dir: []const u8, li: usize, seed: u64, bytes: []const u8) !void {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const p = try std.fmt.bufPrintSentinel(&pb, "{s}/layer{d}-{x:0>12}.tmp", .{ dir, li, seed }, 0);
    const cwd = std.Io.Dir.cwd();
    const f = try cwd.createFile(io, p, .{ .truncate = true });
    defer f.close(io);
    try f.writePositionalAll(io, bytes, 0);
    try f.sync(io);
    var fb: [std.fs.max_path_bytes]u8 = undefined;
    const fin = try std.fmt.bufPrintSentinel(&fb, "{s}/layer{d}-{x:0>12}.bin", .{ dir, li, seed }, 0);
    try cwd.rename(p, cwd, fin, io);
}
