const std = @import("std");
const engine = @import("model.zig");
const mtp_file = @import("mtp_file.zig");
const trunk8 = @import("../../hardware/cpu/trunk8.zig");
const t = std.testing;

/// A model with only what a head reads of it, and shapes that hold bitplane experts and an int8 matrix.
fn tiny(a: std.mem.Allocator, enc8: bool) !engine.Model {
    var parsed = try std.json.parseFromSlice(std.json.Value, a, engine.testdata.config, .{});
    const tc = parsed.value.object.getPtr("text_config").?;
    inline for (.{ .{ "hidden_size", 1024 }, .{ "moe_intermediate_size", 128 }, .{ "num_experts", 16 } }) |kv| try tc.object.put(a, kv[0], .{ .integer = kv[1] });
    var base: engine.Model = undefined;
    base.cfg = try engine.Config.parse(a, try std.json.Stringify.valueAlloc(a, parsed.value, .{}));
    const c = &base.cfg;
    c.vocab_size = 1024;
    var prng = std.Random.DefaultPrng.init(3);
    const w = try a.alloc(f32, c.vocab_size * c.hidden_size);
    for (w) |*v| v.* = prng.random().floatNorm(f32) * 0.05;
    base.embed = .{ .enc = .f32, .rows = c.vocab_size, .cols = c.hidden_size, .data = std.mem.sliceAsBytes(w) };
    base.lm_head = base.embed;
    if (enc8) {
        const rb = @import("../../hardware/cpu/mat.zig").q8RowBytes(c.hidden_size);
        const q = try a.alloc(u8, c.vocab_size * rb);
        @memset(q, 0);
        for (0..c.vocab_size) |r| @import("../../hardware/gpu.zig").quantRowQ8(w[r * c.hidden_size ..][0..c.hidden_size], q[r * rb ..][0..rb]);
        base.lm_head = .{ .enc = .q8r64, .rows = c.vocab_size, .cols = c.hidden_size, .data = q };
    }
    return base;
}

test "a small MTP head file: mapped 4-bit experts, int8 matrices, its vocabulary; drafts close to the full head's" {
    const gpa = t.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tiny(a, false);
    const c = &base.cfg;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dst = try std.fmt.allocPrint(a, "{s}/{s}/small.safetensors", .{ t.TmpDir.parent_dir_path, tmp.sub_path });
    var full = engine.Checkpoint.init(gpa);
    defer full.deinit();
    try full.addSafetensors(try @import("mtp.zig").tinyMtpFile(a, c.*));
    try t.expect(!try mtp_file.mount(&full)); // the usual head is left alone
    var ids: [100]u32 = undefined;
    for (&ids, 0..) |*x, i| x.* = @intCast(3 * i + 1);
    const size = try mtp_file.write(t.io, gpa, null, &full, c, &ids, dst);
    try t.expectEqual(size, (try tmp.dir.statFile(t.io, "small.safetensors", .{})).size);

    // a run that fails at its end leaves nothing beside what is there
    try tmp.dir.createDirPath(t.io, "taken/x");
    const taken = try std.fmt.allocPrint(a, "{s}/{s}/taken", .{ t.TmpDir.parent_dir_path, tmp.sub_path });
    if (mtp_file.write(t.io, gpa, null, &full, c, &ids, taken)) |_| return error.TestUnexpectedResult else |_| {}
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "taken.tmp", .{}));

    var small = engine.Checkpoint.init(gpa);
    defer small.deinit();
    try small.addFile(t.io, dst);
    try t.expect(try mtp_file.mount(&small));
    try t.expectEqualSlices(u32, &ids, (try @import("../../../model_files/packages/mount.zig").draftVocab(a, &small, c.vocab_size)).?);
    const x = small.get(mtp_file.experts_name).?.data;
    try t.expectEqual(0, (@intFromPtr(x.ptr) - @intFromPtr(small.mappings.items[0].ptr)) % 16384);

    var heads: [2]engine.Mtp = .{ try engine.Mtp.init(gpa, &base, &full), undefined };
    defer heads[0].deinit();
    heads[1] = try engine.Mtp.init(gpa, &base, &small);
    defer heads[1].deinit();
    try t.expect(heads[1].fc_hidden.enc == .q8r64 and heads[1].fc_hidden.cols == c.hidden_size);
    // where the file is mapped: no copy of the experts, and the steps that make copies do nothing
    try t.expect(@intFromPtr(heads[1].bp.?.gu[0].data) > @intFromPtr(x.ptr) and @intFromPtr(heads[1].bp.?.gu[0].data) < @intFromPtr(x.ptr) + x.len);
    try heads[1].quantizeExperts();
    try heads[1].bitplaneExperts(null);
    try t.expectEqual(0, heads[1].owned.items.len);
    heads[1].giveExperts();

    var prng = std.Random.DefaultPrng.init(5);
    const r = prng.random();
    const hid = try a.alloc(f32, heads[0].state.streams.len);
    var err: f64 = 0;
    var mag: f64 = 0;
    for (0..6) |pos| {
        for (hid) |*v| v.* = r.floatNorm(f32);
        const id = r.uintLessThan(u32, @intCast(c.vocab_size));
        const want = try a.dupe(f32, try heads[0].draftLogits(hid, id, pos));
        for (want, try heads[1].draftLogits(hid, id, pos)) |p, q| {
            err += @abs(p - q);
            mag += @abs(p);
        }
    }
    try t.expect(err < 0.1 * mag);
}

