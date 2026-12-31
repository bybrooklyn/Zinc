//! One conversation's state in a file (conv_store.zig names and budgets them): a Snapshot's
//! KV pages in its codec (BF16, NVFP4 or INT8), index keys, GDN and PLE state, and its tokens.
//! Read back straight into a fresh State; every length is checked before it is used, and a sum
//! over the whole file at its end: a block a crash or a bad disk lost gives another reply, not an error.
const std = @import("std");
const state_zig = @import("../models/qwen4/state.zig");
const State = state_zig.State;
const KvCodec = state_zig.KvCodec;
const Snapshot = @import("snapshot.zig").Snapshot;
const Rows = @import("../kv_cache/pages.zig").Rows;
const checkGroups = @import("disk_cache.zig").checkGroups;
const shutdown = @import("../../operating_systems/shutdown.zig");

pub const version = 3; // 3: the sum
const Sum = std.hash.XxHash64; // (std's XxHash3 is 60 times slower: 1,091 ms against 18 for 460 MiB)
const io_buf = 8 << 20; // bytes per read or write call

const Header = extern struct {
    magic: [4]u8 = "ZNCV".*,
    version: u32 = version,
    variant: u64, // model and experts file
    codec: u32,
    chat: u32 = 0, // whose words (Snapshot.chat); 0 in files of before 24 December. Not in the sum: it may change
    kv_row: u64, // bytes of a K row: the codec's and the model's shape
    n_tokens: u64,
    layers: u64,
};

fn unmarked(h: Header) Header {
    var x = h;
    x.chat = 0;
    return x;
}

/// Give a file to another chat.
pub fn mark(io: std.Io, path: []const u8, chat: u32) void {
    const f = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write }) catch return;
    defer f.close(io);
    f.writePositionalAll(io, std.mem.asBytes(&chat), @offsetOf(Header, "chat")) catch {};
}

/// The K and V tables of AttnState.tables() a codec uses.
fn kvIdx(codec: KvCodec) [2]usize {
    return switch (codec) {
        .bf16 => .{ 0, 1 },
        .nvfp4 => .{ 4, 5 },
        .int8 => .{ 6, 7 },
    };
}

/// Buffered writes to a file, or to a list (tests).
pub const Sink = struct {
    f: ?std.Io.File = null,
    io: std.Io = undefined,
    list: ?*std.ArrayList(u8) = null,
    a: std.mem.Allocator,
    buf: []u8 = &.{},
    n: usize = 0,
    at: u64 = 0,
    yields: bool = false, // ends at any stop, not only when its time is nearly up
    sum: Sum = .init(0),

    fn put(s: *Sink, bytes: []const u8) !void {
        s.sum.update(bytes);
        return s.unsummed(bytes);
    }
    fn unsummed(s: *Sink, bytes: []const u8) !void {
        if (s.list) |l| return l.appendSlice(s.a, bytes);
        var b = bytes;
        while (b.len > 0) {
            if (s.n == 0 and b.len >= s.buf.len) return s.raw(b);
            const k = @min(b.len, s.buf.len - s.n);
            @memcpy(s.buf[s.n..][0..k], b[0..k]);
            s.n += k;
            b = b[k..];
            if (s.n == s.buf.len) try s.flush();
        }
    }
    fn raw(s: *Sink, b: []const u8) !void {
        if (shutdown.overdue()) return error.Interrupted; // a stop's time is nearly up
        if (s.yields) try shutdown.check();
        try s.f.?.writePositionalAll(s.io, b, s.at);
        s.at += b.len;
    }
    pub fn flush(s: *Sink) !void {
        if (s.n > 0) try s.raw(s.buf[0..s.n]);
        s.n = 0;
    }
    fn int(s: *Sink, v: u64) !void {
        try s.put(std.mem.asBytes(&v));
    }
    fn rows(s: *Sink, r: *const Rows) !void {
        for (0..r.pages.items.len) |i| try s.put(r.used(i));
    }
};

