//! Tests of packer.zig.
const std = @import("std");
const qpk = @import("qpk.zig");
const safetensors = @import("safetensors.zig");
const bp2 = @import("../quantization/formats/bp2.zig");
const bp3 = @import("../quantization/formats/bp3.zig");
const q4 = @import("../quantization/formats/q4.zig");
const packer = @import("packer.zig");
const PackProfile = packer.PackProfile;
const planBudget = packer.planBudget;
const TensorClass = packer.TensorClass;
const pack_usage = packer.pack_usage;
const packBadFlag = packer.packBadFlag;
const isVisionTensor = packer.isVisionTensor;
const classifyTensor = packer.classifyTensor;
const decodeToF32 = packer.decodeToF32;
const packTensorBytes = packer.packTensorBytes;
const PackStats = packer.PackStats;
const packSingleShard = packer.packSingleShard;
const packShards = packer.packShards;

fn writeSyntheticShard(io: std.Io, alloc: std.mem.Allocator, path: []const u8, names: []const []const u8, rows: usize, cols: usize) !void {
    const n = rows * cols;
    const tensor_bytes = n * 2; // BF16
    var hdr: std.ArrayList(u8) = .empty;
    defer hdr.deinit(alloc);
    try hdr.append(alloc, '{');
    for (names, 0..) |nm, i| {
        if (i > 0) try hdr.append(alloc, ',');
        var buf: [256]u8 = undefined;
        const entry = try std.fmt.bufPrint(&buf, "\"{s}\":{{\"dtype\":\"BF16\",\"shape\":[{d},{d}],\"data_offsets\":[{d},{d}]}}", .{
            nm, rows, cols, i * tensor_bytes, (i + 1) * tensor_bytes,
        });
        try hdr.appendSlice(alloc, entry);
    }
    try hdr.append(alloc, '}');

    const total = 8 + hdr.items.len + names.len * tensor_bytes;
    const file_buf = try alloc.alloc(u8, total);
    defer alloc.free(file_buf);
    std.mem.writeInt(u64, file_buf[0..8], hdr.items.len, .little);
    @memcpy(file_buf[8 .. 8 + hdr.items.len], hdr.items);

    const payload_off = 8 + hdr.items.len;
    for (0..names.len * n) |i| {
        const f: f32 = @sin(@as(f32, @floatFromInt(i)) * 0.01) * 0.5;
        std.mem.writeInt(u16, file_buf[payload_off + i * 2 ..][0..2], safetensors.f32ToBf16(f), .little);
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = file_buf });
}

test "zn pack: multi-shard streaming pack with BP2/BP3/Q4/FP16 + shard cleanup" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // a directory of its own: test runs at the same time must not share the files
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    var b3: [128]u8 = undefined;
    const s1 = try std.fmt.bufPrint(&b1, ".zig-cache/tmp/{s}/shard_1.safetensors", .{tmp.sub_path});
    const s2 = try std.fmt.bufPrint(&b2, ".zig-cache/tmp/{s}/shard_2.safetensors", .{tmp.sub_path});
    const out_qpk = try std.fmt.bufPrint(&b3, ".zig-cache/tmp/{s}/out.qpk", .{tmp.sub_path});

    try writeSyntheticShard(io, alloc, s1, &.{
        "model.layers.0.self_attn.q_proj.weight",
        "model.layers.0.block_sparse_moe.experts.5.gate_proj.weight",
    }, 16, 128);
    try writeSyntheticShard(io, alloc, s2, &.{
        "model.layers.0.block_sparse_moe.experts.210.up_proj.weight",
        "model.layers.0.block_sparse_moe.experts.5.down_proj.weight",
    }, 16, 128);

    const prof = planBudget(32.0); // cutoff 192: exp 5 -> BP3, exp 210 -> BP2, down -> Q4, attn -> FP16
    const stats = try packShards(io, alloc, &.{ s1, s2 }, out_qpk, prof, true);
    try std.testing.expectEqual(@as(usize, 2), stats.shards_processed);
    try std.testing.expectEqual(@as(usize, 4), stats.tensors_packed);
    try std.testing.expectEqual(@as(usize, 1), stats.bp2_tensors);
    try std.testing.expectEqual(@as(usize, 1), stats.bp3_tensors);
    try std.testing.expectEqual(@as(usize, 1), stats.q4_tensors);
    try std.testing.expectEqual(@as(usize, 1), stats.fp16_tensors);

    // Verify raw shards were deleted after packing
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, s1, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, s2, .{}));

    // Verify output .qpk passes full Blake3 + XXH3 validation
    const raw_qpk = try std.Io.Dir.cwd().readFileAlloc(io, out_qpk, alloc, .limited(64 * 1024 * 1024));
    defer alloc.free(raw_qpk);
    var p = try qpk.openMem(alloc, raw_qpk, true);
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 4), p.tensors.len);
}

