//! `zn pull` (the Hugging Face checkpoint download) against the loopback test server:
//! a fresh pull, a rerun that downloads nothing, a partial shard resumed, a whole but
//! damaged shard fetched again, the tokenizer-compat fallback, and transfers that drop
//! mid-shard. Needs curl on PATH (zn pull runs it); POSIX only (the test server).
const std = @import("std");
const testing = std.testing;
const pull = @import("pull.zig");
const Server = @import("../../../model_files/packages/test_server.zig").Server;

extern "c" fn system(cmd: [*:0]const u8) c_int;

const shard_names = [_][]const u8{ "model-00001-of-00002.safetensors", "model-00002-of-00002.safetensors" };

/// A safetensors file of one F32 tensor of `n` values (i * seed).
fn shard(a: std.mem.Allocator, name: []const u8, n: usize, seed: u32) ![]u8 {
    const header = try std.fmt.allocPrint(a, "{{\"{s}\":{{\"dtype\":\"F32\",\"shape\":[{d}],\"data_offsets\":[0,{d}]}}}}", .{ name, n, n * 4 });
    var out: std.ArrayList(u8) = .empty;
    var len: [8]u8 = undefined;
    std.mem.writeInt(u64, &len, header.len, .little);
    try out.appendSlice(a, &len);
    try out.appendSlice(a, header);
    for (0..n) |i| {
        var v: [4]u8 = undefined;
        std.mem.writeInt(u32, &v, @bitCast(@as(f32, @floatFromInt(i * seed))), .little);
        try out.appendSlice(a, &v);
    }
    return out.toOwnedSlice(a);
}

const Env = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root: []const u8, // relative to the build root, as the server and curl see it
    srv: Server,
    shards: [2][]const u8 = undefined,

    fn path(e: *Env, sub: []const u8) []const u8 {
        return std.fmt.allocPrint(e.arena.allocator(), "{s}/{s}", .{ e.root, sub }) catch unreachable;
    }

    /// The repo's files live under repo/shards/ so the server's mid-shard faults apply to them.
    fn base(e: *Env) []const u8 {
        return std.fmt.allocPrint(e.arena.allocator(), "http://127.0.0.1:{d}/shards/", .{e.srv.port}) catch unreachable;
    }

    fn put(e: *Env, sub: []const u8, data: []const u8) !void {
        const p = e.path(sub);
        if (std.fs.path.dirname(p)) |d| try std.Io.Dir.cwd().createDirPath(testing.io, d);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = p, .data = data });
    }

    fn read(e: *Env, sub: []const u8) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(testing.io, e.path(sub), e.arena.allocator(), .unlimited);
    }

    fn pullInto(e: *Env, dest: []const u8) !void {
        var buf: [256]u8 = undefined;
        var discard: std.Io.Writer.Discarding = .init(&buf);
        return pull.pullFrom(testing.io, testing.allocator, e.base(), e.path(dest), &discard.writer);
    }

    fn pullCheckedInto(e: *Env, dest: []const u8) !void {
        var buf: [256]u8 = undefined;
        var discard: std.Io.Writer.Discarding = .init(&buf);
        return pull.pullFromChecked(testing.io, testing.allocator, e.base(), e.path(dest), &discard.writer);
    }

    fn deinit(e: *Env) void {
        e.srv.stop();
        e.tmp.cleanup();
        e.arena.deinit();
    }
};

/// `tokenizer`: serve tokenizer.json at the top (else only tokenizer-compat/tokenizer.json).
fn setup(e: *Env, tokenizer: bool) !void {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // the test server is POSIX
    if (system("curl --version >/dev/null 2>&1") != 0) return error.SkipZigTest; // zn pull runs curl
    e.* = .{ .arena = .init(testing.allocator), .tmp = testing.tmpDir(.{}), .root = undefined, .srv = undefined };
    errdefer {
        e.tmp.cleanup();
        e.arena.deinit();
    }
    const a = e.arena.allocator();
    e.root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{e.tmp.sub_path});
    e.shards = .{ try shard(a, "a.weight", 3000, 3), try shard(a, "b.weight", 2500, 7) };
    try e.put("repo/shards/config.json", "{\"model_type\":\"test\"}");
    try e.put("repo/shards/model.safetensors.index.json",
        \\{"metadata":{},"weight_map":{"a.weight":"model-00001-of-00002.safetensors","b.weight":"model-00002-of-00002.safetensors"}}
    );
    try e.put(if (tokenizer) "repo/shards/tokenizer.json" else "repo/shards/tokenizer-compat/tokenizer.json", "{\"tok\":1}");
    for (shard_names, e.shards) |n, d| try e.put(try std.fmt.allocPrint(a, "repo/shards/{s}", .{n}), d);
    e.srv = .{ .root = e.path("repo"), .gpa = testing.allocator };
    try e.srv.start();
}

fn expectPulled(e: *Env, dest: []const u8, tokenizer_body: []const u8) !void {
    const a = e.arena.allocator();
    try testing.expectEqualStrings("{\"model_type\":\"test\"}", try e.read(try std.fmt.allocPrint(a, "{s}/config.json", .{dest})));
    try testing.expectEqualStrings(tokenizer_body, try e.read(try std.fmt.allocPrint(a, "{s}/tokenizer.json", .{dest})));
    for (shard_names, e.shards) |n, d|
        try testing.expectEqualSlices(u8, d, try e.read(try std.fmt.allocPrint(a, "{s}/{s}", .{ dest, n })));
}