/// Write `snap`, which holds the state after exactly `tokens`.
pub fn write(s: *Sink, snap: *const Snapshot, tokens: []const u32, variant: u64) !void {
    if (snap.pos != tokens.len or snap.spans_len > 0 or snap.kv_f32) return error.Unsupported;
    const ki = kvIdx(snap.codec);
    var kv_row: u64 = 0;
    for (snap.layers) |l| if (l.kv) |kv| {
        kv_row = kv[ki[0]].row_bytes;
        break;
    };
    const h: Header = .{ .variant = variant, .codec = @backingInt(snap.codec), .chat = snap.chat, .kv_row = kv_row, .n_tokens = tokens.len, .layers = snap.layers.len };
    s.sum.update(std.mem.asBytes(&unmarked(h)));
    try s.unsummed(std.mem.asBytes(&h));
    try s.put(std.mem.sliceAsBytes(tokens));
    for (snap.layers) |*l| {
        try s.put(std.mem.sliceAsBytes(l.gdn_s));
        try s.put(std.mem.sliceAsBytes(l.gdn_hist));
        if (l.kv) |*kv| {
            if (kv[ki[0]].len != tokens.len or kv[ki[1]].len != tokens.len) return error.Unsupported;
            try s.int(tokens.len);
            try s.rows(&kv[ki[0]]);
            try s.rows(&kv[ki[1]]);
            try s.int(kv[8].len);
            try s.rows(&kv[8]);
            try s.put(std.mem.sliceAsBytes(l.tail));
            try s.int(l.tail_n);
        }
        try s.put(std.mem.sliceAsBytes(l.ple_hist));
        try s.put(std.mem.sliceAsBytes(l.ple_ring));
        if (l.ple_ring.len > 0) try s.int(l.ple_next);
    }
    try s.int(s.sum.final());
    try s.flush();
}

/// Write `snap` to a new file at `path`; returns its size.
pub fn save(io: std.Io, a: std.mem.Allocator, path: []const u8, snap: *const Snapshot, tokens: []const u32, variant: u64) !u64 {
    return saveWith(io, a, path, snap, tokens, variant, .{});
}

pub const How = struct {
    sync: bool = false, // on the disk before it returns
    yields: bool = false, // Sink's
};

pub fn saveWith(io: std.Io, a: std.mem.Allocator, path: []const u8, snap: *const Snapshot, tokens: []const u32, variant: u64, how: How) !u64 {
    const f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) }); // prompts and KV: the owner only
    defer f.close(io);
    const buf = try a.alloc(u8, io_buf);
    defer a.free(buf);
    var s: Sink = .{ .f = f, .io = io, .a = a, .buf = buf, .yields = how.yields };
    try write(&s, snap, tokens, variant);
    if (how.sync) try f.sync(io);
    return s.at;
}

/// Reads in big sequential calls: from a file through `buf`, or from `b` (tests).
pub const Source = struct {
    f: ?std.Io.File = null,
    io: std.Io = undefined,
    b: []const u8 = &.{},
    buf: []u8 = &.{},
    lo: u64 = 0, // buf holds the file's [lo, hi)
    hi: u64 = 0,
    size: u64,
    at: u64 = 0,
    any: bool = false, // the state takes the file's codec
    sum: Sum = .init(0),

    pub fn get(s: *Source, dst: []u8) !void {
        try s.read(dst);
        s.sum.update(dst);
    }

    fn read(s: *Source, dst: []u8) !void {
        @setRuntimeSafety(true);
        if (dst.len > s.size - s.at) return error.BadState;
        const f = s.f orelse {
            @memcpy(dst, s.b[@intCast(s.at)..][0..dst.len]);
            s.at += dst.len;
            return;
        };
        var out = dst;
        while (out.len > 0) {
            if (s.at >= s.lo and s.at < s.hi) {
                const k: usize = @intCast(@min(out.len, s.hi - s.at));
                @memcpy(out[0..k], s.buf[@intCast(s.at - s.lo)..][0..k]);
                out = out[k..];
                s.at += k;
            } else if (out.len >= s.buf.len) { // straight into the page
                if (try f.readPositionalAll(s.io, out, s.at) != out.len) return error.BadState;
                s.at += out.len;
                return;
            } else {
                const k: usize = @intCast(@min(s.buf.len, s.size - s.at));
                if (try f.readPositionalAll(s.io, s.buf[0..k], s.at) != k) return error.BadState;
                s.lo = s.at;
                s.hi = s.at + k;
            }
        }
    }
    fn int(s: *Source) !u64 {
        var v: u64 = undefined;
        try s.get(std.mem.asBytes(&v));
        return v;
    }
};

