//! Measuring only, not for dev: the same reference windows fed to the card in the ways serve may
//! read a prompt, every scored position's KL and top-1 written out (ZINC_KLD_OUT) for a paired
//! comparison, with a hash of the floats scored. ZINC_KLD_FEED=
//! - short: 488 tokens as a prompt, then the window in pieces of 40: as chunks (as today), as
//!   rounds (ZINC_SHORT_READ), and all in one chunk (another chunk size of today).
//! - even: prompts of the lengths below in the slices serve makes, in even ones (ZINC_PF_EVEN),
//!   and in serve's with every expert on the card; the `after` tokens behind each scored.
//! - share: 1,500 tokens as 1,024 + 476 with the CPU's share of the experts as serve picks it, all
//!   on the card, and all on the card cut at 512; what follows scored.
const std = @import("std");
const engine = @import("../engine/model.zig");
const topk = @import("kld_topk.zig");
const doms = @import("kld_domains.zig");
const shutdown = @import("../sys/shutdown.zig");
const devstep = @import("../engine/devstep.zig");
const verify_dev = @import("../engine/verify_dev.zig");
const prefill_dev = @import("../engine/prefill_dev.zig");
const pf_slice = @import("../engine/pf_slice.zig");
const xpf = @import("../engine/xpf.zig");
const qch = @import("../engine/qch.zig");
const Ptr = @import("../gpu/hal.zig").DevPtr;

const slice = 4096;
const lens = [_]usize{ 4300, 4707, 5261, 5900, 8413, 9300 };
const after = 1500;
const first = 488;
const piece = 40;
const block = 16; // rows of logits at a time

const Arm = struct { name: []const u8, feed: enum { chunks, rounds, whole, usual, even, two, cut } = .chunks, card: bool = false };