test "zn pull fetches the repo, and a rerun downloads no shard again" {
    var e: Env = undefined;
    try setup(&e, true);
    defer e.deinit();
    try e.pullInto("out");
    try expectPulled(&e, "out", "{\"tok\":1}");
    // no generation_config.json in this repo: not an error, and nothing written for it
    try testing.expectError(error.FileNotFound, e.read("out/generation_config.json"));

    const before = e.srv.requests.load(.acquire);
    try e.pullInto("out");
    // config, index, generation_config (404), tokenizer, and a HEAD for each of the two shards
    try testing.expectEqual(@as(u32, 6), e.srv.requests.load(.acquire) - before);
    try expectPulled(&e, "out", "{\"tok\":1}");
}

test "zn pull strict: every file checked against the server's named hash; no named hash, no pull" {
    var e: Env = undefined;
    try setup(&e, true);
    defer e.deinit();
    // the server names no hashes: the strict pull refuses before trusting a shard
    try testing.expectError(error.DownloadFailed, e.pullCheckedInto("out"));
    // with hashes named (the server's etags are the files' SHA-256), it pulls clean
    e.srv.etags = true;
    try e.pullCheckedInto("out2");
    try expectPulled(&e, "out2", "{\"tok\":1}");
    // and a rerun agrees
    try e.pullCheckedInto("out2");
    try expectPulled(&e, "out2", "{\"tok\":1}");
}

test "zn pull falls back to tokenizer-compat/tokenizer.json" {
    var e: Env = undefined;
    try setup(&e, false);
    defer e.deinit();
    try e.pullInto("out");
    try expectPulled(&e, "out", "{\"tok\":1}");
}

test "zn pull resumes a shard left half downloaded" {
    var e: Env = undefined;
    try setup(&e, true);
    defer e.deinit();
    try e.put("out/" ++ shard_names[0], e.shards[0][0 .. e.shards[0].len / 2]);
    try e.pullInto("out");
    try expectPulled(&e, "out", "{\"tok\":1}");
    try testing.expectEqual(@as(u32, 1), e.srv.ranged.load(.acquire)); // from the half, not from 0
}

test "zn pull fetches again a whole shard whose header is damaged" {
    var e: Env = undefined;
    try setup(&e, true);
    defer e.deinit();
    const bad = try e.arena.allocator().dupe(u8, e.shards[1]);
    @memset(bad[0..8], 0xff); // header length past the file: not a safetensors file
    try e.put("out/" ++ shard_names[1], bad);
    try e.pullInto("out");
    try expectPulled(&e, "out", "{\"tok\":1}");
}

test "zn pull rides out connections that drop mid-shard" {
    var e: Env = undefined;
    try setup(&e, true);
    defer e.deinit();
    e.srv.cut_at = 1000; // every shard is longer, the small files shorter
    e.srv.cuts.store(3, .release);
    try e.pullInto("out");
    try expectPulled(&e, "out", "{\"tok\":1}");
    try testing.expect(e.srv.ranged.load(.acquire) >= 3); // each retry resumed where the last stopped
}

test "zn pull gives up on a shard that keeps dropping, and a rerun finishes it" {
    var e: Env = undefined;
    try setup(&e, true);
    defer e.deinit();
    e.srv.cut_at = 1000;
    e.srv.cuts.store(pull.shard_tries, .release); // every try at the first shard drops
    try testing.expectError(error.DownloadFailed, e.pullInto("out"));
    try e.pullInto("out");
    try expectPulled(&e, "out", "{\"tok\":1}");
}

/// One byte of a shard's data changed: the header still parses.
fn flipped(e: *Env, i: usize) ![]u8 {
    const x = try e.arena.allocator().dupe(u8, e.shards[i]);
    x[x.len - 5] ^= 0x40;
    return x;
}

test "zn pull: a shard whose checksum is wrong is fetched again, and refused when it stays wrong" {
    var e: Env = undefined;
    try setup(&e, true);
    defer e.deinit();
    e.srv.etags = true;
    // the first half is from a damaged file: resumed, found out, fetched whole
    const half = try flipped(&e, 0);
    half[half.len / 2 - 5] ^= 1;
    try e.put("out/" ++ shard_names[0], half[0 .. half.len / 2]);
    try e.pullInto("out");
    try expectPulled(&e, "out", "{\"tok\":1}");
    // damaged on the way every time: refused, and not left there looking complete
    e.srv.corrupt = shard_names[1];
    try testing.expectError(error.WrongChecksum, e.pullInto("out2"));
    try testing.expectError(error.FileNotFound, e.read("out2/" ++ shard_names[1]));
    e.srv.corrupt = null;
    try e.pullInto("out2");
    try expectPulled(&e, "out2", "{\"tok\":1}");
}

test "zn pull: a complete shard that is another file is named and never deleted" {
    var e: Env = undefined;
    try setup(&e, true);
    defer e.deinit();
    e.srv.etags = true;
    const mine = try flipped(&e, 0);
    try e.put("out/" ++ shard_names[0], mine);
    try testing.expectError(error.ShardsDiffer, e.pullInto("out"));
    try testing.expectEqualSlices(u8, mine, try e.read("out/" ++ shard_names[0]));
    try testing.expectEqualSlices(u8, e.shards[1], try e.read("out/" ++ shard_names[1])); // the others still come
    // the good one is noted, as sha256sum -c reads it, and not hashed again: a change shows only to that
    const sums = try e.read("out/pull.sha256");
    try testing.expect(std.mem.endsWith(u8, sums, "  " ++ shard_names[1] ++ "\n") and std.mem.count(u8, sums, "\n") == 1);
}