/// The state in the file at `path` into `st` (freshly reset) if `prompt` starts with its
/// tokens and leaves at least one to feed: how many tokens it covers. Null: no use; error: damaged.
/// What a file says of itself without its state: whose words it holds, and the words (`a`'s).
pub fn peek(io: std.Io, a: std.mem.Allocator, path: []const u8) ?struct { chat: u32, tokens: []u32 } {
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    const size = (f.stat(io) catch return null).size;
    var h: Header = undefined;
    if ((f.readPositionalAll(io, std.mem.asBytes(&h), 0) catch return null) != @sizeOf(Header)) return null;
    if (!std.mem.eql(u8, &h.magic, "ZNCV") or h.n_tokens > (size - @sizeOf(Header)) / 4) return null;
    const toks = a.alloc(u32, @intCast(h.n_tokens)) catch return null;
    if ((f.readPositionalAll(io, std.mem.sliceAsBytes(toks), @sizeOf(Header)) catch 0) == toks.len * 4) return .{ .chat = h.chat, .tokens = toks };
    a.free(toks);
    return null;
}

pub fn load(io: std.Io, a: std.mem.Allocator, path: []const u8, st: *State, prompt: []const u32, variant: u64) !?usize {
    return open(io, a, path, st, prompt, variant, false);
}

/// load, `st` taking the file's KV codec, whatever it is.
pub fn loadAny(io: std.Io, a: std.mem.Allocator, path: []const u8, st: *State, prompt: []const u32, variant: u64) !?usize {
    return open(io, a, path, st, prompt, variant, true);
}

fn open(io: std.Io, a: std.mem.Allocator, path: []const u8, st: *State, prompt: []const u32, variant: u64, any: bool) !?usize {
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    const size = (try f.stat(io)).size;
    if (@import("builtin").os.tag == .linux) _ = std.os.linux.fadvise(f.handle, 0, 0, std.os.linux.POSIX_FADV.SEQUENTIAL);
    const buf = try a.alloc(u8, io_buf);
    defer a.free(buf);
    var src: Source = .{ .f = f, .io = io, .buf = buf, .size = size, .any = any };
    return fill(a, st, &src, prompt, variant);
}

