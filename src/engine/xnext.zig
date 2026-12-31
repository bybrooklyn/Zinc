//! ZINC_L3_AHEAD=N (off): while a drafted round waits for the card's choice at a layer, N threads
//! read the experts the processor ran there the round before, so some lie in the L3 cache when
//! they are wanted. Only reads: the replies' bytes are the same.
const std = @import("std");
const bpx = @import("experts/loading/bpx.zig");
const prefetch = @import("experts/loading/prefetch.zig");

const words = 16; // 1024 experts
pub const Set = [words]u64;
const max_sel = 64; // experts a job
const chunk = 4096; // bytes between two looks at `gen`

pub const Next = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    last: []Set, // [layers] the processor's experts, the round before
    rg: [4 * max_sel][]const u8 = undefined,
    n_rg: usize = 0,
    gen: std.atomic.Value(u32) = .init(0), // odd: a job; even: stop
    busy: std.atomic.Value(u32) = .init(0),
    quit: std.atomic.Value(bool) = .init(false),
    threads: [4]std.Thread = undefined,
    n_threads: usize = 0,
    bytes: std.atomic.Value(u64) = .init(0),
    ran: u64 = 0, // experts the processor ran
    seen: u64 = 0, // ... of them in the round before's set
    sink: std.atomic.Value(u64) = .init(0),

    pub fn create(gpa: std.mem.Allocator, io: std.Io, layers: usize, n: usize) !*Next {
        const a = try gpa.create(Next);
        errdefer gpa.destroy(a);
        a.* = .{ .gpa = gpa, .io = io, .last = try gpa.alloc(Set, layers) };
        @memset(a.last, @splat(0));
        for (0..@min(n, a.threads.len)) |t| {
            a.threads[t] = std.Thread.spawn(.{}, work, .{ a, t }) catch break;
            a.n_threads += 1;
        }
        return a;
    }

    pub fn destroy(a: *Next) void {
        a.stop();
        a.quit.store(true, .seq_cst);
        _ = a.gen.fetchAdd(2, .seq_cst);
        a.io.futexWake(u32, &a.gen.raw, std.math.maxInt(u32));
        for (a.threads[0..a.n_threads]) |t| t.join();
        if (a.ran > 0 and !@import("builtin").is_test) std.debug.print("zn: l3 ahead: {d} MB read ahead; {d} % of the processor's expert reads were in the round before's set\n", .{ a.bytes.load(.monotonic) >> 20, a.seen * 100 / a.ran });
        a.gpa.free(a.last);
        a.gpa.destroy(a);
    }

    /// Read layer li's experts of the last round, but those `slot_of` (that layer's) has in VRAM.
    /// stop() before the layers' bytes may move.
    pub fn start(a: *Next, li: usize, l: bpx.Layer, slot_of: []const i32) void {
        var sel: [max_sel]u32 = undefined;
        var ns: usize = 0;
        for (a.last[li], 0..) |w, i| {
            var b = w;
            while (b != 0 and ns < max_sel) : (b &= b - 1) {
                const e = i * 64 + @ctz(b);
                if (e >= slot_of.len or slot_of[e] >= 0) continue;
                sel[ns] = @intCast(e);
                ns += 1;
            }
        }
        if (ns == 0) return;
        a.n_rg = prefetch.ranges(l, sel[0..ns], &a.rg);
        a.gen.store(a.gen.load(.monotonic) | 1, .seq_cst);
        a.io.futexWake(u32, &a.gen.raw, std.math.maxInt(u32));
    }

    /// No thread reads an expert after this returns.
    pub fn stop(a: *Next) void {
        const g = a.gen.load(.monotonic);
        if (g & 1 == 0) return;
        a.gen.store(g +% 1, .seq_cst);
        while (a.busy.load(.seq_cst) != 0) std.atomic.spinLoopHint();
    }

    /// The experts the processor ran at layer li this round.
    pub fn took(a: *Next, li: usize, set: Set) void {
        for (set, a.last[li]) |now, before| {
            a.ran += @popCount(now);
            a.seen += @popCount(now & before);
        }
        a.last[li] = set;
    }

    fn work(a: *Next, t: usize) void {
        var done: u32 = 0;
        while (true) {
            const g = a.gen.load(.seq_cst); // before quit: destroy() changes it after
            if (a.quit.load(.seq_cst)) return;
            if (g & 1 == 0 or g == done) {
                a.io.futexWaitUncancelable(u32, &a.gen.raw, g);
                continue;
            }
            done = g;
            _ = a.busy.fetchAdd(1, .seq_cst);
            defer _ = a.busy.fetchSub(1, .seq_cst);
            if (a.gen.load(.seq_cst) == g) a.read(t, g);
        }
    }

    fn read(a: *Next, t: usize, g: u32) void {
        var s: u64 = 0;
        var n: u64 = 0;
        var i = t;
        outer: while (i < a.n_rg) : (i += a.n_threads) {
            var b = a.rg[i];
            while (b.len > 0) {
                if (a.gen.load(.monotonic) != g) break :outer;
                const len = @min(b.len, chunk);
                s +%= prefetch.touch(b[0..len], .load);
                n += len;
                b = b[len..];
            }
        }
        _ = a.sink.fetchAdd(s, .monotonic);
        _ = a.bytes.fetchAdd(n, .monotonic);
    }
};

test "l3 ahead: reads the round before's experts, not those in VRAM, and stops at once" {
    const t = std.testing;
    const gpa = t.allocator;
    var data: [4][]u8 = undefined;
    var scales: [4][]u16 = undefined;
    var m: [4]bpx.XMat = undefined;
    for (&data, &scales, &m) |*d, *s, *x| {
        d.* = try gpa.alloc(u8, 2 * bpx.Kind.q4.tileBytes());
        s.* = try gpa.alloc(u16, 16);
        @memset(d.*, 1);
        x.* = bpx.XMat.init(.q4, 8, 256, d.ptr, s.ptr);
    }
    defer for (data, scales) |d, s| {
        gpa.free(d);
        gpa.free(s);
    };
    const l: bpx.Layer = .{ .gu = m[0..2], .dn = m[2..4] };
    const a = try Next.create(gpa, t.io, 1, 2);
    defer a.destroy();
    var set: Set = @splat(0);
    set[0] = 0b11;
    a.took(0, set);
    const one = 2 * (data[0].len + 16 * @sizeOf(u16)); // gate_up and down of one expert
    a.start(0, l, &.{ -1, 3 }); // expert 1 is in VRAM
    while (a.bytes.load(.monotonic) < one) std.atomic.spinLoopHint();
    a.stop();
    try t.expectEqual(@as(u64, one), a.bytes.load(.monotonic));
    a.took(0, set);
    try t.expectEqual(@as(u64, 2), a.seen);
    try t.expectEqual(@as(u64, 4), a.ran);
}
