//! Tests of sensitivity_cmd.zig.
const std = @import("std");
const engine = @import("../../../engine/models/qwen4/model.zig");
const probe = @import("sensitivity.zig");
const sensitivity_cmd = @import("sensitivity_cmd.zig");
const Candidate = sensitivity_cmd.Candidate;
const Progress = sensitivity_cmd.Progress;
const run = sensitivity_cmd.run;
const signature = sensitivity_cmd.signature;

test "tiny sensitivity screens all precisions and resumes a saved stage" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const io = t.io;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = engine.testdata.config });
    try tmp.dir.writeFile(io, .{ .sub_path = "model.safetensors", .data = engine.testdata.model });
    try tmp.dir.writeFile(io, .{
        .sub_path = "tokenizer.json",
        .data =
        \\{"model":{"type":"BPE","vocab":{"a":231,"b":101,"c":88,"d":175,"e":303,"f":257,"g":283,"h":173},"merges":[]}}
        ,
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "text.txt", .data = "abcdefghabcdefgh" });
    const dir = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path });
    const input = try std.fs.path.join(a, &.{ dir, "text.txt" });
    const result = try std.fs.path.join(a, &.{ dir, "result.json" });
    const prefix = try std.fs.path.join(a, &.{ dir, "prefix.json" });
    const args = [_][]const u8{
        "--model",        dir, "--text",    input, "--batch", "4",    "--shortlist", "1",
        "--screen-error", "2", "--threads", "2",   "--out",   result, "--tokens",    "10",
    };
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try t.expectEqual(0, try run(io, t.allocator, a, &args, &out.writer));
    const full = try tmp.dir.readFileAlloc(io, "result.json", a, .limited(1 << 20));
    const progress = try std.json.parseFromSliceLeaky(Progress, a, full, .{});
    try t.expectEqual(9, progress.screened_positions);
    const candidates = progress.shortlist.?;
    // sq4 needs 32-aligned rows; the tiny model's 48-wide groups have none, so it may be absent.
    for (probe.precisions) |precision| {
        if (precision == .sq4) continue;
        var found = false;
        for (candidates) |c| found = found or c.precision == precision;
        try t.expect(found);
    }
    for (candidates) |c| try t.expect(c.metrics.?.kl_mean > 0);
    try t.expect(progress.selection.?.passed);
    try t.expect(progress.selection.?.choices.len > 0);
    try t.expectEqual(9, progress.selection.?.measured.positions);

    var prefix_args = args;
    prefix_args[13] = prefix;
    prefix_args[15] = "5";
    try t.expectEqual(0, try run(io, t.allocator, a, &prefix_args, &out.writer));
    const prefix_bytes = try tmp.dir.readFileAlloc(io, "prefix.json", a, .limited(1 << 20));
    const done = try std.json.parseFromSliceLeaky(Progress, a, prefix_bytes, .{});
    var partial = progress;
    partial.screens = done.screens;
    partial.screened_positions = done.screened_positions;
    partial.shortlist = null;
    partial.selection = null;
    out.writer.end = 0;
    try std.json.Stringify.value(partial, .{}, &out.writer);
    try tmp.dir.writeFile(io, .{ .sub_path = "result.json", .data = out.written() });
    out.writer.end = 0;
    try t.expectEqual(0, try run(io, t.allocator, a, &args, &out.writer));
    const resumed = try tmp.dir.readFileAlloc(io, "result.json", a, .limited(1 << 20));
    try t.expectEqualStrings(full, resumed);

    var stage2 = try std.json.parseFromSliceLeaky(Progress, a, full, .{});
    stage2.selection = null;
    for (stage2.shortlist.?[1..]) |*c| c.metrics = null;
    out.writer.end = 0;
    try std.json.Stringify.value(stage2, .{}, &out.writer);
    try tmp.dir.writeFile(io, .{ .sub_path = "result.json", .data = out.written() });
    out.writer.end = 0;
    try t.expectEqual(0, try run(io, t.allocator, a, &args, &out.writer));
    const first = try std.fmt.allocPrint(a, "  1/{d} ", .{candidates.len});
    const second = try std.fmt.allocPrint(a, "  2/{d} ", .{candidates.len});
    try t.expect(std.mem.indexOf(u8, out.written(), first) == null);
    try t.expect(std.mem.indexOf(u8, out.written(), second) != null);
    const resumed_stage2 = try tmp.dir.readFileAlloc(io, "result.json", a, .limited(1 << 20));
    try t.expectEqualStrings(full, resumed_stage2);

    out.writer.end = 0;
    try t.expectEqual(0, try run(io, t.allocator, a, &args, &out.writer));
    try t.expect(std.mem.startsWith(u8, out.written(), "Combined check passed"));
}

/// The tiny model, its config, tokenizer and text in `tmp`; the arguments of a short run.
fn testArgs(io: std.Io, a: std.mem.Allocator, tmp: *std.testing.TmpDir) ![12][]const u8 {
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = engine.testdata.config });
    try tmp.dir.writeFile(io, .{ .sub_path = "model.safetensors", .data = engine.testdata.model });
    try tmp.dir.writeFile(io, .{
        .sub_path = "tokenizer.json",
        .data =
        \\{"model":{"type":"BPE","vocab":{"a":231,"b":101,"c":88,"d":175,"e":303,"f":257,"g":283,"h":173},"merges":[]}}
        ,
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "text.txt", .data = "abcdefghabcdefgh" });
    const dir = try std.fs.path.join(a, &.{ std.testing.TmpDir.parent_dir_path, &tmp.sub_path });
    return .{
        "--model", dir,                                               "--text",         try std.fs.path.join(a, &.{ dir, "text.txt" }),
        "--batch", "4",                                               "--screen-error", "2",
        "--out",   try std.fs.path.join(a, &.{ dir, "result.json" }), "--tokens",       "5",
    };
}

