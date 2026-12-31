//! zn kld and zn gate on a checkpoint without the files that hold only routed experts: the experts file says which
//! model it was made from, so references saved with every file there still fit.
const std = @import("std");
const t = std.testing;
const engine = @import("../../../engine/models/qwen4/model.zig");
const rig = @import("../../../engine/experts/loading/rot_test.zig");
const kld = @import("../make_models/kld.zig");
const gate = @import("../make_models/gate.zig");

/// A copy of a safetensors file whose header no longer lists the routed experts (spaces fill the room).
fn withoutExperts(a: std.mem.Allocator, file: []const u8) ![]u8 {
    const n: usize = @intCast(std.mem.readInt(u64, file[0..8], .little));
    var h = try std.json.parseFromSliceLeaky(std.json.Value, a, file[8..][0..n], .{});
    var gone: std.ArrayList([]const u8) = .empty;
    var it = h.object.iterator();
    while (it.next()) |kv| if (std.mem.indexOf(u8, kv.key_ptr.*, ".mlp.experts.") != null) try gone.append(a, kv.key_ptr.*);
    try t.expect(gone.items.len > 0);
    for (gone.items) |k| try t.expect(h.object.orderedRemove(k));
    const s = try std.json.Stringify.valueAlloc(a, h, .{});
    const out = try a.dupe(u8, file);
    @memset(out[8..][0..n], ' ');
    @memcpy(out[8..][0..s.len], s);
    return out;
}

test "kld and gate judge a model without its routed experts' files by references saved with them" {
    const gpa = t.allocator;
    const io = t.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try rig.wideConfig(a);
    const file = try rig.widen(a);
    var ck = engine.Checkpoint.init(gpa);
    defer ck.deinit();
    try ck.addSafetensors(file);
    var full = try engine.Model.init(gpa, &ck, cfg);
    defer full.deinit();
    const fp = engine.xfile.fingerprint(&full);
    const experts = try a.alignedAlloc(u8, .fromByteUnits(4096), engine.bpx.Layout.forModel(&full).fileBytes());
    @memset(experts, 0);
    var sink: engine.bpx.MemSink = .{ .bytes = experts };
    _ = try engine.bpx.fill(gpa, null, &full, null, false, &sink, null);
    try engine.bpx.attach(&full, experts);
    var st = try engine.State.init(gpa, &full);
    defer st.deinit();
    var ref: std.Io.Writer.Allocating = .init(gpa);
    defer ref.deinit();
    _ = try kld.save(&full, &st, &.{ 7, 231, 101, 88, 175, 303 }, fp, &ref.writer, null);

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.createDirPath(io, "model");
    try d.createDirPath(io, "refs");
    try d.writeFile(io, .{ .sub_path = "model/config.json", .data = cfg });
    try d.writeFile(io, .{ .sub_path = "model/model-00001-of-00002.safetensors", .data = try withoutExperts(a, file) });
    var index: std.Io.Writer.Allocating = .init(a);
    try index.writer.writeAll("{\"weight_map\":{");
    var it = ck.map.keyIterator();
    var i: usize = 0;
    while (it.next()) |k| : (i += 1) try index.writer.print("{s}\"{s}\":\"model-0000{d}-of-00002.safetensors\"", .{ if (i > 0) "," else "", k.*, @as(u8, if (std.mem.indexOf(u8, k.*, ".mlp.experts.") != null) 2 else 1) });
    try index.writer.writeAll("}}");
    try d.writeFile(io, .{ .sub_path = "model/model.safetensors.index.json", .data = index.written() });
    try d.writeFile(io, .{ .sub_path = "e.q4x", .data = experts });
    try d.writeFile(io, .{ .sub_path = "refs/code.logits", .data = ref.written() });
    try d.writeFile(io, .{ .sub_path = "th.json", .data = "{\"sets\":[\"code\"],\"max_ref_ppl\":1000000000000}" });
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/", .{tmp.sub_path});
    const at = struct {
        fn f(b: std.mem.Allocator, r: []const u8, s: []const u8) []const u8 {
            return std.mem.concat(b, u8, &.{ r, s }) catch @panic("OOM");
        }
    }.f;
    const common = [_][]const u8{ "--model", at(a, root, "model"), "--gpu", "off", "--threads", "2" };
    const named = common ++ [_][]const u8{ "--experts", at(a, root, "e.q4x") };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    errdefer std.debug.print("{s}\n", .{out.written()});

    try t.expectEqual(0, try kld.run(io, gpa, a, &(named ++ [_][]const u8{ "--ref", at(a, root, "refs/code.logits"), "--json", at(a, root, "k.json") }), &out.writer));
    try t.expect(std.mem.indexOf(u8, out.written(), "zn cannot check that it was made from this model") != null);
    const k = try std.json.parseFromSliceLeaky(std.json.Value, a, try d.readFileAlloc(io, "k.json", a, .limited(1 << 20)), .{});
    const kl = k.object.get("kl").?;
    try t.expect(@abs(if (kl == .integer) @as(f64, @floatFromInt(kl.integer)) else kl.float) < 1e-6); // (batched against token by token)
    try t.expectEqual(0, try gate.run(io, gpa, a, &(named ++ [_][]const u8{ "--refs", at(a, root, "refs"), "--thresholds", at(a, root, "th.json") }), &out.writer));

    // what needs the original experts says so
    out.clearRetainingCapacity();
    try t.expectEqual(4, try kld.run(io, gpa, a, &(common ++ [_][]const u8{ "--experts", "none", "--ref", at(a, root, "refs/code.logits") }), &out.writer));
    try t.expect(std.mem.indexOf(u8, out.written(), "needs every file of the checkpoint; 1 is not there") != null);
}