test "zn pack: a header length near 2^64 is refused, not wrapped" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes: [16]u8 = @splat(0);
    std.mem.writeInt(u64, bytes[0..8], std.math.maxInt(u64) - 3, .little); // 8 + it wraps to 4
    try tmp.dir.writeFile(io, .{ .sub_path = "s.safetensors", .data = &bytes });
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    const sp = try std.fmt.bufPrint(&b1, ".zig-cache/tmp/{s}/s.safetensors", .{tmp.sub_path});
    const out = try std.fmt.bufPrint(&b2, ".zig-cache/tmp/{s}/out.qpk", .{tmp.sub_path});
    var sw = try qpk.StreamWriter.init(std.testing.allocator, out);
    defer sw.deinit();
    var stats: PackStats = .{};
    try std.testing.expectError(error.InvalidSafetensors, packSingleShard(io, std.testing.allocator, &sw, sp, planBudget(32.0), &stats, false));
}

test "packer: a tensor with a zero dimension is refused, not divided by" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const hdr = "{\"model.embed_tokens.weight\":{\"dtype\":\"BF16\",\"shape\":[0,4],\"data_offsets\":[0,0]}}";
    var bytes: [8 + hdr.len]u8 = undefined;
    std.mem.writeInt(u64, bytes[0..8], hdr.len, .little);
    @memcpy(bytes[8..], hdr);
    try tmp.dir.writeFile(io, .{ .sub_path = "s.safetensors", .data = &bytes });
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    const sp = try std.fmt.bufPrint(&b1, ".zig-cache/tmp/{s}/s.safetensors", .{tmp.sub_path});
    const out = try std.fmt.bufPrint(&b2, ".zig-cache/tmp/{s}/out.qpk", .{tmp.sub_path});
    var sw = try qpk.StreamWriter.init(std.testing.allocator, out);
    defer sw.deinit();
    var stats: PackStats = .{};
    try std.testing.expectError(error.InvalidSafetensors, packSingleShard(io, std.testing.allocator, &sw, sp, planBudget(32.0), &stats, false));
}

test "pack: an unknown flag names the flag, shows usage, exits nonzero" {
    const testing = std.testing;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const code = try packBadFlag(&.{ "out.qpk", "--bogus" }, &out.writer);
    try testing.expectEqual(@as(u8, @backingInt(@import("../../config.zig").ExitCode.usage)), code.?);
    try testing.expect(std.mem.indexOf(u8, out.written(), "zn pack: unknown flag '--bogus'\n") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "usage: zn pack ") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "--delete-shards") != null);
    var out2: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out2.deinit();
    try testing.expect(try packBadFlag(&.{ "out.qpk", "a.safetensors", "--delete-shards" }, &out2.writer) == null);
}

test "pack: an output path equal to an input shard is refused and the shard survives" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b1: [128]u8 = undefined;
    const s1 = try std.fmt.bufPrint(&b1, ".zig-cache/tmp/{s}/a.safetensors", .{tmp.sub_path});
    try writeSyntheticShard(io, alloc, s1, &.{"model.layers.0.self_attn.q_proj.weight"}, 16, 128);
    const before = try std.Io.Dir.cwd().statFile(io, s1, .{});
    try std.testing.expectError(error.OutputIsShard, packShards(io, alloc, &.{s1}, s1, planBudget(32.0), false));
    try std.testing.expectError(error.OutputIsShard, packShards(io, alloc, &.{}, s1, planBudget(32.0), false));
    const after = try std.Io.Dir.cwd().statFile(io, s1, .{});
    try std.testing.expectEqual(before.size, after.size);
}

