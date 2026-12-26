//! ZINC_TRUNK_FILE=PATH (CUDA and Vulkan, off by default): trunk matrices ready made as q6g64 rows (gpu.q6gRowBytes: 6-bit
//! codes, an f16 scale per 64), rounded by an encoder that knows what each matrix is multiplied with. They go to the card as
//! they are; matrices not in the file go up as int8. The file is safetensors: the model's tensor names, U8, [rows, row bytes],
//! and in its metadata the format's name and a sha256. The CPU keeps the model's own weights.
const std = @import("std");
const Mat = @import("mat.zig").Mat;
const Checkpoint = @import("checkpoint.zig").Checkpoint;
const diag = @import("diag.zig");
const gpu_mod = @import("gpu.zig");

pub const format = "zinc-trunk-q6g64";

const Row = struct { rows: usize, data: []const u8 };

/// By the address of the model's own weights (what a Mat of it points at).
var table: std.AutoHashMapUnmanaged(usize, Row) = .empty;
var arena: ?std.heap.ArenaAllocator = null;
/// How many matrices of each class, and their bytes (for the log).
var classes: [names.len]usize = @splat(0);
var size: usize = 0;
const names = [_][]const u8{ "gdn", "attention", "shared expert", "other" };
const parts = [_][]const u8{ ".linear_attn.", ".self_attn.", ".shared_expert." };
/// The header's hash (its sha256 in it): part of the saved states' key.
pub var id: u64 = 0;

pub fn on() bool {
    return table.count() > 0;
}

/// m's rows in the file, or null.
pub fn rowsOf(m: Mat) ?[]const u8 {
    const r = table.get(@intFromPtr(m.data.ptr)) orelse return null;
    return if (r.rows == m.rows) r.data else null;
}

pub fn close() void {
    if (arena) |*a| a.deinit();
    arena = null;
    table = .empty;
    id = 0;
    classes = @splat(0);
    size = 0;
}

/// "gdn 90, shared expert 120 (0.82 GiB)": the matrices in 6 bits, by class.
pub fn describe(w: *std.Io.Writer) !void {
    var sep: []const u8 = "";
    for (names, classes) |name, n| if (n > 0) {
        try w.print("{s}{s} {d}", .{ sep, name, n });
        sep = ", ";
    };
    try w.print(" ({d:.2} GiB)", .{@as(f64, @floatFromInt(size)) / (1 << 30)});
}

/// Map `path` for the tensors of `ckpt`; returns how many it has. Refuses a file that is not one, or not of this model: three rows
/// of each matrix must be close to the model's own.
pub fn open(io: std.Io, gpa: std.mem.Allocator, ckpt: *Checkpoint, path: []const u8) !usize {
    close();
    arena = .init(gpa);
    errdefer close();
    const a = arena.?.allocator();
    const bytes = try ckpt.mapFile(io, path);
    if (bytes.len < 8) return bad("too short", .{});
    const n = std.mem.readInt(u64, bytes[0..8], .little);
    if (n > bytes.len - 8 or n > 64 << 20) return bad("no safetensors header", .{});
    const head = bytes[8..][0..@intCast(n)];
    const data = bytes[8 + head.len ..];
    const j = std.json.parseFromSliceLeaky(std.json.Value, a, head, .{}) catch return bad("its header is not JSON", .{});
    if (j != .object) return bad("its header is no object", .{});
    const meta = j.object.get("__metadata__") orelse return bad("no metadata", .{});
    const f = if (meta == .object) meta.object.get("format") else null;
    if (f == null or f.? != .string or !std.mem.eql(u8, f.?.string, format)) return bad("its format is not {s}", .{format});
    var it = j.object.iterator();
    while (it.next()) |kv| {
        const name = kv.key_ptr.*;
        if (std.mem.eql(u8, name, "__metadata__")) continue;
        const T = struct { dtype: []const u8, shape: [2]u64, data_offsets: [2]u64 };
        const t = std.json.parseFromValueLeaky(T, a, kv.value_ptr.*, .{ .ignore_unknown_fields = true }) catch return bad("'{s}' is no matrix", .{name});
        const own = ckpt.get(name) orelse return bad("'{s}' is not in the model", .{name});
        if (own.shape.len != 2 or own.q8 or own.dtype != .bf16) return bad("'{s}' is no BF16 matrix in the model", .{name});
        const rows = own.shape[0];
        const cols = own.shape[1];
        if (cols % 64 != 0 or t.shape[0] != rows or t.shape[1] != gpu_mod.q6gRowBytes(cols, 64) or !std.mem.eql(u8, t.dtype, "U8")) return bad("'{s}' has another shape than the model's", .{name});
        const at = t.data_offsets;
        if (at[0] > at[1] or at[1] > data.len or at[1] - at[0] != t.shape[0] * t.shape[1]) return bad("'{s}' lies outside the file", .{name});
        const rb: usize = @intCast(t.shape[1]);
        const mine = data[@intCast(at[0])..@intCast(at[1])];
        const w = try a.alloc(f32, cols);
        const m: Mat = .{ .enc = .bf16, .rows = rows, .cols = cols, .data = own.data };
        for ([_]usize{ 0, rows / 2, rows - 1 }) |r| {
            m.row(r, w);
            var e: f64 = 0;
            var s: f64 = 1e-30;
            for (w, 0..) |x, c| {
                const d = x - value(mine[r * rb ..][0..rb], cols, c);
                e += d * d;
                s += x * x;
            }
            if (!(e < 0.05 * s)) return bad("'{s}' is not made from this model", .{name}); // (6 bits: about 0.002)
        }
        try table.put(a, @intFromPtr(own.data.ptr), .{ .rows = rows, .data = mine });
        size += mine.len;
        classes[
            for (parts, 0..) |p, i| {
                if (std.mem.indexOf(u8, name, p) != null) break i;
            } else parts.len
        ] += 1;
    }
    id = std.hash.Wyhash.hash(6, head);
    return table.count();
}

