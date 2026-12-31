//! A restored state is the state a slot holds after the same tokens, byte for byte: from the
//! saved conversation, the long prompt's .state file and the shared prefix, on the tiny model.
const std = @import("std");
const testing = std.testing;
const model_zig = @import("models/qwen4/model.zig");
const State = model_zig.State;
const KvCodec = @import("models/qwen4/state.zig").KvCodec;
const Snapshot = @import("chats/snapshot.zig").Snapshot;
const Session = @import("chats/session.zig").Session;
const PrefixCache = @import("chats/prefix_cache.zig").Cache;
const disk_cache = @import("chats/disk_cache.zig");
const store_zig = @import("chats/conv_store.zig");

const chunk = 64; // prompt chunks, so the lengths fall before, on and after a border

fn eq(a: anytype, b: anytype) !void {
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b));
}

/// Everything a later token reads (x and the streams are the next fed token's to make).
fn same(a: *State, b: *State) !void {
    try testing.expectEqual(a.pos, b.pos);
    try testing.expectEqual(a.kv_codec, b.kv_codec);
    for (a.layers, b.layers) |*x, *y| {
        if (x.gdn) |g| {
            try eq(g.s, y.gdn.?.s);
            try eq(g.hist, y.gdn.?.hist);
        }
        if (x.attn) |*xa| {
            const ya = &y.attn.?;
            for (xa.tables(), ya.tables()) |p, q| {
                try testing.expectEqual(p.len, q.len);
                for (0..p.len) |i| try eq(p.row(i), q.row(i));
            }
            try testing.expectEqual(xa.tail_n, ya.tail_n);
            if (xa.tail_n > 0) {
                try eq(xa.tail, ya.tail);
                try testing.expectEqual(xa.tail_pos3, ya.tail_pos3);
            }
        }
        if (x.ple) |p| {
            try eq(p.hist, y.ple.?.hist);
            try eq(p.ring, y.ple.?.ring);
            try testing.expectEqual(p.next, y.ple.?.next);
        }
    }
}

fn fill(t: []u32, salt: u32) void {
    for (t, 0..) |*v, i| v.* = @intCast((i * 7 + i / 11 + salt) % 250 + 1);
}

const Env = struct {
    ckpt: model_zig.Checkpoint,
    model: model_zig.Model,
    tmp: testing.TmpDir,
    dir: []u8,

    fn init(e: *Env) !void {
        e.ckpt = model_zig.Checkpoint.init(testing.allocator);
        try e.ckpt.addSafetensors(model_zig.testdata.model);
        e.model = try model_zig.Model.init(testing.allocator, &e.ckpt, model_zig.testdata.config);
        e.tmp = testing.tmpDir(.{});
        e.dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{e.tmp.sub_path});
    }
    fn deinit(e: *Env) void {
        testing.allocator.free(e.dir);
        e.tmp.cleanup();
        e.model.deinit();
        e.ckpt.deinit();
    }
    fn state(e: *Env, codec: KvCodec) !State {
        var st = try State.init(testing.allocator, &e.model);
        st.kv_codec = codec;
        st.prefill_chunk = chunk;
        return st;
    }
    fn session(e: *Env, codec: KvCodec) !Session {
        var s = try Session.init(testing.allocator, &e.model, null);
        s.kv_base = codec;
        s.st.kv_codec = codec;
        s.st.prefill_chunk = chunk;
        return s;
    }
};

/// Reuse `prompt` in `s` (twice in a row), check it stopped at `ref`'s length from `src` with
/// `ref`'s state, then feed the rest to both: the same logits and state.
fn check(s: *Session, ref: *State, prompt: []const u32, src: anytype) !void {
    for (0..2) |i| {
        if (i > 0) s.forget(); // else the second is the slot's own
        _ = try s.reuse(prompt);
        try testing.expectEqual(ref.pos, s.reused_tokens);
        try testing.expectEqual(src, s.reuse_src.?);
        try testing.expectEqualSlices(u32, prompt[0..ref.pos], s.history.items);
        try same(ref, &s.st);
    }
}