test "pack: a non-float tensor is refused, not packed as zeros" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    const s1 = try std.fmt.bufPrint(&b1, ".zig-cache/tmp/{s}/a.safetensors", .{tmp.sub_path});
    const out = try std.fmt.bufPrint(&b2, ".zig-cache/tmp/{s}/o.qpk", .{tmp.sub_path});
    const hdr = "{\"w\":{\"dtype\":\"I32\",\"shape\":[1,128],\"data_offsets\":[0,512]}}";
    var buf: [8 + hdr.len + 512]u8 = @splat(7);
    std.mem.writeInt(u64, buf[0..8], hdr.len, .little);
    @memcpy(buf[8..][0..hdr.len], hdr);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = s1, .data = &buf });
    try std.testing.expectError(error.UnsupportedDtype, packShards(io, alloc, &.{s1}, out, planBudget(32.0), false));
}

test "pack: an unsupported tensor in the last shard is found before any shard is packed or deleted" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    var b3: [128]u8 = undefined;
    const s1 = try std.fmt.bufPrint(&b1, ".zig-cache/tmp/{s}/a.safetensors", .{tmp.sub_path});
    const s2 = try std.fmt.bufPrint(&b2, ".zig-cache/tmp/{s}/b.safetensors", .{tmp.sub_path});
    const out = try std.fmt.bufPrint(&b3, ".zig-cache/tmp/{s}/o.qpk", .{tmp.sub_path});
    try writeSyntheticShard(io, alloc, s1, &.{"model.layers.0.self_attn.q_proj.weight"}, 16, 128);
    const hdr = "{\"w\":{\"dtype\":\"I32\",\"shape\":[1,128],\"data_offsets\":[0,512]}}";
    var buf: [8 + hdr.len + 512]u8 = @splat(7);
    std.mem.writeInt(u64, buf[0..8], hdr.len, .little);
    @memcpy(buf[8..][0..hdr.len], hdr);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = s2, .data = &buf });
    try std.testing.expectError(error.UnsupportedDtype, packShards(io, alloc, &.{ s1, s2 }, out, planBudget(32.0), true));
    _ = try std.Io.Dir.cwd().statFile(io, s1, .{}); // still there
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, out, .{}));
}

