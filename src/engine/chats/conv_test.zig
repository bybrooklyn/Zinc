//! Saved conversations on the tiny model: restore == re-prefill, damaged files, budget,
//! two conversations at once.
const std = @import("std");
const testing = std.testing;
const model_zig = @import("../models/qwen4/model.zig");
const State = model_zig.State;
const KvCodec = @import("../models/qwen4/state.zig").KvCodec;
const Snapshot = @import("snapshot.zig").Snapshot;
const conv_file = @import("conv_file.zig");
const store_zig = @import("conv_store.zig");
const Store = store_zig.Store;
const Entry = store_zig.Entry;

const T = struct {
    ckpt: model_zig.Checkpoint,
    model: model_zig.Model,
    tmp: testing.TmpDir,
    dir: []u8,

    fn init(t: *T) !void {
        t.ckpt = model_zig.Checkpoint.init(testing.allocator);
        try t.ckpt.addSafetensors(model_zig.testdata.model);
        t.model = try model_zig.Model.init(testing.allocator, &t.ckpt, model_zig.testdata.config);
        t.tmp = testing.tmpDir(.{});
        t.dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{t.tmp.sub_path});
    }
    fn deinit(t: *T) void {
        testing.allocator.free(t.dir);
        t.tmp.cleanup();
        t.model.deinit();
        t.ckpt.deinit();
    }
    fn state(t: *T, codec: KvCodec) !State {
        var st = try State.init(testing.allocator, &t.model);
        st.kv_codec = codec;
        return st;
    }
    fn store(t: *T) Store {
        var s = Store.init(testing.io, testing.allocator, t.dir, 7, 1 << 40);
        s.min_tokens = 1;
        return s;
    }
};

fn tokens(comptime n: usize, salt: u32) [n]u32 {
    var x: [n]u32 = undefined;
    for (&x, 0..) |*v, i| v.* = @intCast((i * 7 + salt) % 50 + 1);
    return x;
}

/// Prefill `all[0..n]`, save, then the rest: the logits a restored state gives for the rest.
fn saveAndRef(t: *T, s: *Store, codec: KvCodec, all: []const u32, n: usize) ![]f32 {
    var a = try t.state(codec);
    defer a.deinit();
    _ = try t.model.prefill(&a, all[0..n], false, null);
    var sn = try Snapshot.init(testing.allocator, &a);
    defer sn.deinit();
    try sn.save(&a);
    try s.save(&sn, all[0..n]);
    return testing.allocator.dupe(f32, (try t.model.prefill(&a, all[n..], true, null)).?);
}

fn restored(t: *T, s: *Store, codec: KvCodec, all: []const u32, n: usize) ![]f32 {
    var b = try t.state(codec);
    defer b.deinit();
    const e = s.match(all, codec) orelse return error.NoMatch;
    try testing.expectEqual(@as(u64, n), e.n);
    try testing.expectEqual(@as(?usize, n), s.load(&b, all, e));
    return testing.allocator.dupe(f32, (try t.model.prefill(&b, all[n..], true, null)).?);
}

const SaveMode = enum { plain, keep, spill };

/// Save the state after `all[0..n]` by `mode`; whether a file was written (plain: always true here).
fn doSave(t: *T, s: *Store, codec: KvCodec, all: []const u32, n: usize, mode: SaveMode) !bool {
    var a = try t.state(codec);
    defer a.deinit();
    _ = try t.model.prefill(&a, all[0..n], false, null);
    var sn = try Snapshot.init(testing.allocator, &a);
    defer sn.deinit();
    try sn.save(&a);
    return switch (mode) {
        .plain => blk: {
            try s.save(&sn, all[0..n]);
            break :blk true;
        },
        .keep => s.saveKeepWrote(&sn, all[0..n]),
        .spill => s.saveSpillWrote(&sn, all[0..n]),
    };
}