fn goOn(s: *Session, ref: *State, rest: []const u32) !void {
    const m = s.model;
    const want = try testing.allocator.dupe(f32, (try m.prefill(ref, rest, true, null)).?);
    defer testing.allocator.free(want);
    try eq(want, (try m.prefill(&s.st, rest, true, null)).?);
    try same(ref, &s.st);
}

test "restore: a saved conversation and a .state file give the slot's state, byte for byte" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    var all: [700]u32 = undefined;
    fill(&all, 3);
    var other: [650]u32 = undefined;
    fill(&other, 101);
    const Path = enum { conv, state };
    for ([_]KvCodec{ .bf16, .nvfp4, .int8 }) |codec| for ([_]Path{ .conv, .state }) |path| {
        const lengths: []const usize = if (path == .conv) &.{ 63, 64, 65, 127, 128, 129, 601 } else &.{ 512, 575, 576, 577, 601 };
        for (lengths) |n| for ([_]bool{ false, true }) |filled| {
            const dir = try std.fmt.allocPrint(testing.allocator, "{s}/{t}-{t}-{d}-{}", .{ e.dir, codec, path, n, filled });
            defer testing.allocator.free(dir);
            var ref = try e.state(codec);
            defer ref.deinit();
            _ = try e.model.prefill(&ref, all[0..n], false, null);
            var store = store_zig.Store.init(testing.io, testing.allocator, dir, 7, store_zig.autoBudget(store_zig.freeBytes(e.dir)));
            store.min_tokens = 1;
            var s = try e.session(codec);
            defer s.deinit();
            if (filled) { // the slot held another, longer conversation
                _ = try e.model.prefill(&s.st, &other, false, null);
                try s.history.appendSlice(testing.allocator, &other);
            }
            switch (path) {
                .conv => {
                    var sn = try Snapshot.init(testing.allocator, &ref);
                    defer sn.deinit();
                    try sn.save(&ref);
                    try store.save(&sn, all[0..n]);
                    s.conv = &store;
                },
                .state => {
                    try disk_cache.save(testing.io, testing.allocator, dir, &ref, all[0..n], 7);
                    s.disk = .{ .io = testing.io, .dir = dir, .variant = 7 };
                },
            }
            const prompt = all[0 .. n + 40];
            try check(&s, &ref, prompt, .disk);
            try goOn(&s, &ref, prompt[n..]);
        };
    };
}

test "restore: a shared prefix saved inside a long prompt gives the slot's state at its end" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    var all: [400]u32 = undefined;
    fill(&all, 5);
    for ([_]KvCodec{ .bf16, .nvfp4, .int8 }) |codec| for ([_]usize{ 127, 128, 129, 200, 321 }) |part| {
        var pc = PrefixCache.init(testing.allocator, 1 << 30);
        defer pc.deinit();
        pc.every = chunk;
        pc.wide_every = chunk;
        var first = try e.session(codec);
        defer first.deinit();
        first.prefixes = &pc;
        first.kv_base = codec;
        const out = try first.generate(testing.allocator, &all, 2, null, .{});
        testing.allocator.free(out);
        var prompt = all;
        for (prompt[part..]) |*t| t.* = t.* % 200 + 37; // parts from the first at `part`
        var s = try e.session(codec);
        defer s.deinit();
        s.prefixes = &pc;
        _ = try s.reuse(&prompt);
        const n = s.reused_tokens;
        try testing.expect(n >= chunk and n <= part);
        var ref = try e.state(codec);
        defer ref.deinit();
        _ = try e.model.prefill(&ref, prompt[0..n], false, null);
        s.forget(); // the first reuse only said how long
        try check(&s, &ref, &prompt, .shared);
        try goOn(&s, &ref, prompt[n..]);
    };
}
