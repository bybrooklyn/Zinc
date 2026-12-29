//! Tests of gen.zig.
const debug_env = @import("debug_env");
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const engine = @import("../../../engine/models/qwen4/model.zig");
const bpe = @import("../../../engine/tokenizer/bpe.zig");
const gen = @import("gen.zig");
const run = gen.run;
const runWith = gen.runWith;
const DFlash = gen.DFlash;
const vocabFor = gen.vocabFor;

test "gen: --help prints usage and returns 0" {
    const testing = std.testing;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(@as(u8, 0), try run(testing.io, testing.allocator, &.{"--help"}, &out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "usage: zn gen ") != null);
}

const c_env = struct { // namespaced: another test in this file declares its own setenv
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
};

test "gen: bad --max-tokens, missing --prompt-file and huge --ctx name the flag/path" {
    const testing = std.testing;
    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try testing.expectEqual(@as(u8, 1), try run(testing.io, testing.allocator, &.{ "--max-tokens", "abc" }, &out.writer));
        try testing.expect(std.mem.indexOf(u8, out.written(), "--max-tokens") != null);
    }
    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try testing.expectEqual(@as(u8, 1), try run(testing.io, testing.allocator, &.{ "--prompt-file", "/nonexistent/p" }, &out.writer));
        try testing.expect(std.mem.indexOf(u8, out.written(), "/nonexistent/p") != null);
    }
    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try testing.expectEqual(@as(u8, 1), try run(testing.io, testing.allocator, &.{ "--ctx", "99999999999" }, &out.writer));
    }
}

test "gen: an unknown flag names the flag, shows usage, exits nonzero" {
    const testing = std.testing;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const code = try run(testing.io, testing.allocator, &.{ "--model", "x", "--prompt", "hi", "-n", "160" }, &out.writer);
    try testing.expectEqual(@as(u8, 1), code);
    try testing.expect(std.mem.indexOf(u8, out.written(), "zn gen: unknown flag '-n'\n") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "usage: zn gen ") != null);
}

test "gen: the tiny fixture dir generates tokens (tokenizer.json ships with it)" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const td = @import("../../../tests/testdata.zig");
    var tok = try bpe.Tokenizer.loadHuggingFaceJson(gpa, td.tokenizer);
    defer tok.deinit();
    const ids = try tok.encode(gpa, "hi");
    defer gpa.free(ids);
    try testing.expectEqualSlices(u32, &.{ 104, 105 }, ids); // 'h','i' keep their byte ids

    // Like the other gen tests: write the embedded fixture to a tmp dir (no cwd-relative path).
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = td.config });
    try tmp.dir.writeFile(io, .{ .sub_path = "model.safetensors", .data = td.model });
    try tmp.dir.writeFile(io, .{ .sub_path = "tokenizer.json", .data = td.tokenizer });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const args = [_][]const u8{ "--model", path, "--prompt", "hi", "--gpu", "off", "--experts", "none", "--threads", "1", "--no-ascii-only", "--max-tokens", "4", "--spec", "0" };
    try testing.expectEqual(@as(u8, 0), try run(io, gpa, &args, &out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "prompt tokens") != null);
}

test "gen defaults to lookup drafts and --spec 0 preserves plain greedy output" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const testdata = @import("../../../tests/testdata.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = testdata.config });
    try tmp.dir.writeFile(io, .{ .sub_path = "model.safetensors", .data = testdata.model });

    // The checkpoint has no tokenizer. Give each token a distinct spelling.
    var tokenizer: std.Io.Writer.Allocating = .init(gpa);
    defer tokenizer.deinit();
    try tokenizer.writer.writeAll("{\"model\":{\"vocab\":{\"g\":103");
    for (0..320) |id| {
        if (id != 103) try tokenizer.writer.print(",\"\\u{x:0>4}\":{d}", .{ 0x4e00 + id, id });
    }
    try tokenizer.writer.writeAll("},\"merges\":[]}}");
    try tmp.dir.writeFile(io, .{ .sub_path = "tokenizer.json", .data = tokenizer.written() });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    const prompt = "gggggggggggggggggggggggggggggggggggggggggggggggggggggggggggg";
    const args = [_][]const u8{ "--model", path, "--prompt", prompt, "--gpu", "off", "--experts", "none", "--threads", "1", "--no-ascii-only", "--max-tokens", "48" };
    var plain: std.Io.Writer.Allocating = .init(gpa);
    defer plain.deinit();
    var speculative: std.Io.Writer.Allocating = .init(gpa);
    defer speculative.deinit();
    try testing.expectEqual(@as(u8, 0), try run(io, gpa, &(args ++ .{ "--spec", "0" }), &plain.writer));
    // Fixed depth: acceptance, not the wall-clock Depth/spec_pick gates (spec_sel_test).
    _ = c_env.setenv("ZINC_SPEC_FIXED", "1", 1);
    defer _ = c_env.unsetenv("ZINC_SPEC_FIXED");
    try testing.expectEqual(@as(u8, 0), try runWith(io, gpa, &args, &speculative.writer, false));

    const profile = "\nprefill breakdown: ";
    const plain_end = std.mem.indexOf(u8, plain.written(), profile) orelse return error.MissingTiming;
    const spec_end = std.mem.indexOf(u8, speculative.written(), profile) orelse return error.MissingTiming;
    try testing.expectEqualSlices(u8, plain.written()[0..plain_end], speculative.written()[0..spec_end]);

    try testing.expect(std.mem.indexOf(u8, plain.written(), "\nspeculative: ") == null);

    const drafted_key = " rounds, ";
    const stats = std.mem.indexOf(u8, speculative.written()[spec_end..], drafted_key) orelse return error.MissingSpecStats;
    const drafted = speculative.written()[spec_end + stats + drafted_key.len ..];
    const end = std.mem.indexOfScalar(u8, drafted, ' ') orelse return error.MissingSpecStats;
    try testing.expect(try std.fmt.parseInt(u64, drafted[0..end], 10) > 0);
    const accepted_key = " drafted, ";
    const acc_at = std.mem.indexOf(u8, speculative.written()[spec_end..], accepted_key) orelse return error.MissingSpecStats;
    const accepted = speculative.written()[spec_end + acc_at + accepted_key.len ..];
    const acc_end = std.mem.indexOfScalar(u8, accepted, ' ') orelse return error.MissingSpecStats;
    try testing.expect(try std.fmt.parseInt(u64, accepted[0..acc_end], 10) > 0);
}