test "conv: logits after restore equal logits after re-prefill, bit for bit" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    for ([_]KvCodec{ .bf16, .nvfp4, .int8 }) |codec| {
        var s = t.store();
        const all = tokens(53, @backingInt(codec));
        const ref = try saveAndRef(&t, &s, codec, &all, 40);
        defer testing.allocator.free(ref);
        // given to another chat (server/chat_history/forget.zig) it reads the same
        var nb: [64]u8 = undefined;
        const p = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ s.dir, store_zig.nameOf(&nb, s.match(&all, codec).?) });
        defer testing.allocator.free(p);
        conv_file.mark(testing.io, p, 77);
        const seen = conv_file.peek(testing.io, testing.allocator, p).?;
        defer testing.allocator.free(seen.tokens);
        try testing.expectEqual(@as(u32, 77), seen.chat);
        try testing.expectEqualSlices(u32, all[0..40], seen.tokens);
        const got = try restored(&t, &s, codec, &all, 40);
        defer testing.allocator.free(got);
        try testing.expectEqualSlices(f32, ref, got);
        // the other codec's states never match; a prompt that does not extend it neither
        try testing.expect(s.match(&all, if (codec == .bf16) .nvfp4 else .bf16) == null);
        try testing.expect(s.match(all[0..40], codec) == null);
        var other = all;
        other[3] +%= 1;
        try testing.expect(s.match(&other, codec) == null);
    }
}

test "conv: a save supersedes the conversation's shorter file; the budget drops the oldest" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.store();
    const all = tokens(60, 0);
    testing.allocator.free(try saveAndRef(&t, &s, .bf16, &all, 20));
    testing.allocator.free(try saveAndRef(&t, &s, .bf16, &all, 40));
    try testing.expectEqual(@as(usize, 1), try count(&t));
    try testing.expectEqual(@as(u64, 40), s.match(&all, .bf16).?.n);
    // a second conversation over a budget of one file: the first goes
    s.budget = try fileSize(&t);
    const b = tokens(60, 9);
    testing.allocator.free(try saveAndRef(&t, &s, .bf16, &b, 40));
    try testing.expectEqual(@as(usize, 1), try count(&t));
    try testing.expect(s.match(&all, .bf16) == null);
    try testing.expect(s.match(&b, .bf16) != null);
}

test "conv: victims go oldest first, never the file just saved while others remain" {
    var files = [_]Entry{
        .{ .hash = 1, .n = 1, .size = 10, .mtime = 30 },
        .{ .hash = 2, .n = 1, .size = 10, .mtime = 10 },
        .{ .hash = 3, .n = 1, .size = 10, .mtime = 5 }, // just saved (an old clock)
        .{ .hash = 4, .n = 1, .size = 10, .mtime = 20 },
    };
    const v = try store_zig.victims(testing.allocator, &files, 20, files[2], &.{});
    defer testing.allocator.free(v);
    try testing.expectEqual(@as(usize, 2), v.len);
    try testing.expectEqual(@as(u64, 2), v[0].hash);
    try testing.expectEqual(@as(u64, 4), v[1].hash);
    const none = try store_zig.victims(testing.allocator, &files, 40, files[0], &.{});
    defer testing.allocator.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);
    try testing.expectEqual(@as(?Entry, null), store_zig.parseName("0123-4.conv"));
    var buf: [64]u8 = undefined;
    const e = store_zig.parseName(store_zig.nameOf(&buf, .{ .hash = 0xabc, .n = 99 })).?;
    try testing.expectEqual(@as(u64, 0xabc), e.hash);
    try testing.expectEqual(@as(u64, 99), e.n);
    // name edges: the largest hash and count round-trip; junk does not parse
    const big = store_zig.parseName(store_zig.nameOf(&buf, .{ .hash = std.math.maxInt(u64), .n = std.math.maxInt(u64) })).?;
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), big.hash);
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), big.n);
    try testing.expectEqual(@as(u64, 0), store_zig.parseName("0123456789ABCDEF-0.conv").?.n);
    try testing.expectEqual(@as(u64, 7), store_zig.parseName("0123456789abcdef-007.conv").?.n);
    for ([_][]const u8{
        "0123456789abcdef-.conv", // no count
        "0123456789abcdef-99999999999999999999999.conv", // count overflows u64
        "0123456789abcdeg-1.conv", // non-hex hash
        "0123456789abcdef-1.CONV", // suffix is exact
        "0123456789abcdef-1.convx",
        "0123456789abcdef_1.conv", // the dash is exact
    }) |bad_name| try testing.expect(store_zig.parseName(bad_name) == null);
}