fn offsetIn(bytes: []const u8, t: @import("../../../engine/models/qwen4/checkpoint.zig").Tensor) usize {
    return @intFromPtr(t.data.ptr) - @intFromPtr(bytes.ptr);
}

test "a changed rank-1 tensor, unsampled row or weight file mtime invalidates saved progress" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const io = t.io;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args = try testArgs(io, a, &tmp);
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const bytes = try a.dupe(u8, engine.testdata.model);
    var ckpt = engine.Checkpoint.init(t.allocator);
    defer ckpt.deinit();
    try ckpt.addSafetensors(bytes);
    const norm = ckpt.get("model.language_model.hyper_connection_mixer.hc_norm.weight").?;
    const embed = ckpt.get("model.language_model.embed_tokens.weight").?;
    // byte 1000 of the embedding lies between 64-byte samples taken every 4379 bytes
    for ([_]?usize{ offsetIn(bytes, norm) + 7, offsetIn(bytes, embed) + 1000, null }) |at| {
        try tmp.dir.writeFile(io, .{ .sub_path = "model.safetensors", .data = engine.testdata.model });
        tmp.dir.deleteFile(io, "result.json") catch {};
        try t.expectEqual(0, try run(io, t.allocator, a, &args, &out.writer));
        if (at) |i| {
            bytes[i] ^= 1;
            try tmp.dir.writeFile(io, .{ .sub_path = "model.safetensors", .data = bytes });
            bytes[i] ^= 1;
        } else {
            // the same bytes; only the file's mtime moves
            const file = try tmp.dir.openFile(io, "model.safetensors", .{ .mode = .read_write });
            defer file.close(io);
            const stat = try file.stat(io);
            try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = stat.mtime.nanoseconds + std.time.ns_per_s } } });
        }
        try t.expectError(error.SensitivityResumeMismatch, run(io, t.allocator, a, &args, &out.writer));
    }
}

test "a candidate with non-finite output is recorded as rejected; the run and its resume go on" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const io = t.io;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args = try testArgs(io, a, &tmp);
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try t.expectEqual(0, try run(io, t.allocator, a, &args, &out.writer));
    var progress = try std.json.parseFromSliceLeaky(Progress, a, try tmp.dir.readFileAlloc(io, "result.json", a, .limited(1 << 20)), .{});

    // The output mixer zeroes hidden column 0 (its norm weight is -1, a factor 1 + w = 0), so
    // the reference never sees column 0 of lm_head, set to about 1e5 in every row. Rounded to
    // 4 bits, that value's group scale turns each small weight beside it into about +-6656: the
    // logits spread by thousands and the perplexity overflows.
    const bytes = try a.dupe(u8, engine.testdata.model);
    var ckpt = engine.Checkpoint.init(t.allocator);
    defer ckpt.deinit();
    try ckpt.addSafetensors(bytes);
    const name = "lm_head.weight";
    const w = ckpt.get(name).?;
    const norm = ckpt.get("model.language_model.hyper_connection_mixer.hc_norm.weight").?;
    for (0..4) |s| std.mem.writeInt(u16, bytes[offsetIn(bytes, norm) + 2 * 48 * s ..][0..2], 0xBF80, .little);
    for (0..320) |r| std.mem.writeInt(u16, bytes[offsetIn(bytes, w) + 2 * 48 * r ..][0..2], if (r % 2 == 0) 0x47C3 else 0x4743, .little);
    try tmp.dir.writeFile(io, .{ .sub_path = "model.safetensors", .data = bytes });
    var model_ckpt = try engine.Checkpoint.openDir(io, t.allocator, args[1]);
    progress.model_signature = try signature(io, a, args[1], &model_ckpt, engine.testdata.config);
    model_ckpt.deinit();
    var group: usize = 0;
    while (!std.mem.eql(u8, progress.names[group], name)) group += 1;
    var good = progress.shortlist.?[0];
    good.metrics = null;
    var candidates = [_]Candidate{
        .{ .group = group, .precision = .q4, .relative_rms = 0.1, .bytes_saved = (probe.Group{ .name = name, .tensor = w }).bytesSaved(.q4) },
        good,
    };
    progress.shortlist = &candidates;
    progress.selection = null;
    out.writer.end = 0;
    try std.json.Stringify.value(progress, .{}, &out.writer);
    try tmp.dir.writeFile(io, .{ .sub_path = "result.json", .data = out.written() });

    out.writer.end = 0;
    const code = try run(io, t.allocator, a, &args, &out.writer);
    const saved = try std.json.parseFromSliceLeaky(Progress, a, try tmp.dir.readFileAlloc(io, "result.json", a, .limited(1 << 20)), .{});
    try t.expect(saved.shortlist.?[0].rejected);
    // stored finite: JSON has no infinity
    try t.expectEqual(std.math.floatMax(f64), saved.shortlist.?[0].metrics.?.ppl_got);
    try t.expect(!saved.shortlist.?[1].rejected);
    try t.expect(saved.shortlist.?[1].metrics != null);
    for (saved.selection.?.choices) |c| try t.expect(c != 0);
    out.writer.end = 0;
    try t.expectEqual(code, try run(io, t.allocator, a, &args, &out.writer));
}