test "ZINC_DFLASH_BF16: unset lets the plan pick, 0 forces int8, 1 forces BF16" {
    const testing = std.testing;
    const b: DFlash.Bytes = .{ .int8 = 420, .bf16 = 790 };
    const cases = [_]struct { env: ?[]const u8, prec: DFlash.Prec, want: struct { u64, u64 } }{
        .{ .env = null, .prec = .auto, .want = .{ 420, 790 } },
        .{ .env = "", .prec = .auto, .want = .{ 420, 790 } },
        .{ .env = "0", .prec = .int8, .want = .{ 420, 0 } },
        .{ .env = "1", .prec = .bf16, .want = .{ 0, 790 } },
    };
    for (cases) |c| {
        const prec = DFlash.precEnv(c.env);
        try testing.expectEqual(c.prec, prec);
        const q8, const bf = DFlash.wantFor(prec, b);
        try testing.expectEqual(c.want[0], q8);
        try testing.expectEqual(c.want[1], bf);
        // with VRAM the plan decides; without a plan (or a GPU), only a forced BF16 is BF16
        for ([_]bool{ false, true }) |chose| {
            try testing.expectEqual(chose, DFlash.bf16From(prec, .{ .vram = 1 << 34, .dflash_bytes = 1, .dflash_bf16 = chose }));
        }
        try testing.expectEqual(prec == .bf16, DFlash.bf16From(prec, null));
        try testing.expectEqual(prec == .bf16, DFlash.bf16From(prec, .{}));
    }
}