const F = struct {
    gpa: std.mem.Allocator,
    m: *const engine.Model,
    st: *engine.State,
    d: *devstep.Dev,
    ref: []const u8 = &.{},
    h: topk.Header = undefined,
    ids: []u32 = &.{},
    lg: []f32, // [block][V]
    dev_lg: Ptr,
    hash: std.hash.Wyhash = .init(0),
    w: *std.Io.Writer,
    arm: []const u8 = "",
    win: []const u8 = "",
    n: usize = 0,
    kl: f64 = 0,

    /// ids[at..at + n] as one chunk; all of its rows scored if asked. ahead: more slices to come.
    fn chunk(f: *F, at: usize, n: usize, ahead: usize, scored: bool) !void {
        const st = f.st;
        st.dev = null;
        prefill_dev.pin = n;
        defer prefill_dev.pin = null;
        st.pf_ahead = ahead;
        defer st.pf_ahead = 0;
        const per = st.prefill_chunk;
        defer st.prefill_chunk = per;
        if (scored) st.prefill_chunk = n; // (else a longer chunk's buffers go back at its end)
        const last = try f.m.prefillFed(st, f.ids[at..][0..n], ahead == 0, null, null);
        if (!scored) return;
        // the chunk's streams are still in VRAM: its last mix and the head on every row
        const c = &f.m.cfg;
        const V = c.vocab_size;
        const end = try f.gpa.dupe(f32, last.?[0..V]);
        defer f.gpa.free(end);
        const gpu = f.d.gpu;
        const b = &f.d.pf;
        const graphs = gpu.graphs_on;
        gpu.graphs_on = false;
        defer gpu.graphs_on = graphs;
        try prefill_dev.preAdd(f.d, b, c, &f.m.mixer, f.d.mixer_norm, n, false, null);
        if (f.d.qd) |q| if (qch.enabled()) try q.apply(gpu, b.x, n);
        var lo: usize = 0;
        while (lo < n) : (lo += block) {
            const k: usize = @min(block, n - lo);
            const from = if (k == 1) lo - 1 else lo; // (never one row alone: the step's kernel)
            try gpu.mmDev(f.m.lm_head, @max(k, 2), b.x + from * c.hidden_size * 4, f.dev_lg);
            try gpu.get(f.lg[0 .. k * V], f.dev_lg + (lo - from) * V * 4);
            if (lo + k == n) { // the row serve samples from: these rows are the chunk's
                var worst: f32 = 0;
                for (end, f.lg[(k - 1) * V ..][0..V]) |x, y| worst = @max(worst, @abs(x - y) / (1 + @abs(x)));
                if (worst > 0.02) {
                    std.debug.print("feed: the last row is off by {d}\n", .{worst});
                    return error.RowsNotTheChunks;
                }
            }
            try f.score(at + lo, k);
        }
    }

    /// The state goes on the card for rounds.
    fn onCard(f: *F, rows: usize) !void {
        if (f.st.dev != null) return;
        try f.d.push(f.st);
        f.st.dev = f.d;
        if (f.d.attnFor(f.m, f.st, rows)) |a| if (a.full()) return;
        return error.AttentionNotInVram;
    }

    /// ids[at..at + n] as serve's short read does it (server/short_read.zig), every row scored.
    fn round(f: *F, at: usize, n: usize) !void {
        try f.onCard(n);
        if (verify_dev.longRows(f.m, f.st, f.d, n) < n) return error.RoundTooLong;
        const t = f.ids[at..][0..n];
        try verify_dev.runSure(f.m, f.st, f.d, t);
        var lo: usize = 0;
        while (lo < n) : (lo += block) {
            const k: usize = @min(block, n - lo);
            try verify_dev.head(f.m, f.d, lo, k, f.lg[0 .. k * f.m.cfg.vocab_size]);
            try f.score(at + lo, k);
        }
        try verify_dev.keep(f.m, f.st, f.d, 0, t, n);
    }

    /// ids[at..to] as the reply behind a prompt: rounds of 8, each row the step's to the bit.
    fn reply(f: *F, at0: usize, to: usize) !void {
        var at = at0;
        try f.onCard(8);
        while (at < to) {
            try shutdown.check();
            const n: usize = @min(8, to - at);
            const t = f.ids[at..][0..n];
            const lg = f.lg[0 .. n * f.m.cfg.vocab_size];
            if (n == 1) @memcpy(lg, (try f.m.step(f.st, t[0], true)).?) else {
                try verify_dev.run(f.m, f.st, f.d, t, &.{n}, lg, null);
                try verify_dev.keep(f.m, f.st, f.d, 0, t, n);
            }
            try f.score(at, n);
            at += n;
        }
    }

    /// Rows at..at + k of f.lg against the reference.
    fn score(f: *F, at: usize, k: usize) !void {
        const V = f.m.cfg.vocab_size;
        const Job = struct {
            f: *F,
            at: usize,
            out: [block]topk.Pos = undefined,
            fn work(p: *anyopaque, i: usize) void {
                const j: *@This() = @ptrCast(@alignCast(p));
                const kk: usize = j.f.h.k;
                const vocab = j.f.m.cfg.vocab_size;
                const base = @sizeOf(topk.Header) + @as(usize, j.f.h.tokens) * 4;
                const r = j.f.ref[base + (j.at + i) * topk.recBytes(kk) ..][0..topk.recBytes(kk)];
                j.out[i] = topk.position(r, kk, j.f.lg[i * vocab ..][0..vocab], j.f.ids[j.at + i + 1]);
            }
        };
        var j: Job = .{ .f = f, .at = at };
        if (f.st.pool) |pl| pl.run(k, &j, Job.work) else for (0..k) |i| Job.work(&j, i);
        f.hash.update(std.mem.sliceAsBytes(f.lg[0 .. k * V]));
        for (j.out[0..k], 0..) |x, i| {
            try f.w.print("P {s} {s} {d} {d:.7} {d} {d:.5}\n", .{ f.arm, f.win, at + i, x.kl, @intFromBool(x.top1), x.nll });
            f.n += 1;
            f.kl += x.kl;
        }
    }

    /// The prompt ids[0..len]: slices as serve cuts them, even ones, or cut at `at`.
    fn prompt(f: *F, len: usize, how: @FieldType(Arm, "feed"), cut: usize) !void {
        const Cost = struct {
            f: *F,
            pub fn ms(c: @This(), n: usize) f64 {
                return prefill_dev.sliceMs(c.f.m, c.f.st, n);
            }
        };
        var at: usize = 0;
        while (at < len) {
            const rest = len - at;
            var n: usize = @min(rest, slice);
            if (how == .cut) n = if (at == 0) cut else rest;
            if (how == .even) {
                const c: Cost = .{ .f = f };
                var now: f64 = @as(f64, @floatFromInt(rest / slice)) * c.ms(slice);
                if (rest % slice > 0) now += c.ms(rest % slice);
                const e = pf_slice.even(rest, slice, now, c);
                const cap = prefill_dev.keptCap(f.st) orelse slice; // (as server/slices.zig)
                if (cap < slice and rest <= (rest + slice - 1) / slice * cap) n = @min(rest, cap) else if (e > 0) n = e;
            }
            std.debug.print("feed {s} {s}: {d} tokens at {d}\n", .{ f.arm, f.win, n, at });
            try f.chunk(at, n, rest - n, false);
            at += n;
        }
        prefill_dev.endBufs(f.st);
    }
};

