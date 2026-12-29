//! `zn mtp-small`: the MTP head in a quarter of its size, for a machine that drafts on the processor
//! (engine/models/qwen4/mtp_file.zig). gen and serve take the file where they take the full head: --mtp FILE.
const std = @import("std");
const engine = @import("../../../engine/models/qwen4/model.zig");
const load = @import("../server/load.zig");
const bpe = @import("../../../engine/tokenizer/bpe.zig");
const mount = @import("../../../model_files/packages/mount.zig");

const usage_text = "usage: zn mtp-small --model DIR --mtp FILE --out FILE [--threads N]\n";

pub fn run(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var dir: ?[]const u8 = null;
    var src: ?[]const u8 = null;
    var dst: ?[]const u8 = null;
    var threads: usize = @max(1, (std.Thread.getCpuCount() catch 2) / 2);
    var i: usize = 0;
    while (i + 1 < args.len) : (i += 2) {
        const f = args[i];
        const v = args[i + 1];
        const eq = std.mem.eql;
        if (eq(u8, f, "--model")) dir = v else if (eq(u8, f, "--mtp")) src = v else if (eq(u8, f, "--out")) dst = v else if (eq(u8, f, "--threads")) {
            threads = @max(1, std.fmt.parseInt(usize, v, 10) catch return usage(err));
        } else return @import("../cli_io.zig").badFlag(err, "mtp-small", f, usage_text);
    }
    if (i != args.len or dir == null or src == null or dst == null) return usage(err);

    // the model for its shape and its tokenizer only: no weight of it is read
    var main = load.open(io, gpa, dir.?) catch |e| return failed(err, "open the model", dir.?, e);
    defer main.deinit();
    const cfg_json = load.modelFile(io, arena, dir.?, &main, &.{"config.json"}) orelse return failed(err, "find config.json in", dir.?, error.FileNotFound);
    const cfg = engine.Config.parse(arena, cfg_json) catch |e| return failed(err, "read config.json in", dir.?, e);
    const pkg = mount.isPackage(io, src.?);
    var ck = if (pkg) mount.openOnly(io, gpa, src.?, "mtp") catch |e| return failed(err, "open", src.?, e) else engine.Checkpoint.init(gpa);
    defer ck.deinit();
    if (pkg and !mount.present(&ck, "mtp")) {
        try err.print("zn mtp-small: the package '{s}' was installed without the MTP head\n", .{src.?});
        try err.flush();
        return 1;
    }
    if (!pkg) ck.addFile(io, src.?) catch |e| return failed(err, "open", src.?, e);
    if (ck.get(engine.mtp_file.experts_name) != null) {
        try err.print("zn mtp-small: '{s}' is a small head already\n", .{src.?});
        try err.flush();
        return 1;
    }

    const ids = (if (pkg) try mount.draftVocab(gpa, &ck, cfg.vocab_size) else null) orelse v: {
        const tj = load.modelFile(io, arena, dir.?, &main, &.{ "tokenizer.json", "tokenizer-compat/tokenizer.json" });
        const tok: ?bpe.Tokenizer = if (tj) |j| try bpe.Tokenizer.loadHuggingFaceJson(arena, j) else null;
        break :v try @import("../chat/gen.zig").vocabFor(io, gpa, src.?, cfg.vocab_size, if (tok) |*t| t else null);
    };
    defer if (ids) |v| gpa.free(v);
    const all = try arena.alloc(u32, if (ids == null) cfg.vocab_size else 0); // a vocabulary too small to cut: all of it
    for (all, 0..) |*t, k| t.* = @intCast(k);

    const pool = try engine.Pool.create(gpa, io, threads);
    defer pool.destroy();
    const n = engine.mtp_file.write(io, gpa, pool, &ck, &cfg, ids orelse all, dst.?) catch |e| return failed(err, "write", dst.?, e);
    try out.print("zn mtp-small: wrote '{s}', {d:.2} GB (it was {d:.2})\n", .{ dst.?, gb(n), gb(ck.file_bytes) });
    try out.flush();
    return 0;
}

fn gb(n: u64) f64 {
    return @as(f64, @floatFromInt(n)) / 1e9;
}

fn failed(err: *std.Io.Writer, what: []const u8, path: []const u8, e: anyerror) !u8 {
    try err.print("zn mtp-small: cannot {s} '{s}': {s} ({s})\n", .{ what, path, @errorName(e), engine.diag.last });
    try err.flush();
    return 4;
}

fn usage(err: *std.Io.Writer) !u8 {
    try err.writeAll(usage_text);
    try err.flush();
    return 1;
}

test "mtp-small: missing and unknown flags show the usage" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    for ([_][]const []const u8{ &.{}, &.{ "--model", "x" }, &.{ "--model", "x", "--bogus", "y" } }) |args| {
        var o: std.Io.Writer.Allocating = .init(a.allocator());
        var e: std.Io.Writer.Allocating = .init(a.allocator());
        try std.testing.expectEqual(@as(u8, 1), try run(std.testing.io, std.testing.allocator, a.allocator(), args, &o.writer, &e.writer));
        try std.testing.expect(std.mem.indexOf(u8, e.written(), "usage: zn mtp-small ") != null);
    }
}
