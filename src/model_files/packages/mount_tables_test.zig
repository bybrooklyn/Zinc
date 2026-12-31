//! The engram tables of a package.
const std = @import("std");
const zb = @import("build.zig");
const zv = @import("verify.zig");
const mount = @import("mount.zig");
const engine = @import("../../engine/models/qwen4/model.zig");
pub const load = @import("../../app/commands/server/load.zig");
pub const ple = @import("../../engine/engram/ple.zig");
const rowq = @import("../quantization/formats/rowq.zig");
const mount_test = @import("mount_test.zig");
pub const testing = mount_test.testing;
pub const Checkpoint = mount_test.Checkpoint;
const fixture = mount_test.fixture;
const opts = mount_test.opts;
const logits = mount_test.logits;
const pkgModel = mount_test.pkgModel;
const plePtr = mount_test.plePtr;
const meanKl = mount_test.meanKl;

test "zir load: PLE tables in q8g128/q4g32 load as rowq tables, close to BF16" {
    var f = try fixture();
    defer f.deinit();
    const io = testing.io;
    const gpa = testing.allocator;
    const a = f.arena.allocator();
    var raw = Checkpoint.init(gpa);
    defer raw.deinit();
    try raw.addSafetensors(f.st);
    var rm = try engine.Model.init(gpa, &raw, f.cfg);
    defer rm.deinit();
    try engine.bpx.attach(&rm, f.q4zb);
    const want = try logits(a, &rm);
    const rp = plePtr(&rm);
    var kl: [2]f64 = undefined;
    for ([_]rowq.Codec{ .q8g128, .q4g32 }, &kl, [_][]const u8{ "pq8", "pq4" }) |codec, *k, out| {
        var o = opts(&f, out, false); // only the PLE differs from the raw checkpoint
        o.ple_rows = codec;
        _ = try zb.build(io, gpa, &o, null);
        _ = try zv.verify(io, gpa, o.out_dir, null);
        var ck = try mount.open(io, gpa, o.out_dir);
        defer ck.deinit();
        var model = try pkgModel(&ck);
        defer model.deinit();
        const p = plePtr(&model);
        try testing.expectEqual(rp.shards.len, p.tables.len);
        try testing.expectEqual(0, p.shards.len);
        try testing.expectEqual(codec, p.tables[0].codec);
        try testing.expectEqual(rp.rows_per_shard, p.rows_per_shard);
        const got = try logits(a, &model);
        // the same rows as the raw model's tables encoded in memory: logits bit for bit
        const ts = try ple.encodeTables(gpa, rp, codec);
        defer ple.freeTables(gpa, ts);
        for (ts, p.tables) |x, y| try testing.expectEqualSlices(u8, x.data, y.data);
        rp.tables = ts;
        const enc = try logits(a, &rm);
        rp.tables = &.{};
        try testing.expectEqualSlices(f32, enc, got);
        try testing.expect(!std.mem.eql(f32, want, got));
        k.* = meanKl(want, got, rm.cfg.vocab_size);
    }
    std.debug.print("zir PLE tables, mean KL vs BF16: q8g128 {e:.3}, q4g32 {e:.3}\n", .{ kl[0], kl[1] });
    try testing.expect(kl[0] < kl[1]);
    try testing.expect(kl[0] < 1e-4 and kl[1] < 3e-2); // the bounds of ple_test's tiny-model test

    // a table of another width (here 24: twice the row bytes of 10) or a cut one is refused
    var ck = try mount.open(io, gpa, f.path("pq4"));
    defer ck.deinit();
    const sh0 = "model.language_model.layers.1.ple.ple_embedding.ngram_embedding.shard_0.weight";
    var kb: [256]u8 = undefined;
    const key = try a.dupe(u8, try ple.tableName(&kb, .q4g32, 10, sh0));
    const data = ck.files.get(key).?;
    try testing.expect(ck.files.remove(key));
    const wide = try a.dupe(u8, try ple.tableName(&kb, .q4g32, 24, sh0));
    try ck.files.put(a, wide, data[0 .. data.len - 7]); // 14 rows of 7 bytes = 7 of 14
    try testing.expectError(error.ShapeMismatch, engine.Model.init(gpa, &ck, f.cfg));
    try testing.expect(ck.files.remove(wide));
    try ck.files.put(a, key, data[0 .. data.len - 1]);
    try testing.expectError(error.ShapeMismatch, engine.Model.init(gpa, &ck, f.cfg));
}