pub fn run(io: std.Io, gpa: std.mem.Allocator, a: std.mem.Allocator, m: *const engine.Model, st: *engine.State, dev: ?*devstep.Dev, mode: []const u8, dir: []const u8, fp: u64, out: *std.Io.Writer) !u8 {
    const d = dev orelse {
        try out.writeAll("zn kld: ZINC_KLD_FEED needs the trunk on the card\n");
        return 4;
    };
    const V = m.cfg.vocab_size;
    const attn_dev = @import("../engine/attn_dev.zig");
    const budget = attn_dev.budget;
    defer attn_dev.budget = budget;
    attn_dev.budget = 700 << 20; // the longest prompt's K/V, whole on the card
    st.trunk = d;
    st.dev = null;
    const path = std.mem.span(std.c.getenv("ZINC_KLD_OUT") orelse return error.NoOutput);
    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buf: [1 << 16]u8 = undefined;
    var fw = file.writer(io, &buf);
    var f: F = .{ .gpa = gpa, .m = m, .st = st, .d = d, .lg = try a.alloc(f32, block * V), .dev_lg = try d.gpu.allocFor(.scratch, block * V), .w = &fw.interface };
    defer d.gpu.freeDev(f.dev_lg);
    const arms: []const Arm = if (std.mem.eql(u8, mode, "short"))
        &.{ .{ .name = "chunks" }, .{ .name = "rounds", .feed = .rounds }, .{ .name = "whole", .feed = .whole } }
    else if (std.mem.eql(u8, mode, "even"))
        &.{ .{ .name = "uneven", .feed = .usual }, .{ .name = "even", .feed = .even }, .{ .name = "uneven-card", .feed = .usual, .card = true } }
    else if (std.mem.eql(u8, mode, "share"))
        &.{ .{ .name = "share", .feed = .two }, .{ .name = "card", .feed = .two, .card = true }, .{ .name = "card-cut", .feed = .cut, .card = true } }
    else
        return error.UnknownFeed;
    const files = try doms.windowFiles(io, a, dir);
    var rd = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer rd.close(io);
    try out.print("feed {s}: {d} windows, K/V {t}, {d} arms\n", .{ mode, files.len, st.kv_codec, arms.len });
    defer xpf.Opts.override = null;
    for (arms) |arm| {
        const auto: ?xpf.Opts = xpf.Opts.fromEnv();
        xpf.Opts.override = null;
        d.dropXpf(); // (a kept streamer has the last arm's share)
        if (arm.card) {
            var o = auto orelse return error.NoStream;
            o.cpu = 0;
            xpf.Opts.override = o;
        }
        for (files) |name| {
            f.ref = try rd.readFileAlloc(io, name, gpa, .limited(1 << 30));
            defer gpa.free(f.ref);
            f.h = topk.header(f.ref) orelse return error.BadRef;
            if (f.h.vocab != V or f.h.fingerprint != fp) return error.BadRef;
            const n: usize = f.h.tokens;
            f.ids = try gpa.alloc(u32, n);
            defer gpa.free(f.ids);
            @memcpy(std.mem.sliceAsBytes(f.ids), f.ref[@sizeOf(topk.Header)..][0 .. n * 4]);
            const cases: []const usize = if (arm.feed == .usual or arm.feed == .even) &lens else &.{0};
            for (cases) |len| {
                if (len + after >= n and len > 0) continue;
                try shutdown.check();
                st.dev = null;
                st.reset(m);
                f.arm = arm.name;
                f.win = if (len > 0) try std.fmt.allocPrint(a, "{s}@{d}", .{ name, len }) else name;
                f.hash = .init(0);
                f.n = 0;
                f.kl = 0;
                switch (arm.feed) {
                    .usual, .even => {
                        try f.prompt(len, arm.feed, 0);
                        try f.reply(len, len + after);
                    },
                    .two, .cut => {
                        try f.prompt(1500, .cut, if (arm.feed == .two) 1024 else 512);
                        try f.reply(1500, n - 1);
                    },
                    .chunks, .rounds, .whole => {
                        try f.chunk(0, first, 0, false);
                        prefill_dev.endBufs(st);
                        if (arm.feed == .whole) try f.chunk(first, n - 1 - first, 0, true) else {
                            var at: usize = first;
                            while (at + piece <= n - 1) : (at += piece) {
                                try shutdown.check();
                                if (arm.feed == .rounds) try f.round(at, piece) else try f.chunk(at, piece, 0, true);
                            }
                        }
                    },
                }
                st.dev = null;
                try f.w.print("H {s} {s} {x}\n", .{ f.arm, f.win, f.hash.final() });
                try f.w.flush();
                try out.print("{s} {s}: {d} positions, KL {d:.5}, floats {x}\n", .{ f.arm, f.win, f.n, f.kl / @as(f64, @floatFromInt(@max(1, f.n))), f.hash.final() });
                try out.flush();
            }
        }
    }
    return 0;
}