fn bad(comptime what: []const u8, args: anytype) error{BadTrunkFile} {
    diag.set(what, args);
    return error.BadTrunkFile;
}

/// Column c of a q6g64 row.
pub fn value(row: []const u8, cols: usize, c: usize) f32 {
    const b = row[c / 4 * 3 ..][0..3];
    const v = @as(u32, b[0]) | @as(u32, b[1]) << 8 | @as(u32, b[2]) << 16;
    const code: i6 = @bitCast(@as(u6, @truncate(v >> @intCast(6 * (c % 4)))));
    const s: f16 = @bitCast(std.mem.readInt(u16, row[cols / 4 * 3 + c / 64 * 2 ..][0..2], .little));
    return @as(f32, @floatFromInt(code)) * s;
}

const TestFile = struct {
    const rows = 64;
    const cols = 512;
    const rb = gpu_mod.q6gRowBytes(cols, 64);

    fn st(a: std.mem.Allocator, head: []const u8, data: []const u8) ![]u8 {
        const b = try a.alloc(u8, 8 + head.len + data.len);
        std.mem.writeInt(u64, b[0..8], head.len, .little);
        @memcpy(b[8..][0..head.len], head);
        @memcpy(b[8 + head.len ..], data);
        return b;
    }

    /// Model weights a hundredth off the file's: a quantizer run on them would give other codes or scales.
    fn make(a: std.mem.Allocator, dir: std.Io.Dir, io: std.Io) !struct { want: []f32, packed_rows: []u8 } {
        const raw = try a.alloc(u16, rows * cols);
        const want = try a.alloc(f32, rows * cols);
        const pk = try a.alloc(u8, rows * rb);
        @memset(pk, 0);
        var prng = std.Random.DefaultPrng.init(0x7f11e);
        const rnd = prng.random();
        for (0..rows) |r| for (0..cols / 4) |q| {
            var v: u32 = 0;
            for (0..4) |k| {
                const c = q * 4 + k;
                const code: i32 = @as(i32, @intCast(rnd.uintLessThan(u32, 64))) - 32;
                const s: f32 = 0.125 * @as(f32, if (c / 64 % 2 == 0) 1 else -0.5);
                want[r * cols + c] = @as(f32, @floatFromInt(code)) * s;
                raw[r * cols + c] = @import("../pack/safetensors.zig").f32ToBf16(want[r * cols + c] * 1.01);
                v |= @as(u32, @as(u6, @bitCast(@as(i6, @intCast(code))))) << @intCast(6 * k);
                if (c % 64 == 0) std.mem.writeInt(u16, pk[r * rb + cols / 4 * 3 + c / 64 * 2 ..][0..2], @bitCast(@as(f16, @floatCast(s))), .little);
            }
            std.mem.writeInt(u24, pk[r * rb + q * 3 ..][0..3], @intCast(v), .little);
        };
        var hb: [256]u8 = undefined;
        try dir.writeFile(io, .{ .sub_path = "model.safetensors", .data = try st(a, try std.fmt.bufPrint(&hb, "{{\"w\":{{\"dtype\":\"BF16\",\"shape\":[{d},{d}],\"data_offsets\":[0,{d}]}}}}", .{ rows, cols, rows * cols * 2 }), std.mem.sliceAsBytes(raw)) });
        return .{ .want = want, .packed_rows = pk };
    }

    fn headOf(buf: []u8, name: []const u8, fmt: []const u8, n: usize) ![]u8 {
        return std.fmt.bufPrint(buf, "{{\"__metadata__\":{{\"format\":\"{s}\"}},\"{s}\":{{\"dtype\":\"U8\",\"shape\":[{d},{d}],\"data_offsets\":[0,{d}]}}}}", .{ fmt, name, n, rb, n * rb });
    }
};