test "ZINC_TRACE_DUMP records a tiny trace gen can score (predict lab)" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const testdata = @import("../../../tests/testdata.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = testdata.config });
    try tmp.dir.writeFile(io, .{ .sub_path = "model.safetensors", .data = testdata.model });
    var tokenizer: std.Io.Writer.Allocating = .init(gpa);
    defer tokenizer.deinit();
    try tokenizer.writer.writeAll("{\"model\":{\"vocab\":{\"g\":103");
    for (0..320) |id| {
        if (id != 103) try tokenizer.writer.print(",\"\\u{x:0>4}\":{d}", .{ 0x4e00 + id, id });
    }
    try tokenizer.writer.writeAll("},\"merges\":[]}}");
    try tmp.dir.writeFile(io, .{ .sub_path = "tokenizer.json", .data = tokenizer.written() });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const dump = try std.fmt.allocPrint(gpa, "{s}/traces\x00", .{path});
    defer gpa.free(dump);
    const trace_env = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    const dumpz: [*:0]const u8 = @ptrCast(dump.ptr);
    _ = trace_env.setenv("ZINC_TRACE_DUMP", dumpz, 1);
    debug_env.resetForTest();
    // unset before the next test: left set, every later test in this process recorded traces into a
    // deleted dir and took the tracing path (it failed six device-trunk speculative tests in test-all)
    defer {
        _ = trace_env.unsetenv("ZINC_TRACE_DUMP");
        debug_env.resetForTest();
        @import("../../../engine/experts/choosing/predict_trace.zig").resetEnabledForTest();
    }
    @import("../../../engine/experts/choosing/predict_trace.zig").resetEnabledForTest();
    const prompt = "gggggggggggggggggggggggggggggggggggggggggggggggggggggggggggg";
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    try testing.expectEqual(@as(u8, 0), try run(io, gpa, &.{ "--model", path, "--prompt", prompt, "--gpu", "off", "--experts", "none", "--threads", "1", "--no-ascii-only", "--max-tokens", "16", "--spec", "0" }, &w.writer));
    const clean = dump[0 .. dump.len - 1];
    const read_path = try std.fmt.allocPrint(gpa, "{s}/trace-0.zpt", .{clean});
    defer gpa.free(read_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, read_path, gpa, .limited(1 << 20));
    defer gpa.free(bytes);
    try testing.expect(bytes.len > 36 and std.mem.eql(u8, bytes[0..4], "ZPT1"));
    // header: L=5 E=8 K=3 H=48 hc=4 (tiny config)
    try testing.expectEqual(@as(u16, 5), std.mem.readInt(u16, bytes[4..][0..2], .little));
    try testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, bytes[8..][0..2], .little));
    // walk the records after the router block: per-token T records must exist
    // (indexOf "T" would pass on the magic alone). T payload is interleaved per
    // layer: [x H f16][K ids u16][K w f16].
    const L: usize = 5;
    const E: usize = 8;
    const K: usize = 3;
    const H: usize = 48;
    const hc: usize = 4;
    var off: usize = 36 + L * E * H * 2;
    var tokens: usize = 0;
    var heads: usize = 0;
    while (off < bytes.len) {
        try testing.expect(off + 5 <= bytes.len);
        const kind = bytes[off];
        const n = std.mem.readInt(u32, bytes[off + 1 ..][0..4], .little);
        off += 5;
        switch (kind) {
            'T' => {
                try testing.expectEqual(@as(u32, L), n);
                try testing.expect(off + n * (2 * H + 4 * K) <= bytes.len);
                off += @as(usize, n) * (2 * H + 4 * K);
                tokens += 1;
            },
            'H' => {
                try testing.expect(off + @as(usize, n) * hc * H * 2 <= bytes.len);
                off += @as(usize, n) * hc * H * 2;
                heads += n;
            },
            else => try testing.expect(false),
        }
    }
    try testing.expectEqual(off, bytes.len);
    try testing.expect(tokens >= 8);
    try testing.expect(heads >= 1);
    // host flag (2): tracing runs the host step, never the device trunk, so a
    // trace must not be mistaken for device-path routing. Reserved stays 0.
    try testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, bytes[14..][0..2], .little));
    try testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, bytes[28..][0..8], .little));
}

test "gen: more bad flags name the flag and exit 1 (bad numbers, conflicts, dangling)" {
    const testing = std.testing;
    const kept = .{ engine.kv_room.start_codec, engine.kv_room.nvfp4_after, engine.placement.want };
    defer { // (a run with a card picks its codec for the whole process)
        engine.kv_room.start_codec = kept[0];
        engine.kv_room.nvfp4_after = kept[1];
        engine.placement.want = kept[2];
    }
    const cases = [_][]const []const u8{
        &.{ "--threads", "abc" },
        &.{ "--spec", "x" },
        &.{ "--gpu", "sideways" },
        &.{ "--think", "loud" },
        &.{ "--kv", "f32" },
        &.{ "--kv-nvfp4-after", "soon" },
        &.{ "--ctx", "16777217" }, // 2^24 + 1: past the cap
        &.{"--prompt"}, // dangling flag with no value
        &.{ "--mtp", "h", "--dflash", "d" }, // two drafters at once
        &.{ "--drafter", "d", "--mtp", "h" },
    };
    for (cases) |args| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const code = try run(testing.io, testing.allocator, args, &out.writer);
        try testing.expectEqual(@as(u8, 1), code);
        try testing.expect(std.mem.indexOf(u8, out.written(), args[0]) != null);
    }
    // --ctx exactly at the cap parses (the run then fails later for want of a model, not the flag)
    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const code = try run(testing.io, testing.allocator, &.{ "--ctx", "16777216", "--model", "/nonexistent-zn-model" }, &out.writer);
        try testing.expect(code != 1);
        try testing.expect(std.mem.indexOf(u8, out.written(), "unknown flag '--ctx'") == null);
    }
}

test "gen: vocabFor is null for the whole vocabulary (ZINC_DRAFT_VOCAB=0 or >= V)" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const saved = libc.getenv("ZINC_DRAFT_VOCAB");
    defer {
        if (saved) |s| _ = c_env.setenv("ZINC_DRAFT_VOCAB", s, 1) else _ = c_env.unsetenv("ZINC_DRAFT_VOCAB");
    }
    _ = c_env.setenv("ZINC_DRAFT_VOCAB", "0", 1);
    try testing.expect(try vocabFor(testing.io, gpa, "/no/such/head", 100, null) == null);
    try testing.expect(try vocabFor(testing.io, gpa, "/no/such/head", 0, null) == null);
    _ = c_env.setenv("ZINC_DRAFT_VOCAB", "100", 1); // n >= V: no subset
    try testing.expect(try vocabFor(testing.io, gpa, "/no/such/head", 100, null) == null);
    _ = c_env.setenv("ZINC_DRAFT_VOCAB", "garbage", 1); // wanted() falls back to the default (32K >= V here)
    try testing.expect(try vocabFor(testing.io, gpa, "/no/such/head", 100, null) == null);
}