fn count(t: *T) !usize {
    var d = try std.Io.Dir.cwd().openDir(testing.io, t.dir, .{ .iterate = true });
    defer d.close(testing.io);
    var it = d.iterate();
    var n: usize = 0;
    while (try it.next(testing.io)) |e| n += @intFromBool(std.mem.endsWith(u8, e.name, ".conv"));
    return n;
}

fn fileSize(t: *T) !u64 {
    var d = try std.Io.Dir.cwd().openDir(testing.io, t.dir, .{ .iterate = true });
    defer d.close(testing.io);
    var it = d.iterate();
    while (try it.next(testing.io)) |e| return (try d.statFile(testing.io, e.name, .{})).size;
    return 0;
}

/// A file's bytes for a state after `all[0..n]`.
fn fileBytes(t: *T, codec: KvCodec, all: []const u32, n: usize) ![]u8 {
    var a = try t.state(codec);
    defer a.deinit();
    _ = try t.model.prefill(&a, all[0..n], false, null);
    var sn = try Snapshot.init(testing.allocator, &a);
    defer sn.deinit();
    try sn.save(&a);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(testing.allocator);
    var sink: conv_file.Sink = .{ .list = &list, .a = testing.allocator };
    try conv_file.write(&sink, &sn, all[0..n], 7);
    return list.toOwnedSlice(testing.allocator);
}

fn fill(st: *State, b: []const u8, prompt: []const u32, variant: u64) !?usize {
    var src: conv_file.Source = .{ .b = b, .size = b.len };
    return conv_file.fill(testing.allocator, st, &src, prompt, variant);
}

test "conv: damaged or mismatched files are refused" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    const all = tokens(30, 1);
    const good = try fileBytes(&t, .bf16, &all, 20);
    defer testing.allocator.free(good);
    var st = try t.state(.bf16);
    defer st.deinit();
    try testing.expectEqual(@as(?usize, 20), try fill(&st, good, &all, 7));
    st.reset(&t.model);
    try testing.expectError(error.BadState, fill(&st, good, &all, 8)); // other weights
    try testing.expectEqual(@as(?usize, null), try fill(&st, good, all[0..20], 7)); // nothing to feed
    var other = all;
    other[5] +%= 1;
    try testing.expectEqual(@as(?usize, null), try fill(&st, good, &other, 7));
    var nv = try t.state(.nvfp4);
    defer nv.deinit();
    try testing.expectError(error.BadState, fill(&nv, good, &all, 7)); // other codec
    // header fields: version, codec, K row size, layers; then truncation and a stray byte
    const bad = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(bad);
    for ([_]usize{ 0, 4, 16, 24, 40 }) |off| {
        @memcpy(bad, good);
        bad[off] +%= 1;
        st.reset(&t.model);
        try testing.expectError(error.BadState, fill(&st, bad, &all, 7));
    }
    // one byte anywhere past the header and the tokens: the rows have no lengths to check them by
    var off: usize = 48 + 4 * 20;
    while (off < good.len) : (off += @max(61, good.len / 300)) {
        @memcpy(bad, good);
        bad[off] ^= 0x10;
        st.reset(&t.model);
        try testing.expectError(error.BadState, fill(&st, bad, &all, 7));
    }
    st.reset(&t.model);
    try testing.expectError(error.BadState, fill(&st, good[0 .. good.len - 1], &all, 7));
    const long = try std.mem.concat(testing.allocator, u8, &.{ good, "x" });
    defer testing.allocator.free(long);
    st.reset(&t.model);
    try testing.expectError(error.BadState, fill(&st, long, &all, 7));
}

