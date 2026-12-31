//! A small MTP head file, for a machine that drafts on the processor with little memory: the routed
//! experts as 4-bit rows and the big dense matrices as int8, a quarter of the BF16 head's size, all
//! used where the file is mapped (nothing of it is copied, so the system may drop what is not used).
//! It is a safetensors file: the experts first, on a page of their own, the draft vocabulary inside.
const std = @import("std");
const Checkpoint = @import("checkpoint.zig").Checkpoint;
const Config = @import("config.zig").Config;
const Moe = @import("../../experts/choosing/moe.zig").Moe;
const Pool = @import("../../hardware/cpu/pool.zig").Pool;
const Mat = @import("../../hardware/cpu/mat.zig").Mat;
const mat = @import("../../hardware/cpu/mat.zig");
const mtp_x = @import("mtp_x.zig");
const trunk8 = @import("../../hardware/cpu/trunk8.zig");
const bpx = @import("../../experts/loading/bpx.zig");

pub const experts_name = "mtp.experts_q4";
pub const vocab_name = "mtp.draft_vocab"; // (a package's name for it too)
const q8_suffix = ".q8r64"; // an int8 matrix: shape [rows, bytes a row]
const page = 16384; // an M4's; x86 has 4096
const prefix = "mtp.layers.0.mlp.experts.";

/// Make a small file's tensors look as the engine wants them. False: another kind of head, left alone.
pub fn mount(ck: *Checkpoint) !bool {
    const x = ck.get(experts_name) orelse return false;
    const a = ck.arena.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    var it = ck.map.keyIterator();
    while (it.next()) |k| if (std.mem.endsWith(u8, k.*, q8_suffix)) try names.append(a, k.*);
    for (names.items) |n| {
        const t = ck.map.get(n).?;
        // a row of c columns is c + c / 32 bytes (c whole 512s: no padding), checked by its way back
        if (t.dtype != .u8 or t.shape.len != 2) return error.InvalidCheckpoint;
        const cols = t.shape[1] / 33 * 32;
        if (cols == 0 or cols % 512 != 0 or mat.q8RowBytes(cols) != t.shape[1]) return error.InvalidCheckpoint;
        const g = try ck.map.getOrPut(a, n[0 .. n.len - q8_suffix.len]);
        if (g.found_existing) return error.InvalidCheckpoint;
        g.value_ptr.* = .{ .dtype = .u8, .shape = try a.dupe(usize, &.{ t.shape[0], cols }), .data = t.data, .q8 = true };
    }
    ck.experts = .{ .bytes = x.data, .fingerprint = 0 }; // (the loader's sign that BF16 experts are not there)
    return true;
}

/// The mapped experts as the decoder's one layer.
pub fn layer(a: std.mem.Allocator, ck: *const Checkpoint, c: *const Config) !bpx.Layer {
    const x = ck.get(experts_name) orelse return error.MissingTensor;
    const l = mtp_x.layout(c);
    if (!l.ok() or x.data.len != l.fileBytes()) return error.ShapeMismatch;
    if (@intFromPtr(x.data.ptr) % 64 != 0) return error.InvalidCheckpoint; // (moved by another tool)
    return bpx.layerAt(a, x.data, l, 0, null);
}

/// Whether a matrix goes in as int8: those the int8 kernels take (trunk8.takes, whatever this machine has).
fn asInt8(shape: []const usize) bool {
    return shape.len == 2 and shape[1] % 512 == 0 and shape[1] <= trunk8.max_cols and shape[0] * shape[1] >= trunk8.min_size;
}

const Part = struct { name: []const u8, out: []const u8, dtype: []const u8, shape: []const usize, bytes: usize };

