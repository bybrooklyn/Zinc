//! The Core ML model the Neural Engine runs for a trunk matrix, written here so that no converter is
//! needed: y = x w^T, x [1,1,n,cols] and w [1,1,rows,cols] both fp16 inputs, y [1,1,n,rows]. One model
//! a shape serves every matrix of that shape; the weights go in with the call.
const std = @import("std");

const B = struct {
    a: std.mem.Allocator,
    b: std.ArrayList(u8) = .empty,

    fn new(s: *const B) B {
        return .{ .a = s.a };
    }
    fn varint(s: *B, v: u64) !void {
        var x = v;
        while (x >= 0x80) : (x >>= 7) try s.b.append(s.a, @intCast((x & 0x7f) | 0x80));
        try s.b.append(s.a, @intCast(x));
    }
    fn int(s: *B, field: u32, v: u64) !void {
        try s.varint(@as(u64, field) << 3);
        try s.varint(v);
    }
    fn str(s: *B, field: u32, v: []const u8) !void {
        try s.varint((@as(u64, field) << 3) | 2);
        try s.varint(v.len);
        try s.b.appendSlice(s.a, v);
    }
    fn sub(s: *B, field: u32, m: B) !void {
        try s.str(field, m.b.items);
    }
    /// map<string, message> entry
    fn entry(s: *B, field: u32, key: []const u8, m: B) !void {
        var e = s.new();
        try e.str(1, key);
        try e.sub(2, m);
        try s.sub(field, e);
    }
};

const boolean = 1;
const string = 2;
const fp16 = 10;

/// ValueType of a tensor; no dims: a scalar.
fn tensorType(a: std.mem.Allocator, dtype: u64, dims: []const usize) !B {
    var t: B = .{ .a = a };
    try t.int(1, dtype);
    if (dims.len > 0) try t.int(2, dims.len);
    for (dims) |d| {
        var size = t.new();
        try size.int(1, d);
        var dim = t.new();
        try dim.sub(1, size);
        try t.sub(3, dim);
    }
    var v = t.new();
    try v.sub(1, t);
    return v;
}

fn named(name: []const u8, vt: B) !B {
    var n = vt.new();
    try n.str(1, name);
    try n.sub(2, vt);
    return n;
}

/// A constant value; TensorValue's field 3 holds bools, 4 strings.
fn scalar(a: std.mem.Allocator, dtype: u64, field: u32, bytes: []const u8) !B {
    var list: B = .{ .a = a };
    try list.str(1, bytes);
    var tensor = list.new();
    try tensor.sub(field, list);
    var imm = list.new();
    try imm.sub(1, tensor);
    var v = list.new();
    try v.sub(2, try tensorType(a, dtype, &.{}));
    try v.sub(3, imm);
    return v;
}

fn flag(a: std.mem.Allocator, block: *B, name: []const u8, on: bool) !void {
    var op: B = .{ .a = a };
    try op.str(1, "const");
    try op.sub(3, try named(name, try tensorType(a, boolean, &.{})));
    try op.entry(5, "name", try scalar(a, string, 4, name));
    try op.entry(5, "val", try scalar(a, boolean, 3, &.{@intFromBool(on)}));
    try block.sub(3, op);
}

fn arg(a: std.mem.Allocator, op: *B, param: []const u8, from: []const u8) !void {
    var binding: B = .{ .a = a };
    try binding.str(1, from);
    var m = binding.new();
    try m.sub(1, binding);
    try op.entry(2, param, m);
}

fn feature(a: std.mem.Allocator, name: []const u8, dims: [4]usize) !B {
    var shape: B = .{ .a = a };
    for (dims) |d| try shape.varint(d);
    var arr = shape.new();
    try arr.str(1, shape.b.items);
    try arr.int(2, 0x10000 | 16); // FLOAT16
    var kind = shape.new();
    try kind.sub(5, arr);
    var f = shape.new();
    try f.str(1, name);
    try f.sub(3, kind);
    return f;
}

/// model.mlmodel's bytes, in `a` (an arena: everything is left to it).
pub fn matmul(a: std.mem.Allocator, n: usize, rows: usize, cols: usize) ![]const u8 {
    const x = [4]usize{ 1, 1, n, cols };
    const w = [4]usize{ 1, 1, rows, cols };
    const y = [4]usize{ 1, 1, n, rows };

    var desc: B = .{ .a = a };
    try desc.sub(1, try feature(a, "x", x));
    try desc.sub(1, try feature(a, "w", w));
    try desc.sub(10, try feature(a, "y", y));

    var block: B = .{ .a = a };
    try block.str(2, "y");
    try flag(a, &block, "ty", true);
    try flag(a, &block, "tx", false);
    var op: B = .{ .a = a };
    try op.str(1, "matmul");
    try arg(a, &op, "x", "x");
    try arg(a, &op, "y", "w");
    try arg(a, &op, "transpose_x", "tx");
    try arg(a, &op, "transpose_y", "ty");
    try op.sub(3, try named("y", try tensorType(a, fp16, &y)));
    try op.entry(5, "name", try scalar(a, string, 4, "y"));
    try block.sub(3, op);

    var func: B = .{ .a = a };
    try func.sub(1, try named("x", try tensorType(a, fp16, &x)));
    try func.sub(1, try named("w", try tensorType(a, fp16, &w)));
    try func.str(2, "CoreML8");
    try func.entry(3, "CoreML8", block);

    var program: B = .{ .a = a };
    try program.int(1, 1);
    try program.entry(2, "main", func);

    var model: B = .{ .a = a };
    try model.int(1, 9); // macOS 15
    try model.sub(2, desc);
    try model.sub(502, program);
    return model.b.items;
}

test "the model names its inputs, its op and its sizes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const m = try matmul(arena.allocator(), 1024, 12352, 2048);
    try std.testing.expectEqualSlices(u8, &.{ 0x08, 0x09, 0x12 }, m[0..3]);
    for ([_][]const u8{ "matmul", "transpose_y", "CoreML8" }) |s| try std.testing.expect(std.mem.indexOf(u8, m, s) != null);
    try std.testing.expect(std.mem.indexOf(u8, m, &.{ 0x08, 0xc0, 0x60 }) != null); // 12352
}