test "conv: write refuses an unsupported snapshot before any byte; fill refuses kv_f32, a short prompt, a missing file" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    const all = tokens(30, 4);
    const good = try fileBytes(&t, .bf16, &all, 20);
    defer testing.allocator.free(good);
    // a snapshot at 20 tokens, refused three ways, each time writing nothing
    var a = try t.state(.bf16);
    defer a.deinit();
    _ = try t.model.prefill(&a, all[0..20], false, null);
    var sn = try Snapshot.init(testing.allocator, &a);
    defer sn.deinit();
    try sn.save(&a);
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    var sink: conv_file.Sink = .{ .list = &list, .a = testing.allocator };
    try testing.expectError(error.Unsupported, conv_file.write(&sink, &sn, all[0..19], 7)); // pos != tokens.len
    try testing.expectEqual(@as(usize, 0), list.items.len);
    sn.kv_f32 = true;
    try testing.expectError(error.Unsupported, conv_file.write(&sink, &sn, all[0..20], 7));
    sn.kv_f32 = false;
    sn.spans_len = 1;
    try testing.expectError(error.Unsupported, conv_file.write(&sink, &sn, all[0..20], 7));
    try testing.expectEqual(@as(usize, 0), list.items.len);
    sn.spans_len = 0;
    try conv_file.write(&sink, &sn, all[0..20], 7); // the same snapshot, rightly called
    try testing.expect(list.items.len > 0);
    // fill into an f32-KV state, or for a prompt the file covers whole: no use
    var fst = try t.state(.bf16);
    defer fst.deinit();
    fst.kv_f32 = true;
    try testing.expectEqual(@as(?usize, null), try fill(&fst, good, &all, 7));
    fst.kv_f32 = false;
    try testing.expectEqual(@as(?usize, null), try fill(&fst, good, all[0..10], 7));
    try testing.expectEqual(@as(?usize, 20), try fill(&fst, good, &all, 7)); // and rightly called, in between
    try testing.expectEqual(@as(?usize, null), try conv_file.load(testing.io, testing.allocator, "st025-missing.conv", &fst, &all, 7));
}

test "conv: saveKeep keeps shorter files and the longest matches, a spill prunes them, plain save honours min_tokens" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    const all = tokens(60, 5);
    var s = t.store();
    // a crashed save's temp file a day old goes at the next prune; a young one and other files stay
    const cwd = std.Io.Dir.cwd();
    const old_tmp = try std.fmt.allocPrint(testing.allocator, "{s}/crash.1.tmp", .{t.dir});
    defer testing.allocator.free(old_tmp);
    const young_tmp = try std.fmt.allocPrint(testing.allocator, "{s}/crash.2.tmp", .{t.dir});
    defer testing.allocator.free(young_tmp);
    {
        const f = try cwd.createFile(testing.io, old_tmp, .{});
        const old: std.Io.Timestamp = .{ .nanoseconds = std.Io.Timestamp.now(testing.io, .real).nanoseconds - 2 * std.time.ns_per_hour };
        try f.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = old } });
        f.close(testing.io);
        const g = try cwd.createFile(testing.io, young_tmp, .{});
        g.close(testing.io);
        const notes = try std.fmt.allocPrint(testing.allocator, "{s}/notes.txt", .{t.dir});
        defer testing.allocator.free(notes);
        try cwd.writeFile(testing.io, .{ .sub_path = notes, .data = "keep me" });
    }
    // below min_tokens a plain save writes nothing at all
    var gate = t.store();
    gate.min_tokens = 2048;
    _ = try doSave(&t, &gate, .bf16, &all, 20, .plain);
    try testing.expectEqual(@as(usize, 0), try count(&t));
    try testing.expectEqual(@as(u64, 0), gate.saves.load(.monotonic));
    // keep saves of 20 and 40 both stay, and the longest is the match
    try testing.expect(try doSave(&t, &s, .bf16, &all, 20, .keep));
    try testing.expectError(error.FileNotFound, cwd.statFile(testing.io, old_tmp, .{}));
    _ = try cwd.statFile(testing.io, young_tmp, .{});
    try testing.expect(try doSave(&t, &s, .bf16, &all, 40, .keep));
    try testing.expectEqual(@as(usize, 2), try count(&t));
    try testing.expectEqual(@as(u64, 40), s.match(&all, .bf16).?.n);
    // saving what is held only refreshes it: nothing written, still two files
    try testing.expect(!try doSave(&t, &s, .bf16, &all, 40, .keep));
    try testing.expectEqual(@as(usize, 2), try count(&t));
    // a spill of a longer state prunes the shorter files of this conversation
    try testing.expect(try doSave(&t, &s, .bf16, &all, 50, .spill));
    try testing.expectEqual(@as(usize, 1), try count(&t));
    try testing.expectEqual(@as(u64, 50), s.match(&all, .bf16).?.n);
}