test "packer: budget cutoffs, tensor classification, and vision edges" {
    // planBudget thresholds are strict `<`: exactly 20 / 44 GiB step up.
    try std.testing.expectEqual(@as(usize, 112), planBudget(-1).bp2_expert_cutoff);
    try std.testing.expectEqual(@as(usize, 112), planBudget(0).bp2_expert_cutoff);
    try std.testing.expectEqual(@as(usize, 112), planBudget(19.999).bp2_expert_cutoff);
    try std.testing.expectEqual(@as(usize, 192), planBudget(20.0).bp2_expert_cutoff);
    try std.testing.expectEqualStrings("balanced-32G (25% BP2 cold tail)", planBudget(20.0).label);
    try std.testing.expectEqual(@as(usize, 192), planBudget(43.999).bp2_expert_cutoff);
    try std.testing.expectEqual(@as(usize, 256), planBudget(44.0).bp2_expert_cutoff);
    try std.testing.expectEqual(@as(usize, 256), planBudget(1e9).bp2_expert_cutoff);

    const prof = planBudget(32.0); // cutoff 192
    const e = "model.layers.0.block_sparse_moe.experts.";
    try std.testing.expectEqual(TensorClass.expert_bp3, classifyTensor(e ++ "191.gate_proj.weight", prof));
    try std.testing.expectEqual(TensorClass.expert_bp2, classifyTensor(e ++ "192.gate_proj.weight", prof));
    try std.testing.expectEqual(TensorClass.expert_bp3, classifyTensor(e ++ "0.up_proj.weight", prof));
    try std.testing.expectEqual(TensorClass.expert_q4, classifyTensor(e ++ "192.down_proj.weight", prof));
    try std.testing.expectEqual(TensorClass.expert_q4, classifyTensor(e ++ "0.down_proj.weight", prof));
    // PLE/engram wins over expert classification (checked first).
    try std.testing.expectEqual(TensorClass.ple_i8, classifyTensor("model.ngram_embedding.shard_3.weight", prof));
    try std.testing.expectEqual(TensorClass.ple_i8, classifyTensor("x.ple.y", prof));
    try std.testing.expectEqual(TensorClass.ple_i8, classifyTensor("x.engram.0.experts.5.gate_proj.weight", prof));
    // Anything else, including malformed expert indices, parses to fp16.
    try std.testing.expectEqual(TensorClass.high_prec_fp16, classifyTensor("model.layers.0.self_attn.q_proj.weight", prof));
    try std.testing.expectEqual(TensorClass.high_prec_fp16, classifyTensor(e ++ "abc.gate_proj.weight", prof));
    try std.testing.expectEqual(TensorClass.high_prec_fp16, classifyTensor("m.experts.5", prof)); // no trailing dot
    try std.testing.expectEqual(TensorClass.high_prec_fp16, classifyTensor(e ++ "99999999999999999999999999999999.gate_proj.weight", prof));
    try std.testing.expectEqual(TensorClass.high_prec_fp16, classifyTensor("experts.5.gate_proj.weight", prof)); // no leading dot

    try std.testing.expect(isVisionTensor("model.visual.blocks.0.weight"));
    try std.testing.expect(isVisionTensor("visual.x"));
    try std.testing.expect(isVisionTensor("a.vision_tower.b"));
    try std.testing.expect(!isVisionTensor(""));
    try std.testing.expect(!isVisionTensor("model.visualx.y"));
    try std.testing.expect(!isVisionTensor("xvisual.y"));
    try std.testing.expect(!isVisionTensor("model.layers.0.self_attn.q_proj.weight"));
}

test "pack: help, single dash, first-bad-flag wins, and exact --delete-shards only" {
    const testing = std.testing;
    const ok = @as(u8, @backingInt(@import("../../config.zig").ExitCode.ok));
    const usage_code = @as(u8, @backingInt(@import("../../config.zig").ExitCode.usage));

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expect(try packBadFlag(&.{ "out.qpk", "-" }, &out.writer) == null);
    try testing.expect(try packBadFlag(&.{""}, &out.writer) == null);
    try testing.expectEqual(@as(usize, 0), out.written().len);

    for ([_][]const u8{ "--help", "-h" }) |h| {
        var o: std.Io.Writer.Allocating = .init(testing.allocator);
        defer o.deinit();
        try testing.expectEqual(ok, (try packBadFlag(&.{h}, &o.writer)).?);
        try testing.expectEqualStrings(pack_usage, o.written());
    }

    var out2: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out2.deinit();
    try testing.expectEqual(usage_code, (try packBadFlag(&.{ "--bogus", "--zzz" }, &out2.writer)).?);
    try testing.expect(std.mem.indexOf(u8, out2.written(), "unknown flag '--bogus'") != null);
    try testing.expect(std.mem.indexOf(u8, out2.written(), "--zzz") == null);

    var out3: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out3.deinit();
    try testing.expectEqual(usage_code, (try packBadFlag(&.{"--delete-shards=x"}, &out3.writer)).?);
    var out4: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out4.deinit();
    try testing.expectEqual(usage_code, (try packBadFlag(&.{ "s", "--delete-shards", "--nope" }, &out4.writer)).?);
    try testing.expect(std.mem.indexOf(u8, out4.written(), "unknown flag '--nope'") != null);
}