pub fn fill(a: std.mem.Allocator, st: *State, in: *Source, prompt: []const u32, variant: u64) !?usize {
    @setRuntimeSafety(true);
    if (st.kv_f32) return null;
    var h: Header = undefined;
    try in.read(std.mem.asBytes(&h));
    in.sum.update(std.mem.asBytes(&unmarked(h)));
    if (!std.mem.eql(u8, &h.magic, "ZNCV") or h.version != version or h.variant != variant or h.layers != st.layers.len) return error.BadState;
    if (in.any) st.kv_codec = std.enums.fromInt(KvCodec, h.codec) orelse return error.BadState;
    if (h.codec != @backingInt(st.kv_codec)) return error.BadState;
    if (h.n_tokens >= prompt.len) return null; // the prompt must add something to sample from
    const n: usize = @intCast(h.n_tokens);
    const toks = try a.alloc(u32, n);
    defer a.free(toks);
    try in.get(std.mem.sliceAsBytes(toks));
    if (!std.mem.eql(u32, toks, prompt[0..n])) return null;
    st.spans.clearRetainingCapacity();
    const ki = kvIdx(st.kv_codec);
    var idx: ?[2]u64 = null; // (index groups, tail_n): every attention layer saw the same tokens
    for (st.layers) |*ls| {
        if (ls.gdn) |*g| {
            try in.get(std.mem.sliceAsBytes(g.s));
            try in.get(std.mem.sliceAsBytes(g.hist));
        }
        if (ls.attn) |*as| {
            const t = as.tables();
            if (t[ki[0]].row_bytes != h.kv_row or try in.int() != n) return error.BadState;
            for ([_]*Rows{ t[ki[0]], t[ki[1]] }) |r| {
                try r.resetTo(st.allocator, n);
                for (0..r.pages.items.len) |i| try in.get(r.fresh(i));
            }
            const gl = try in.int();
            if (gl > n) return error.BadState;
            try as.groups.resetTo(st.allocator, @intCast(gl));
            for (0..as.groups.pages.items.len) |i| try in.get(as.groups.fresh(i));
            try in.get(std.mem.sliceAsBytes(as.tail));
            const tn = try in.int();
            if (idx) |x| {
                if (x[0] != gl or x[1] != tn) return error.BadState;
            } else {
                try checkGroups(st, n, gl, tn);
                idx = .{ gl, tn };
            }
            as.tail_n = @intCast(tn);
            as.tail_pos3 = st.pos3(n - as.tail_n); // text only: no spans
        }
        if (ls.ple) |*pl| {
            try in.get(std.mem.sliceAsBytes(pl.hist));
            try in.get(std.mem.sliceAsBytes(pl.ring));
            const next = try in.int();
            if (next >= pl.ring.len / st.streams.len) return error.BadState; // frames, as ple.zig
            pl.next = @intCast(next);
        }
    }
    const sum = in.sum.final();
    if (try in.int() != sum or in.at != in.size) return error.BadState;
    st.pos = n;
    // the host rings just changed: any resident device copies are stale now
    if (st.dev orelse st.trunk) |d| d.pleInvalidate(st);
    return n;
}

test "Sink and Source cross a small buffer byte for byte, in odd chunks" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pat: [100]u8 = undefined;
    for (&pat, 0..) |*v, i| v.* = @intCast((i * 37 + 11) % 256);
    var b1: [8]u8 = undefined;
    const f = try tmp.dir.createFile(io, "s.bin", .{});
    var sk: Sink = .{ .f = f, .io = io, .a = a, .buf = &b1 };
    try sk.put(pat[0..3]);
    try sk.put(&.{});
    try sk.put(pat[3..11]); // fills the buffer exactly: a flush
    try sk.put(pat[11..61]); // past the buffer: written straight through
    try sk.put(pat[61..]);
    try sk.flush();
    try std.testing.expectEqual(@as(u64, pat.len), sk.at);
    f.close(io);
    const rf = try tmp.dir.openFile(io, "s.bin", .{});
    defer rf.close(io);
    var b2: [8]u8 = undefined;
    var src: Source = .{ .f = rf, .io = io, .buf = &b2, .size = pat.len };
    var off: usize = 0;
    // buffered reads, a direct read past the buffer, then a buffered tail
    for ([_]usize{ 1, 7, 9, 0, 64, 2 }) |chunk| {
        var got: [64]u8 = undefined;
        try src.get(got[0..chunk]);
        try std.testing.expectEqualSlices(u8, pat[off..][0..chunk], got[0..chunk]);
        off += chunk;
    }
    // asking for more than is left fails without consuming any of it
    var big: [18]u8 = undefined;
    try std.testing.expectError(error.BadState, src.get(&big));
    try std.testing.expectEqual(@as(u64, off), src.at);
    var tail: [17]u8 = undefined;
    try src.get(&tail);
    try std.testing.expectEqualSlices(u8, pat[off..], &tail);
    try std.testing.expectError(error.BadState, src.get(tail[0..1]));
}

test {
    _ = @import("conv_test.zig");
    _ = @import("../restore_test.zig");
}
