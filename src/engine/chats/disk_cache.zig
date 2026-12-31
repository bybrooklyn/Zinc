//! Prompt state on disk: the state at the end of a long prompt, filed under its first
//! tokens, so a restarted server (or a new agent launch with the same system prompt)
//! skips the prefill it already did. The file is a saved conversation's (conv_file.zig), in the
//! codec the state is in: 12 to 20 KiB a token plus ~60 MB of recurrent state.
const std = @import("std");
const State = @import("../models/qwen4/state.zig").State;
const KvCodec = @import("../models/qwen4/state.zig").KvCodec;
const Snapshot = @import("snapshot.zig").Snapshot;
const conv_file = @import("conv_file.zig");
const conv_store = @import("conv_store.zig");
const shutdown = @import("../../operating_systems/shutdown.zig");

const key_tokens = 512;

/// File name for a prompt: its first tokens and the variant (model and experts file).
fn path(a: std.mem.Allocator, dir: []const u8, tokens: []const u32, variant: u64) ![]u8 {
    var h = std.hash.Wyhash.init(variant);
    h.update(std.mem.sliceAsBytes(tokens[0..@min(tokens.len, key_tokens)]));
    return std.fmt.allocPrint(a, "{s}/{x:0>16}.state", .{ dir, h.final() });
}

/// Tests and measurements: called after each finished save, on the thread that wrote it,
/// with the file's bytes and the save's wall time.
pub var on_save: ?*const fn (bytes: u64, ns: u64) void = null;

fn nowNs(io: std.Io) u64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
}

/// Whether `st`, after exactly `tokens`, is kept: not states with images (the file has none),
/// nor ones shorter than the key.
pub fn eligible(st: *const State, tokens: []const u32) bool {
    return !st.kv_f32 and tokens.len >= key_tokens and st.spans.items.len == 0;
}

/// Save `st`, which has consumed exactly `tokens`, here and now (disk_saver.zig: off the
/// serving thread).
pub fn save(io: std.Io, a: std.mem.Allocator, dir: []const u8, st: *const State, tokens: []const u32, variant: u64) !void {
    if (!eligible(st, tokens)) return;
    var snap = try Snapshot.init(a, st);
    defer snap.deinit();
    try snap.save(@constCast(st)); // a GPU PLE step may hold the rings in VRAM: pulled
    _ = try write(io, a, dir, &snap, tokens, variant);
}

/// Write `snap`, the state after exactly `tokens`, to a temporary name, then rename it.
/// Reads only the snapshot (its KV pages are forks), so any thread may run it. Its bytes.
pub fn write(io: std.Io, a: std.mem.Allocator, dir: []const u8, snap: *const Snapshot, tokens: []const u32, variant: u64) !u64 {
    if (tokens.len < key_tokens) return error.Unsupported;
    const t0 = nowNs(io);
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    const final = try path(a, dir, tokens, variant);
    defer a.free(final);
    var r: [8]u8 = undefined;
    io.random(&r);
    // a name of its own (two writers of one key never share it); prune clears a crash's
    const tmp = try std.fmt.allocPrint(a, "{s}.{x}.new", .{ final, std.mem.readInt(u64, &r, .little) });
    defer a.free(tmp);
    const cwd = std.Io.Dir.cwd();
    errdefer cwd.deleteFile(io, tmp) catch {};
    // synced before the rename: a crash must not leave the final name on unwritten (zero-filled) blocks
    const size = try conv_file.saveWith(io, a, tmp, snap, tokens, variant, .{ .sync = true, .yields = true });
    try cwd.rename(tmp, cwd, final, io);
    prune(io, a, dir) catch {};
    if (on_save) |f| f(size, nowNs(io) - t0);
    return size;
}

/// Keep the newest `keep` states, and of those what fits a tenth of the free space (the newest always).
/// Serve counts them into the budget of the saved chats, too (conv_store.zig, trim).
const keep = 8;

fn prune(io: std.Io, a: std.mem.Allocator, dir: []const u8) !void {
    var d = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    const F = struct { name: []u8, t: i96, size: u64 };
    var files: std.ArrayList(F) = .empty;
    defer {
        for (files.items) |f| a.free(f.name);
        files.deinit(a);
    }
    const now = std.Io.Timestamp.now(io, .real).nanoseconds;
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file) continue;
        const st = d.statFile(io, e.name, .{}) catch continue;
        // a save a crash cut short (write's temporary name): gone after an hour
        const tmp = std.mem.indexOf(u8, e.name, ".state.") != null and std.mem.endsWith(u8, e.name, ".new");
        if (tmp and now - st.mtime.nanoseconds > std.time.ns_per_hour) d.deleteFile(io, e.name) catch {};
        if (!std.mem.endsWith(u8, e.name, ".state")) continue;
        try files.append(a, .{ .name = try a.dupe(u8, e.name), .t = st.mtime.nanoseconds, .size = st.size });
    }
    std.mem.sort(F, files.items, {}, struct {
        fn newer(_: void, x: F, y: F) bool {
            return x.t > y.t;
        }
    }.newer);
    var held: u64 = 0;
    const most = conv_store.autoBudget(conv_store.freeBytes(dir));
    for (files.items, 0..) |f, i| {
        held += f.size;
        if (i >= keep or (i > 0 and held > most)) d.deleteFile(io, f.name) catch {};
    }
}