test "a small MTP head file that was damaged or made for another model is refused" {
    const gpa = t.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tiny(a, false);
    var full = engine.Checkpoint.init(gpa);
    defer full.deinit();
    try full.addSafetensors(try @import("mtp.zig").tinyMtpFile(a, base.cfg));
    const x = try a.alignedAlloc(u8, .@"64", 4096);
    try full.map.put(full.arena.allocator(), mtp_file.experts_name, .{ .dtype = .u8, .shape = &.{4096}, .data = x });
    try t.expectError(error.ShapeMismatch, mtp_file.layer(a, &full, &base.cfg));
    try full.map.put(full.arena.allocator(), "mtp.odd.q8r64", .{ .dtype = .u8, .shape = &.{ 1, 4096 }, .data = x });
    try t.expectError(error.InvalidCheckpoint, mtp_file.mount(&full));
}

test "a draft vocabulary read in place drafts what its copied rows draft" {
    const gpa = t.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tiny(a, true);
    var full = engine.Checkpoint.init(gpa);
    defer full.deinit();
    try full.addSafetensors(try @import("mtp.zig").tinyMtpFile(a, base.cfg));
    const pool = try engine.Pool.create(gpa, t.io, 2);
    defer pool.destroy();
    var ids: [100]u32 = undefined;
    for (&ids, 0..) |*x, i| x.* = @intCast(7 * i + 2);
    var heads: [2]engine.Mtp = undefined;
    for (&heads) |*h| h.* = try engine.Mtp.init(gpa, &base, &full);
    defer for (&heads) |*h| h.deinit();
    try heads[0].setVocab(&ids);
    defer trunk8.forced = null;
    trunk8.forced = @as(?*const trunk8.Kernels, null);
    heads[1].setPool(pool);
    try t.expect(!heads[1].setVocabInPlace(&ids)); // no int8 kernels: the copy is the faster one
    const k: trunk8.Kernels = .{ .dot = trunk8.plain };
    trunk8.forced = @as(?*const trunk8.Kernels, &k);
    try t.expect(heads[1].setVocabInPlace(&ids));
    try t.expectEqual(ids.len, heads[1].logitRows());
    var prng = std.Random.DefaultPrng.init(9);
    const hid = try a.alloc(f32, heads[0].state.streams.len);
    for (0..6) |pos| {
        for (hid) |*v| v.* = prng.random().floatNorm(f32);
        const want = try a.dupe(f32, try heads[0].draftLogits(hid, @intCast(pos), pos));
        const got = try heads[1].draftLogits(hid, @intCast(pos), pos);
        try t.expectEqual(want.len, got.len);
        var err: f64 = 0;
        var mag: f64 = 0;
        for (want, got) |p, q| {
            err += @abs(p - q);
            mag += @abs(p);
        }
        try t.expect(err < 0.05 * mag);
    }
}
