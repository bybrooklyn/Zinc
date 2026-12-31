//! What must hold in every KV codec (BF16, int8, NVFP4). Int8 became the default on CUDA while
//! restoring, budgets and drafts still spoke of BF16 and NVFP4 only: each of these runs in all three.
const std = @import("std");
const testing = std.testing;
const engine = @import("../../models/qwen4/model.zig");
const testdata = @import("../../../tests/testdata.zig");
const Store = @import("../../chats/conv_store.zig").Store;
const PrefixCache = @import("../../chats/prefix_cache.zig").Cache;
const KvCodec = @import("../../models/qwen4/state.zig").KvCodec;
const Session = engine.Session;
const kv_room = engine.kv_room;

const codecs = std.enums.values(KvCodec);

const Env = struct {
    ckpt: engine.Checkpoint,
    model: engine.Model,
    tmp: testing.TmpDir,
    dir: []u8,

    fn init(e: *Env) !void {
        e.ckpt = engine.Checkpoint.init(testing.allocator);
        try e.ckpt.addSafetensors(testdata.model);
        e.model = try engine.Model.init(testing.allocator, &e.ckpt, testdata.config);
        e.tmp = testing.tmpDir(.{});
        e.dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{e.tmp.sub_path});
    }

    fn deinit(e: *Env) void {
        testing.allocator.free(e.dir);
        e.tmp.cleanup();
        e.model.deinit();
        e.ckpt.deinit();
    }

    /// A session whose new conversations start in `codec`.
    fn session(e: *Env, codec: KvCodec) !Session {
        var s = try Session.init(testing.allocator, &e.model, null);
        s.kv_base = codec;
        s.st.kv_codec = codec;
        return s;
    }

    /// The reply a session that has nothing gives in `codec`.
    fn fresh(e: *Env, codec: KvCodec, prompt: []const u32) ![]u32 {
        var s = try e.session(codec);
        defer s.deinit();
        return s.generate(testing.allocator, prompt, 4, null, .{});
    }
};

fn tokens(comptime n: usize, salt: u32) [n]u32 {
    var p: [n]u32 = undefined;
    for (&p, 0..) |*t, i| t.* = @intCast((i * 31 + 7 + salt) % 250);
    return p;
}

test "kv codecs: a saved conversation comes back whatever codec it has and new ones start in" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    for (codecs) |was| for (codecs) |base| {
        const all = tokens(330, @as(u32, @backingInt(was)) * 10 + @backingInt(base));
        var store = Store.init(testing.io, testing.allocator, e.dir, 1, 1 << 40);
        store.min_tokens = 8;
        var a = try e.session(was);
        defer a.deinit();
        a.conv = &store;
        testing.allocator.free(try a.generate(testing.allocator, all[0..300], 1, null, .{}));
        a.saveConv();
        var b = try e.session(base); // after a restart
        defer b.deinit();
        b.conv = &store;
        const got = try b.generate(testing.allocator, &all, 4, null, .{});
        defer testing.allocator.free(got);
        try testing.expectEqual(@as(usize, 300), b.restored_tokens);
        const want = try e.fresh(was, &all);
        defer testing.allocator.free(want);
        try testing.expectEqualSlices(u32, want, got);
    };
}

test "kv codecs: a chat that went to NVFP4 on the way comes back" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    for ([_]KvCodec{ .bf16, .int8 }) |base| {
        const all = tokens(330, 100 + @as(u32, @backingInt(base)));
        var store = Store.init(testing.io, testing.allocator, e.dir, 1, 1 << 40);
        store.min_tokens = 8;
        var a = try e.session(base);
        defer a.deinit();
        a.conv = &store;
        testing.allocator.free(try a.generate(testing.allocator, all[0..200], 1, null, .{}));
        try kv_room.toNvfp4(&a.st, &e.model); // RAM short, past nvfp4_after
        testing.allocator.free(try a.generate(testing.allocator, all[0..300], 1, null, .{}));
        a.saveConv();
        var b = try e.session(base);
        defer b.deinit();
        b.conv = &store;
        testing.allocator.free(try b.generate(testing.allocator, &all, 1, null, .{}));
        try testing.expectEqual(@as(usize, 300), b.restored_tokens);
        try testing.expectEqual(KvCodec.nvfp4, b.st.kv_codec);
    }
}

test "kv codecs: a long prompt's state is on disk for the next start" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const all = tokens(1300, 3);
    for (codecs, 1..) |codec, variant| {
        const want = try e.fresh(codec, &all);
        defer testing.allocator.free(want);
        for (0..2) |i| {
            var s = try e.session(codec);
            defer s.deinit();
            s.disk = .{ .io = testing.io, .dir = e.dir, .variant = variant };
            const got = try s.generate(testing.allocator, all[0 .. 1200 + 100 * i], 4, null, .{});
            defer testing.allocator.free(got);
            try testing.expectEqual(1200 * i, s.reused_tokens);
            if (i == 1) try testing.expectEqualSlices(u32, want, got);
        }
    }
}

test "kv codecs: the RAM budget counts the bytes the rows take" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const all = tokens(320, 0); // whole index groups
    for (codecs) |codec| {
        var s = try e.session(codec);
        defer s.deinit();
        testing.allocator.free(try s.generate(testing.allocator, &all, 1, null, .{}));
        var rows: u64 = 0;
        for (s.st.layers) |*ls| if (ls.attn) |*as| {
            for (as.tables()) |r| rows += r.len * r.row_bytes;
        };
        try testing.expectEqual(rows, kv_room.heldBytes(&e.model, &s.st));
        const saved = kv_room.start_codec;
        defer kv_room.start_codec = saved;
        kv_room.start_codec = codec;
        try testing.expectEqual(kv_room.tokenCost(&e.model, codec), kv_room.startCost(&e.model));
    }
}

test "kv codecs: an empty state can start in NVFP4, one that holds tokens cannot" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    for (codecs) |codec| {
        var s = try e.session(codec);
        defer s.deinit();
        try testing.expectEqual(codec != .nvfp4, s.startNvfp4());
        try testing.expectEqual(KvCodec.nvfp4, s.st.kv_codec);
        s.forget();
        testing.allocator.free(try s.generate(testing.allocator, &tokens(20, 0), 1, null, .{}));
        try testing.expect(!s.startNvfp4());
        try testing.expectEqual(codec, s.st.kv_codec);
    }
}

test "kv codecs: a warmed prefix serves the chats that start with it" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const all = tokens(150, 9);
    for (codecs) |codec| {
        var pc = PrefixCache.init(testing.allocator, 1 << 30);
        defer pc.deinit();
        var a = try e.session(codec);
        defer a.deinit();
        a.prefixes = &pc;
        try testing.expectEqual(Session.Warmed.prefilled, try a.warm(all[0..128]));
        var b = try e.session(codec);
        defer b.deinit();
        b.prefixes = &pc;
        const got = try b.generate(testing.allocator, &all, 4, null, .{});
        defer testing.allocator.free(got);
        try testing.expectEqual(@as(usize, 128), b.reused_tokens);
        const want = try e.fresh(codec, &all);
        defer testing.allocator.free(want);
        try testing.expectEqualSlices(u32, want, got);
    }
}