test "packer: packTensorBytes PLE/FP16 bytes and decodeToF32 branches" {
    const alloc = std.testing.allocator;
    // PLE row 0: amax 127 -> scale 1, round(63.5) ties to even = 64.
    // PLE row 1: all zero -> stored scale 1, quantized zeros.
    const wf = [_]f32{ 0, 63.5, -127, 127, 0, 0, 0, 0 };
    const ple = try packTensorBytes(alloc, &wf, 2, 4, .ple_i8);
    defer alloc.free(ple.bytes);
    try std.testing.expectEqual(qpk.Layout.bf16, ple.layout);
    try std.testing.expectEqual(@as(u8, 8), ple.bits);
    try std.testing.expectEqual(qpk.ScaleDtype.fp32, ple.scale);
    try std.testing.expectEqual(@as(u32, 4), ple.group);
    try std.testing.expectEqual(@as(usize, 16), ple.bytes.len);
    const qi: []const i8 = @ptrCast(ple.bytes[0..8]);
    try std.testing.expectEqualSlices(i8, &.{ 0, 64, -127, 127, 0, 0, 0, 0 }, qi);
    const sc: []const f32 = @alignCast(std.mem.bytesAsSlice(f32, ple.bytes[8..16]));
    try std.testing.expectEqual(@as(f32, 1.0), sc[0]);
    try std.testing.expectEqual(@as(f32, 1.0), sc[1]);

    // amax 254 -> scale 2; values at/below 1e-8 take the zero-row path (scale 1, q 0).
    const wf2 = [_]f32{ 254, -127 };
    const ple2 = try packTensorBytes(alloc, &wf2, 1, 2, .ple_i8);
    defer alloc.free(ple2.bytes);
    const qi2: []const i8 = @ptrCast(ple2.bytes[0..2]);
    try std.testing.expectEqualSlices(i8, &.{ 127, -64 }, qi2);
    const wf3 = [_]f32{ 1e-9, -1e-9 };
    const ple3 = try packTensorBytes(alloc, &wf3, 1, 2, .ple_i8);
    defer alloc.free(ple3.bytes);
    const qi3: []const i8 = @ptrCast(ple3.bytes[0..2]);
    try std.testing.expectEqualSlices(i8, &.{ 0, 0 }, qi3);

    const hp = try packTensorBytes(alloc, &.{ 1, -2, 0.5, 0 }, 1, 4, .high_prec_fp16);
    defer alloc.free(hp.bytes);
    try std.testing.expectEqual(qpk.Layout.fp16, hp.layout);
    try std.testing.expectEqual(qpk.ScaleDtype.none, hp.scale);
    try std.testing.expectEqual(@as(u32, 0), hp.group);
    const hu: []const u16 = @alignCast(std.mem.bytesAsSlice(u16, hp.bytes));
    try std.testing.expectEqualSlices(u16, &.{ 0x3C00, 0xC000, 0x3800, 0 }, hu);

    // Quantized expert layouts: exact byte counts and deterministic output.
    var big: [16 * 128]f32 = undefined;
    for (&big, 0..) |*v, i| v.* = @sin(@as(f32, @floatFromInt(i)) * 0.01) * 0.5;
    const bp2p = try packTensorBytes(alloc, &big, 16, 128, .expert_bp2);
    defer alloc.free(bp2p.bytes);
    try std.testing.expectEqual(qpk.Layout.bp2, bp2p.layout);
    try std.testing.expectEqual(@as(usize, bp2.planesBytes(16, 128) + bp2.scalesCount(16, 128) * 2), bp2p.bytes.len);
    const bp2p2 = try packTensorBytes(alloc, &big, 16, 128, .expert_bp2);
    defer alloc.free(bp2p2.bytes);
    try std.testing.expectEqualSlices(u8, bp2p.bytes, bp2p2.bytes);
    const bp3p = try packTensorBytes(alloc, &big, 16, 128, .expert_bp3);
    defer alloc.free(bp3p.bytes);
    try std.testing.expectEqual(qpk.Layout.bp3, bp3p.layout);
    try std.testing.expectEqual(@as(usize, bp3.planesBytes(16, 128) + bp3.scalesCount(16, 128) * 2), bp3p.bytes.len);
    const q4p = try packTensorBytes(alloc, &big, 16, 128, .expert_q4);
    defer alloc.free(q4p.bytes);
    try std.testing.expectEqual(qpk.Layout.nibble4, q4p.layout);
    try std.testing.expectEqual(@as(usize, q4.dataBytes(16, 128) + q4.scalesCount(16, 128) * 2), q4p.bytes.len);

    // decodeToF32: bf16/f16/f32 decode; unsupported dtype yields zeros; n=0 is empty.
    var hb = [_]u16{ safetensors.f32ToBf16(1.5), safetensors.f32ToBf16(-0.25) };
    const db = try decodeToF32(alloc, std.mem.sliceAsBytes(&hb), .bf16, 2);
    defer alloc.free(db);
    try std.testing.expectEqualSlices(f32, &.{ 1.5, -0.25 }, db);
    var hf = [_]u16{ 0x3C00, 0xC000, 0x3800 };
    const df = try decodeToF32(alloc, std.mem.sliceAsBytes(&hf), .f16, 3);
    defer alloc.free(df);
    try std.testing.expectEqualSlices(f32, &.{ 1, -2, 0.5 }, df);
    const src32 = [_]f32{ 3.25, -7 };
    const d32 = try decodeToF32(alloc, std.mem.sliceAsBytes(&src32), .f32, 2);
    defer alloc.free(d32);
    try std.testing.expectEqualSlices(f32, &.{ 3.25, -7 }, d32);
    try std.testing.expectError(error.UnsupportedDtype, decodeToF32(alloc, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 }, .i32, 3));
    const d0 = try decodeToF32(alloc, &.{}, .bf16, 0);
    defer alloc.free(d0);
    try std.testing.expectEqual(@as(usize, 0), d0.len);
}