/// Write `ck` (a BF16 head for `c`) as a small file with draft vocabulary `ids`; returns its size.
/// Written beside dst and renamed at the end: a stopped run leaves no half file under the name.
pub fn write(io: std.Io, gpa: std.mem.Allocator, pool: ?*Pool, ck: *const Checkpoint, c: *const Config, ids: []const u32, dst: []const u8) !u64 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var moe: Moe = undefined; // (build reads these two)
    moe.gate_up = try ck.mat(prefix ++ "gate_up_proj", &.{ c.num_experts, 2 * c.moe_inter, c.hidden_size });
    moe.down = try ck.mat(prefix ++ "down_proj", &.{ c.num_experts, c.hidden_size, c.moe_inter });

    var parts: std.ArrayList(Part) = .empty;
    const x_bytes = mtp_x.layout(c).fileBytes();
    try parts.append(a, .{ .name = "", .out = experts_name, .dtype = "U8", .shape = try a.dupe(usize, &.{x_bytes}), .bytes = x_bytes });
    var names: std.ArrayList([]const u8) = .empty;
    var it = ck.map.keyIterator();
    while (it.next()) |k| if (std.mem.startsWith(u8, k.*, "mtp.") and !std.mem.startsWith(u8, k.*, prefix) and !std.mem.eql(u8, k.*, vocab_name)) try names.append(a, k.*);
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    for (names.items) |n| {
        const t = ck.get(n).?;
        if (t.dtype != .bf16) return error.UnsupportedDtype;
        if (!asInt8(t.shape)) continue;
        const rb = mat.q8RowBytes(t.shape[1]);
        try parts.append(a, .{ .name = n, .out = try std.fmt.allocPrint(a, "{s}" ++ q8_suffix, .{n}), .dtype = "U8", .shape = try a.dupe(usize, &.{ t.shape[0], rb }), .bytes = t.shape[0] * rb });
    }
    try parts.append(a, .{ .name = "", .out = vocab_name, .dtype = "I32", .shape = try a.dupe(usize, &.{ids.len}), .bytes = 4 * ids.len });
    for (names.items) |n| {
        const t = ck.get(n).?;
        if (!asInt8(t.shape)) try parts.append(a, .{ .name = n, .out = n, .dtype = "BF16", .shape = t.shape, .bytes = t.data.len });
    }

    var head: std.Io.Writer.Allocating = .init(a);
    var at: u64 = 0;
    for (parts.items, 0..) |p, i| {
        try head.writer.print("{s}\"{s}\":{{\"dtype\":\"{s}\",\"shape\":", .{ if (i == 0) "{" else ",", p.out, p.dtype });
        try std.json.Stringify.value(p.shape, .{}, &head.writer);
        try head.writer.print(",\"data_offsets\":[{d},{d}]}}", .{ at, at + p.bytes });
        at += p.bytes;
    }
    try head.writer.writeByte('}');
    const start = std.mem.alignForward(usize, 8 + head.written().len, page);

    const cwd = std.Io.Dir.cwd();
    const tmp = try std.fmt.allocPrint(a, "{s}.tmp", .{dst});
    errdefer cwd.deleteFile(io, tmp) catch {};
    {
        const f = try cwd.createFile(io, tmp, .{ .truncate = true });
        defer f.close(io);
        var buf: [1 << 16]u8 = undefined;
        var fw = f.writer(io, &buf);
        const w = &fw.interface;
        try w.writeInt(u64, start - 8, .little);
        try w.writeAll(head.written());
        try w.splatByteAll(' ', start - 8 - head.written().len);
        {
            const x = try mtp_x.build(gpa, pool, &moe, c, null);
            defer gpa.free(x);
            try w.writeAll(x);
        }
        for (parts.items[1..]) |p| {
            if (std.mem.eql(u8, p.out, vocab_name)) {
                for (ids) |t| try w.writeInt(u32, t, .little);
            } else if (std.mem.endsWith(u8, p.out, q8_suffix)) {
                const t = ck.get(p.name).?;
                try int8(a, w, .{ .enc = .bf16, .rows = t.shape[0], .cols = t.shape[1], .data = t.data });
            } else try w.writeAll(ck.get(p.name).?.data);
        }
        try w.flush();
        try f.sync(io); // the rename must not publish a file whose data is still on its way to the disk
    }
    try cwd.rename(tmp, cwd, dst, io);
    return start + at;
}

fn int8(a: std.mem.Allocator, w: *std.Io.Writer, m: Mat) !void {
    const row = try a.alloc(f32, m.cols);
    const out = try a.alloc(u8, mat.q8RowBytes(m.cols));
    for (0..m.rows) |r| {
        m.row(r, row);
        @memset(out, 0);
        @import("../../hardware/gpu.zig").quantRowQ8(row, out);
        try w.writeAll(out);
    }
}

test {
    _ = @import("mtp_file_test.zig");
}