/// If a saved state's tokens start `prompt`, load it into `st` (freshly reset), whose KV then has
/// the file's codec, and return how many tokens it covers; null if there is none, or it is damaged:
/// it is deleted then, not read whole again for each prompt like it. The caller resets `st`.
pub fn load(io: std.Io, a: std.mem.Allocator, dir: []const u8, st: *State, prompt: []const u32, variant: u64) !?usize {
    if (st.kv_f32 or prompt.len <= key_tokens) return null;
    const p = try path(a, dir, prompt, variant);
    defer a.free(p);
    const n = conv_file.loadAny(io, a, p, st, prompt, variant) catch |e| {
        if (e == error.BadState) std.Io.Dir.cwd().deleteFile(io, p) catch {}; // not where a read failed
        return null;
    };
    if (n != null) conv_store.touch(io, p); // used: not the oldest any more
    return n;
}

/// `groups` whole index groups and `tail_n` more tokens must make `n` tokens for one group
/// size, and that size must divide the state's per-head group scratch (heads * group).
pub fn checkGroups(st: *const State, n: usize, groups: u64, tail_n: u64) !void {
    const heads_x_group = st.attn_w.len / (st.idx_sel.len + 1);
    if (tail_n > n) return error.BadState;
    if (groups == 0) {
        if (tail_n != n or n >= heads_x_group) return error.BadState;
        return;
    }
    if ((n - tail_n) % groups != 0) return error.BadState;
    const gsz = (n - tail_n) / groups;
    if (tail_n >= gsz or heads_x_group % gsz != 0) return error.BadState;
    if (st.idx_group != 0 and gsz != st.idx_group) return error.BadState; // saved under another indexer_compress_ratio
}

/// Give `st` the shapes of a state that has consumed `n` tokens.
fn testShape(st: *State, c: anytype, n: usize) !void {
    st.pos = n;
    for (st.layers) |*ls| if (ls.attn) |*as| {
        const kv = switch (st.kv_codec) {
            .bf16 => .{ &as.k, &as.v },
            .nvfp4 => .{ &as.k4, &as.v4 },
            .int8 => .{ &as.k8, &as.v8 },
        };
        inline for (kv, .{ 1, 2 }) |r, x| {
            try r.resetTo(st.allocator, n);
            for (0..r.pages.items.len) |i| @memset(r.fresh(i), x);
        }
        try as.groups.resetTo(st.allocator, n / c.idx_group);
        for (0..as.groups.pages.items.len) |i| @memset(std.mem.bytesAsSlice(f32, as.groups.fresh(i)), 3);
        as.tail_n = n % c.idx_group;
    };
}