test "trunk file: its rows go to the card as they are, and files of another kind or model are refused" {
    const t = std.testing;
    const F = TestFile;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const made = try F.make(a, tmp.dir, t.io);
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var ck = try Checkpoint.openDir(t.io, t.allocator, dir);
    defer ck.deinit();
    defer close();
    const path = try std.fmt.allocPrint(a, "{s}/t.zt", .{dir});
    var hb: [512]u8 = undefined;
    // refused: another format, a tensor the model has not, too few rows, other weights
    try tmp.dir.writeFile(t.io, .{ .sub_path = "t.zt", .data = try F.st(a, try F.headOf(&hb, "w", "zinc-trunk-q4g64", F.rows), made.packed_rows) });
    try t.expectError(error.BadTrunkFile, open(t.io, t.allocator, &ck, path));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "t.zt", .data = try F.st(a, try F.headOf(&hb, "x", format, F.rows), made.packed_rows) });
    try t.expectError(error.BadTrunkFile, open(t.io, t.allocator, &ck, path));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "t.zt", .data = try F.st(a, try F.headOf(&hb, "w", format, F.rows - 1), made.packed_rows) });
    try t.expectError(error.BadTrunkFile, open(t.io, t.allocator, &ck, path));
    const other = try a.dupe(u8, made.packed_rows);
    for (other[0 .. F.cols / 4 * 3]) |*b| b.* = ~b.*;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "t.zt", .data = try F.st(a, try F.headOf(&hb, "w", format, F.rows), other) });
    try t.expectError(error.BadTrunkFile, open(t.io, t.allocator, &ck, path));
    try t.expect(!on());

    try tmp.dir.writeFile(t.io, .{ .sub_path = "t.zt", .data = try F.st(a, try F.headOf(&hb, "w", format, F.rows), made.packed_rows) });
    try t.expectEqual(1, try open(t.io, t.allocator, &ck, path));
    var lb: [96]u8 = undefined;
    var lw: std.Io.Writer = .fixed(&lb);
    try describe(&lw);
    try t.expectEqualStrings("other 1 (0.00 GiB)", lw.buffered());
    const m = try ck.mat("w", &.{ F.rows, F.cols });
    try t.expectEqualSlices(u8, made.packed_rows, rowsOf(m).?);
    for (made.want, 0..) |w, i| try t.expectEqual(w, value(made.packed_rows[i / F.cols * F.rb ..][0..F.rb], F.cols, i % F.cols));
    var part = m;
    part.rows = 8; // (a part of a matrix is not in the file)
    try t.expect(rowsOf(part) == null);

    const gpu = gpu_mod.Gpu.init(t.allocator, 0) catch return error.SkipZigTest;
    defer gpu.deinit();
    const hal = @import("../gpu/hal.zig");
    if (hal.metal or hal.hip) return @import("../testkit.zig").skip("CUDA and Vulkan only (q6 kernels)", .{});
    gpu.act8 = true;
    gpu.spec.model = &@import("descr.zig").qwen4_35b_a3b;
    try gpu.uploadQ6(m);
    try t.expect(gpu.residentQ6(m));
    const x = try a.alloc(f32, F.cols);
    for (x, 0..) |*v, i| v.* = if (i % 64 == 3) 127 else @floatFromInt(@as(i32, @intCast(i * 37 % 255)) - 127);
    const dx = try gpu.allocF32(F.cols);
    defer gpu.freeDev(dx);
    const dy = try gpu.allocF32(F.rows);
    defer gpu.freeDev(dy);
    try gpu.put(dx, x);
    try gpu.quantX(dx, F.cols);
    try gpu.mvDev(m, dx, dy);
    const y = try a.alloc(f32, F.rows);
    try gpu.get(y, dy);
    for (y, 0..) |got, r| {
        var s: f64 = 0;
        for (0..F.cols) |c| s += @as(f64, made.want[r * F.cols + c]) * x[c];
        try t.expectEqual(@as(f32, @floatCast(s)), got);
    }
}