test "zir load: q8g32 PLE with hot rows: marked rows read back exact BF16" {
    var f = try fixture();
    defer f.deinit();
    const io = testing.io;
    const gpa = testing.allocator;
    const a = f.arena.allocator();
    try f.tmp.dir.writeFile(io, .{ .sub_path = "hot.txt", .data = "hi go\nhigo hi go hi\n" });
    var o = opts(&f, "phot", false);
    o.ple_rows = .q8g32;
    o.ple_hot = 6;
    o.hot_text = f.path("hot.txt");
    _ = try zb.build(io, gpa, &o, null);
    _ = try zv.verify(io, gpa, o.out_dir, null);
    {
        var pkg = try zv.open(io, gpa, o.out_dir);
        defer pkg.deinit();
        var needs = false;
        for (pkg.manifest().requires) |r| needs = needs or std.mem.eql(u8, r, "ple.hot1");
        try testing.expect(needs);
        // hot rows without the capability: refused
        const bad = try std.mem.replaceOwned(u8, a, pkg.raw, "\"ple.hot1\"", "\"codec.raw\"");
        try testing.expectError(error.BadEntry, @import("manifest.zig").parse(gpa, bad));
    }
    var ck = try mount.open(io, gpa, o.out_dir);
    defer ck.deinit();
    var model = try pkgModel(&ck);
    defer model.deinit();
    var raw = Checkpoint.init(gpa);
    defer raw.deinit();
    try raw.addSafetensors(f.st);
    var rm = try engine.Model.init(gpa, &raw, f.cfg);
    defer rm.deinit();
    const p = plePtr(&model);
    const rp = plePtr(&rm);
    const ids_t = ck.get("model.language_model.layers.1.ple.ple_embedding.ngram_embedding.hot_ids").?;
    const n = ids_t.shape[0];
    try testing.expect(n > 0 and n <= 6);
    try testing.expectEqual(@import("../../engine/engram/ple_hot.zig").hashBytes(ids_t.data), p.tables[0].hot_id);
    try testing.expectEqual(n * 2 * p.row_dim, p.tables[0].hot.len);
    const want = try a.alloc(f32, p.row_dim);
    const got = try a.alloc(f32, p.row_dim);
    var hot_seen: usize = 0;
    for (0..rp.shards.len * rp.rows_per_shard) |r| {
        rp.shards[r / rp.rows_per_shard].row(r % rp.rows_per_shard, want);
        p.tables[r / p.rows_per_shard].row(r % p.rows_per_shard, got);
        const is_hot = for (0..n) |i| {
            if (std.mem.readInt(u32, ids_t.data[4 * i ..][0..4], .little) == r) break true;
        } else false;
        if (is_hot) {
            hot_seen += 1;
            try testing.expectEqualSlices(f32, want, got);
        } else {
            var enc: [64]u8 = undefined;
            const raw_row = enc[0..rowq.Codec.q8g32.rowBytes(p.row_dim)];
            rowq.encodeRow(.q8g32, want, raw_row);
            rowq.decodeRow(.q8g32, raw_row, want);
            try testing.expectEqualSlices(f32, want, got);
        }
    }
    try testing.expectEqual(n, hot_seen);
}

/// Every row of p through d: the mapping's bytes.
fn rowsDirect(a: std.mem.Allocator, p: *const ple.Ple, d: anytype) !void {
    const got = try a.alloc(u8, d.row_bytes);
    for (0..p.tables.len * p.rows_per_shard) |r| {
        @memset(got, 0xaa);
        try testing.expect(d.fetch(r, got));
        try testing.expectEqualSlices(u8, ple.rowBytes(p, r), got);
    }
    try testing.expectEqual(@as(u64, 0), d.fails.load(.monotonic));
}

test "zir load: a package's table rows are read directly from its shards, the same bytes" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // no direct reads there
    if (!@import("../../engine/engram/ple_direct.zig").wanted()) return error.SkipZigTest;
    var f = try fixture();
    defer f.deinit();
    const io = testing.io;
    const gpa = testing.allocator;
    const a = f.arena.allocator();
    var o = opts(&f, "pdio", true);
    o.ple_rows = .q8g32;
    _ = try zb.build(io, gpa, &o, null);
    _ = try zv.verify(io, gpa, o.out_dir, null);
    var sink: std.Io.Writer.Allocating = .init(a);
    var ck: Checkpoint = undefined;
    var model = try load.model(io, gpa, a, o.out_dir, &ck, &sink.writer);
    defer ck.deinit();
    defer model.deinit();
    const p = plePtr(&model);
    try testing.expect(p.direct != null);
    try testing.expectEqual(p.tables.len, p.parts.len);
    try testing.expect(p.tables.len > 1);
    try rowsDirect(a, p, p.direct.?);
    // the real tables fill many shards: here the second half is read from a second file
    const Part = @TypeOf(p.parts[0]);
    const two = try a.dupe(Part, p.parts);
    const copy = try a.dupeSentinel(u8, f.path("pdio-2"), 0);
    try std.Io.Dir.cwd().copyFile(two[0].path, std.Io.Dir.cwd(), copy, io, .{});
    for (two[two.len / 2 ..]) |*x| x.path = copy;
    const Direct = @TypeOf(p.direct.?.*);
    const d = try Direct.openParts(two, p.rows_per_shard, p.cache.?.row_bytes);
    defer d.close();
    try testing.expectEqual(@as(usize, 2), d.files.len);
    try rowsDirect(a, p, d);
    // a file cut short is refused, not read past its end
    two[two.len - 1].off = d.files[1].size;
    try testing.expectError(error.Mismatch, Direct.openParts(two, p.rows_per_shard, p.cache.?.row_bytes));
}