test "disk cache: save then load through the file, in each KV codec" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const model_zig = @import("../models/qwen4/model.zig");
    var ckpt = model_zig.Checkpoint.init(gpa);
    defer ckpt.deinit();
    try ckpt.addSafetensors(model_zig.testdata.model);
    var model = try model_zig.Model.init(gpa, &ckpt, model_zig.testdata.config);
    defer model.deinit();
    const n = key_tokens + 30;
    var prompt: [n + 1]u32 = undefined;
    for (&prompt, 0..) |*t, i| t.* = @intCast(i % 300);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(dir);
    for (std.enums.values(KvCodec), 7..) |codec, variant| {
        var st = try State.init(gpa, &model);
        defer st.deinit();
        st.kv_codec = codec;
        try testShape(&st, &model.cfg, n);
        try save(io, gpa, dir, &st, prompt[0..n], variant);
        var dst = try State.init(gpa, &model); // a new conversation's codec may be another
        defer dst.deinit();
        dst.kv_codec = .int8;
        try std.testing.expectEqual(@as(?usize, n), try load(io, gpa, dir, &dst, &prompt, variant));
        try std.testing.expectEqual(codec, dst.kv_codec);
        try std.testing.expectEqual(@as(usize, n), dst.pos);
        for (st.layers, dst.layers) |*x, *y| if (x.attn) |*xa| for (xa.tables(), y.attn.?.tables()) |a, b| {
            try std.testing.expectEqual(a.len, b.len);
            for (0..a.len) |t| try std.testing.expectEqualSlices(u8, a.row(t), b.row(t));
        };
        dst.reset(&model);
        try std.testing.expectEqual(@as(?usize, null), try load(io, gpa, dir, &dst, &prompt, 99)); // other weights
        try std.testing.expectEqual(@as(?usize, null), try load(io, gpa, dir, &dst, prompt[0..n], variant)); // nothing to feed
    }
    var st = try State.init(gpa, &model);
    defer st.deinit();
    try testShape(&st, &model.cfg, n);
    { // one bit lost on the drive, or a block that a power cut left empty: no state, and no file for the next prompt
        const p = try path(gpa, dir, &prompt, 5);
        defer gpa.free(p);
        for ([_]usize{ 1, 4096 }) |bytes| {
            try save(io, gpa, dir, &st, prompt[0..n], 5);
            const f = try std.Io.Dir.cwd().openFile(io, p, .{ .mode = .read_write });
            var b: [4096]u8 = @splat(0);
            var at: u64 = 0;
            while (std.mem.allEqual(u8, &b, 0)) { // the first block behind the tokens that has something in it
                at += b.len;
                try std.testing.expectEqual(b.len, try f.readPositionalAll(io, &b, at));
            }
            if (bytes == 1) b[0] ^= 1 else @memset(&b, 0);
            try f.writePositionalAll(io, b[0..bytes], at);
            f.close(io);
            var dst = try State.init(gpa, &model);
            defer dst.deinit();
            try std.testing.expectEqual(@as(?usize, null), try load(io, gpa, dir, &dst, &prompt, 5));
            try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, p, .{}));
        }
    }
    { // Ctrl+C mid-save leaves no file behind
        shutdown.request();
        defer shutdown.reset();
        try std.testing.expectError(error.Interrupted, save(io, gpa, dir, &st, prompt[0..n], 99));
        var d = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
        defer d.close(io);
        var it = d.iterate();
        var files: usize = 0;
        while (try it.next(io)) |e| : (files += 1) try std.testing.expect(!std.mem.endsWith(u8, e.name, ".new"));
        try std.testing.expectEqual(@as(usize, 3), files);
    }
    { // a save prunes a crash's temporary file once it is an hour old, no other .new
        var d = try std.Io.Dir.cwd().openDir(io, dir, .{});
        defer d.close(io);
        const old: std.Io.Timestamp = .{ .nanoseconds = std.Io.Timestamp.now(io, .real).nanoseconds - 2 * std.time.ns_per_hour };
        for ([_][]const u8{ "a.state.1f.new", "b.qpk.new" }) |name| {
            const f = try d.createFile(io, name, .{});
            defer f.close(io);
            try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = old } });
        }
        try save(io, gpa, dir, &st, prompt[0..n], 2);
        try std.testing.expectError(error.FileNotFound, d.access(io, "a.state.1f.new", .{}));
        try d.access(io, "b.qpk.new", .{});
        try d.deleteFile(io, "b.qpk.new");
    }
    { // a few large ones are limited in bytes, too: a tenth of 20 GiB here (files with nothing in them)
        const was = conv_store.freeBytes;
        defer conv_store.freeBytes = was;
        conv_store.freeBytes = struct {
            fn some(_: []const u8) u64 {
                return 20 << 30;
            }
        }.some;
        var d = try std.Io.Dir.cwd().openDir(io, dir, .{});
        defer d.close(io);
        for ([_][]const u8{ "a.state", "b.state", "c.state" }, 1..) |name, t| {
            const f = try d.createFile(io, name, .{});
            defer f.close(io);
            try f.setLength(io, 3 << 29);
            try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, @intCast(t)) * std.time.ns_per_s } } });
        }
        try save(io, gpa, dir, &st, prompt[0..n], 2);
        try d.access(io, "c.state", .{}); // 1.5 GiB, the newest of them
        for ([_][]const u8{ "a.state", "b.state" }) |name| try std.testing.expectError(error.FileNotFound, d.access(io, name, .{}));
        var dst = try State.init(gpa, &model);
        defer dst.deinit();
        // one that is used is not the oldest any more
        const p = try path(gpa, dir, &prompt, 2);
        defer gpa.free(p);
        const f = try std.Io.Dir.cwd().openFile(io, p, .{ .mode = .read_write });
        try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1 } } });
        f.close(io);
        try std.testing.expectEqual(@as(?usize, n), try load(io, gpa, dir, &dst, &prompt, 2));
        try std.testing.expect((try std.Io.Dir.cwd().statFile(io, p, .{})).mtime.nanoseconds > std.time.ns_per_hour);
    }
}

test {
    _ = @import("disk_saver.zig");
}