/// The tensor of that name (tests).
fn findTensor(pk: *const qpk.Pack, name: []const u8) ?usize {
    for (pk.tensors, 0..) |*d, i| if (std.mem.eql(u8, d.nameSlice(), name)) return i;
    return null;
}

test "packer: fused 3D MoE experts split per expert; vision tensor skipped" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    const sp = try std.fmt.bufPrint(&b1, ".zig-cache/tmp/{s}/fused.safetensors", .{tmp.sub_path});
    const out = try std.fmt.bufPrint(&b2, ".zig-cache/tmp/{s}/fused.qpk", .{tmp.sub_path});

    // BF16: gate_up [2,32,16] (2 experts x gate/up halves), down [2,16,16], then a vision tensor.
    var hb: [512]u8 = undefined;
    const hdr = try std.fmt.bufPrint(&hb, "{{\"model.language_model.layers.3.mlp.experts.gate_up_proj\":{{\"dtype\":\"BF16\",\"shape\":[2,32,16],\"data_offsets\":[0,2048]}},\"model.language_model.layers.3.mlp.experts.down_proj\":{{\"dtype\":\"BF16\",\"shape\":[2,16,16],\"data_offsets\":[2048,3072]}},\"model.visual.blocks.0.weight\":{{\"dtype\":\"BF16\",\"shape\":[16,128],\"data_offsets\":[3072,7168]}}}}", .{});
    const file_buf = try alloc.alloc(u8, 8 + hdr.len + 7168);
    defer alloc.free(file_buf);
    std.mem.writeInt(u64, file_buf[0..8], hdr.len, .little);
    @memcpy(file_buf[8 .. 8 + hdr.len], hdr);
    const poff = 8 + hdr.len;
    for (0..3584) |i| std.mem.writeInt(u16, file_buf[poff + i * 2 ..][0..2], safetensors.f32ToBf16(@sin(@as(f32, @floatFromInt(i)) * 0.01) * 0.5), .little);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sp, .data = file_buf });

    const prof = PackProfile{ .bp2_expert_cutoff = 1, .label = "t" }; // e0 BP3, e1 BP2
    const stats = try packShards(io, alloc, &.{sp}, out, prof, false);
    try std.testing.expectEqual(@as(usize, 1), stats.shards_processed);
    try std.testing.expectEqual(@as(usize, 6), stats.tensors_packed);
    try std.testing.expectEqual(@as(usize, 2), stats.bp3_tensors);
    try std.testing.expectEqual(@as(usize, 2), stats.bp2_tensors);
    try std.testing.expectEqual(@as(usize, 2), stats.q4_tensors);
    try std.testing.expectEqual(@as(usize, 0), stats.fp16_tensors);

    const raw = try std.Io.Dir.cwd().readFileAlloc(io, out, alloc, .limited(64 * 1024 * 1024));
    defer alloc.free(raw);
    var pk = try qpk.openMem(alloc, raw, true);
    defer pk.deinit();
    try std.testing.expectEqual(@as(usize, 6), pk.tensors.len);
    const g0 = findTensor(&pk, "L3.e0.gate") orelse return error.TestUnexpectedResult;
    const g1 = findTensor(&pk, "L3.e1.gate") orelse return error.TestUnexpectedResult;
    const d1 = findTensor(&pk, "L3.e1.down") orelse return error.TestUnexpectedResult;
    try std.testing.expect(findTensor(&pk, "L3.e0.up") != null);
    try std.testing.expectEqual(@backingInt(qpk.Layout.bp3), pk.tensors[g0].layout);
    try std.testing.expectEqual(@backingInt(qpk.Layout.bp2), pk.tensors[g1].layout);
    try std.testing.expectEqual(@backingInt(qpk.Layout.nibble4), pk.tensors[d1].layout);
    try std.testing.expectEqual(@as(u32, 16), pk.tensors[g0].rows);
    try std.testing.expectEqual(@as(u32, 16), pk.tensors[g0].cols);
}