test "conv: Store.load of a damaged file returns null and deletes it" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.store();
    const all = tokens(40, 6);
    testing.allocator.free(try saveAndRef(&t, &s, .bf16, &all, 24));
    const e = s.match(&all, .bf16).?;
    var buf: [64]u8 = undefined;
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ t.dir, store_zig.nameOf(&buf, e) });
    defer testing.allocator.free(path);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "junk" });
    var st = try t.state(.bf16);
    defer st.deinit();
    try testing.expectEqual(@as(?usize, null), s.load(&st, &all, e));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, path, .{}));
    try testing.expectEqual(@as(?usize, null), s.load(&st, &all, e)); // gone is also just null
    try testing.expectEqual(@as(u64, 1), s.saves.load(.monotonic));
    try testing.expectEqual(@as(u64, 0), s.loads.load(.monotonic));
}

const FuzzCtx = struct { model: *const model_zig.Model, st: *State, prompt: []const u32 };

fn fuzzOne(c: FuzzCtx, _: std.mem.Allocator, in: []const u8) !void {
    c.st.reset(c.model);
    _ = fill(c.st, in, c.prompt, 7) catch return;
}

test "fuzz: conversation state files" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    const all = tokens(16, 2);
    const good = try fileBytes(&t, .bf16, &all, 10);
    defer testing.allocator.free(good);
    var st = try t.state(.bf16);
    defer st.deinit();
    try @import("../../tests/broken_input/fuzz.zig").run("conv_file", &.{good}, .{}, FuzzCtx{ .model = &t.model, .st = &st, .prompt = &all }, fuzzOne);
}

const Job = struct {
    t: *T,
    s: *Store,
    salt: u32,
    err: ?anyerror = null,
    fn run(j: *Job) void {
        j.go() catch |e| {
            j.err = e;
        };
    }
    fn go(j: *Job) !void {
        const all = tokens(50, j.salt);
        const ref = try saveAndRef(j.t, j.s, .bf16, &all, 36);
        defer testing.allocator.free(ref);
        const got = try restored(j.t, j.s, .bf16, &all, 36);
        defer testing.allocator.free(got);
        try testing.expectEqualSlices(f32, ref, got);
    }
};

test "conv: two conversations saved and restored at once keep their own states" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.store();
    var jobs = [_]Job{ .{ .t = &t, .s = &s, .salt = 3 }, .{ .t = &t, .s = &s, .salt = 11 } };
    var th: [2]std.Thread = undefined;
    for (&th, &jobs) |*x, *j| x.* = try std.Thread.spawn(.{}, Job.run, .{j});
    for (th) |x| x.join();
    for (jobs) |j| if (j.err) |e| return e;
    try testing.expectEqual(@as(usize, 2), try count(&t));
}

test "conv: a save stops when a stop's time is nearly up and leaves no file" {
    const shutdown = @import("../../operating_systems/shutdown.zig");
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.store();
    const all = tokens(60, 3);
    const keep = shutdown.watchdog_ms;
    defer shutdown.watchdog_ms = keep;
    shutdown.watchdog_ms = shutdown.margin_ms;
    shutdown.onSignalForTest(); // a signal stop arms the watchdog (a quiet request does not)
    defer shutdown.reset();
    try testing.expectError(error.Interrupted, saveAndRef(&t, &s, .bf16, &all, 40));
    var d = try std.Io.Dir.cwd().openDir(testing.io, t.dir, .{ .iterate = true });
    defer d.close(testing.io);
    var it = d.iterate();
    try testing.expect(try it.next(testing.io) == null);
}

test "conv: a state saved under one trunk precision is refused under another" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    const prec = model_zig.gpu_prec;
    const was = prec.trunk_q4;
    defer prec.trunk_q4 = was;
    const conv_setup = @import("../../app/commands/server/conv_setup.zig");
    prec.trunk_q4 = false;
    const v8 = try conv_setup.variant(&t.ckpt, &t.model, &.{});
    prec.trunk_q4 = true;
    const v4 = try conv_setup.variant(&t.ckpt, &t.model, &.{});
    try testing.expect(v8 != v4);
    var s8 = Store.init(testing.io, testing.allocator, t.dir, v8, 1 << 40);
    s8.min_tokens = 1;
    const all = tokens(53, 1);
    const ref = try saveAndRef(&t, &s8, .bf16, &all, 40);
    defer testing.allocator.free(ref);
    try testing.expect(s8.match(&all, .bf16) != null);
    var s4 = Store.init(testing.io, testing.allocator, t.dir, v4, 1 << 40);
    s4.min_tokens = 1;
    try testing.expect(s4.match(&all, .bf16) == null);
}