test "packer: tiny shard refused; vision-only shard packs empty; narrow expert falls back to fp16" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var bufs: [6][128]u8 = undefined;
    const tiny = try std.fmt.bufPrint(&bufs[0], ".zig-cache/tmp/{s}/tiny.safetensors", .{tmp.sub_path});
    const out0 = try std.fmt.bufPrint(&bufs[1], ".zig-cache/tmp/{s}/tiny.qpk", .{tmp.sub_path});
    try tmp.dir.writeFile(io, .{ .sub_path = "tiny.safetensors", .data = &.{ 1, 2, 3 } });
    {
        var sw = try qpk.StreamWriter.init(alloc, out0);
        defer sw.deinit();
        var stats: PackStats = .{};
        try std.testing.expectError(error.InvalidSafetensors, packSingleShard(io, alloc, &sw, tiny, planBudget(32.0), &stats, false));
        try std.testing.expectEqual(@as(usize, 0), stats.shards_processed);
    }

    const vis = try std.fmt.bufPrint(&bufs[2], ".zig-cache/tmp/{s}/vis.safetensors", .{tmp.sub_path});
    const out1 = try std.fmt.bufPrint(&bufs[3], ".zig-cache/tmp/{s}/vis.qpk", .{tmp.sub_path});
    try writeSyntheticShard(io, alloc, vis, &.{"model.visual.blocks.0.attn.q_proj.weight"}, 16, 128);
    const st1 = try packShards(io, alloc, &.{vis}, out1, planBudget(32.0), false);
    try std.testing.expectEqual(@as(usize, 1), st1.shards_processed);
    try std.testing.expectEqual(@as(usize, 0), st1.tensors_packed);
    const raw1 = try std.Io.Dir.cwd().readFileAlloc(io, out1, alloc, .limited(64 * 1024 * 1024));
    defer alloc.free(raw1);
    var pk1 = try qpk.openMem(alloc, raw1, true);
    defer pk1.deinit();
    try std.testing.expectEqual(@as(usize, 0), pk1.tensors.len);

    const narrow = try std.fmt.bufPrint(&bufs[4], ".zig-cache/tmp/{s}/narrow.safetensors", .{tmp.sub_path});
    const out2 = try std.fmt.bufPrint(&bufs[5], ".zig-cache/tmp/{s}/narrow.qpk", .{tmp.sub_path});
    try writeSyntheticShard(io, alloc, narrow, &.{"model.layers.0.block_sparse_moe.experts.250.gate_proj.weight"}, 16, 64);
    const st2 = try packShards(io, alloc, &.{narrow}, out2, planBudget(32.0), false);
    try std.testing.expectEqual(@as(usize, 1), st2.fp16_tensors); // cols < 128: classify not consulted
    try std.testing.expectEqual(@as(usize, 0), st2.bp2_tensors);
}