test "conv: the saved-state key follows the mix and Q4_KEEP" {
    const prec = model_zig.gpu_prec;
    const pc = @import("../../operating_systems/pc.zig");
    const unset = struct {
        extern "c" fn unsetenv(n: [*:0]const u8) c_int;
    }.unsetenv;
    const was = .{ prec.mix, prec.trunk_q4 };
    defer {
        prec.mix, prec.trunk_q4 = was;
        _ = unset("ZINC_TRUNK_Q4_KEEP");
    }
    prec.mix = null;
    prec.trunk_q4 = true;
    const base = prec.tag();
    prec.mix = try prec.parseMix("attn=6");
    const a = prec.tag();
    prec.mix = try prec.parseMix("attn=6,lm_head=6");
    const b = prec.tag();
    prec.mix = null;
    _ = pc.setenv("ZINC_TRUNK_Q4_KEEP", "attn", 1);
    const keep = prec.tag();
    try testing.expect(base != a and a != b and base != keep and a != keep);
    // the tag is stable for the same settings
    try testing.expectEqual(keep, prec.tag());
}

test "conv: a saved file is readable by its owner only" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.store();
    const all = tokens(30, 0);
    testing.allocator.free(try saveAndRef(&t, &s, .bf16, &all, 20));
    var d = try std.Io.Dir.cwd().openDir(testing.io, t.dir, .{ .iterate = true });
    defer d.close(testing.io);
    var it = d.iterate();
    const e = (try it.next(testing.io)).?;
    const mode = (try d.statFile(testing.io, e.name, .{})).permissions.toMode();
    try testing.expectEqual(@as(u32, 0), @as(u32, @intCast(mode)) & 0o077);
}

/// A file of `size` bytes (a hole, no blocks) last used at `t` seconds.
fn hole(d: std.Io.Dir, name: []const u8, size: u64, t: i96) !void {
    const io = testing.io;
    const f = try d.createFile(io, name, .{});
    defer f.close(io);
    try f.setLength(io, size);
    try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = t * std.time.ns_per_s } } });
}

fn there(d: std.Io.Dir, name: []const u8) bool {
    _ = d.statFile(testing.io, name, .{}) catch return false;
    return true;
}

test "conv: one budget for the chats' files and the long prompts' states, never an open chat's or the last" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "conv");
    var conv = try tmp.dir.openDir(io, "conv", .{});
    defer conv.close(io);
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/conv", .{tmp.sub_path});
    defer testing.allocator.free(dir);
    var s = Store.init(io, testing.allocator, dir, 1, 250);
    const open = "00000000000000c0-7.conv";
    const old = [_][]const u8{ "00000000000000a0.state", "00000000000000d0.state" };
    const chats = [_][]const u8{ "00000000000000b0-9.conv", "00000000000000e0-9.conv" };
    try hole(conv, open, 100, 5);
    try hole(tmp.dir, old[0], 100, 10);
    try hole(conv, chats[0], 100, 20);
    try hole(conv, chats[1], 100, 30);
    try hole(tmp.dir, old[1], 100, 40);
    try hole(tmp.dir, "00000000000000f0.stat", 100, 1); // not ours
    var who: u8 = 0;
    s.hold(&who, store_zig.parseName(open).?);
    s.trim(); // 500 bytes for 250: the three oldest that may go
    try testing.expect(there(conv, open) and there(tmp.dir, old[1]) and there(tmp.dir, "00000000000000f0.stat"));
    try testing.expect(!there(tmp.dir, old[0]) and !there(conv, chats[0]) and !there(conv, chats[1]));
    s.hold(&who, null); // that chat has moved on
    s.budget = 0;
    s.trim();
    try testing.expect(!there(conv, open) and there(tmp.dir, old[1]));
}
