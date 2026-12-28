//! Routed experts on the GPU of a Mac that holds only part of them: the GPU reads those in memory where
//! they lie, and the CPU reads the missing ones into places of their own while the GPU computes the others.
//! Where they lie is `refresh`'s to say, once a step, as four addresses an expert: the mapped file's pages
//! of those in the tier (xpaged.zig).
//! The GPU makes the choice and looks the experts up itself, so a layer is sent before the one before it
//! is done. Two counts keep the order:
//!   chosen  the GPU raises it: this layer's list can be read
//!   ready   the CPU raises it: what was missing is there, the GPU goes on
//! Layers depend on each other, so one set of places serves all: when a layer has chosen, the one
//! before has read its own. The arithmetic is k_mx_sel's and k_xe_sum's, so no bit depends on who was there.
//! Whatever waits for the GPU has to serve first (B.before_wait), or both would wait for ever; and a step
//! that ends in the middle opens what the GPU still waits for (`end`).
//! What the GPU reads is wired: macOS cannot take it for other programs. So it is given back after a few
//! seconds without a step and while memory is short (`rest`, `look`), and wired again by the next step.
const std = @import("std");
const hal = @import("../gpu/hal.zig");
const B = hal.Backend;
const Gpu = @import("gpu.zig").Gpu;
const Dev = @import("devstep.zig").Dev;
const State = @import("state.zig").State;
const Model = @import("model.zig").Model;
const Pool = @import("pool.zig").Pool;
const bpx = @import("bpx.zig");
const prefetch = @import("prefetch.zig");
const reads = @import("xgpu_read.zig");
const round_log = @import("round_log.zig");
const vmem = @import("../sys/vmem.zig");
const xtier = @import("xtier.zig");
const routes = @import("spec_route.zig");
const xpaged = @import("xpaged.zig");
const filemap = @import("filemap.zig");
const os = @import("../sys/os.zig");
const xwrap = @import("xwrap.zig");
const XRot = @import("xrot.zig").XRot;
const metal = @import("../gpu/metal.zig");
const tape = @import("../gpu/metal_tape.zig");
const prof = @import("metal_prof.zig");
const check = @import("xgpu_check.zig");

const Ptr = hal.DevPtr;
const At = [4]u64; // an expert's pieces for the GPU, gate_up data and scales, down data and scales; 0: not here
const nowhere: At = @splat(0);
const xpeek = @import("xpeek.zig");
const debug_env = @import("debug_env");
const xroom = @import("xroom.zig");
const Room = xroom.Room;
/// Time a step may spend on wiring experts of the file that came into the tier.
const wire_ns = 3 * std.time.ns_per_ms;
/// Wired at once: macOS does it when it is told to (some 30 us an expert), so the time is looked at in between.
const piece = 32;
/// A piece that took longer waited for the drive: enough for this step, and the next ones are read ahead.
const piece_ns = 8 * std.time.ns_per_ms;
/// Let go in a step at most: as dear as wiring.
const most_let = 64;
/// The same while under half of the tier is wired (a pause ended): a miss costs a fifth of a millisecond,
/// and the next ten words would have some 200 each.
const wire_all_ns = 200 * std.time.ns_per_ms;
/// The same for the driver's thread while a prompt is read, 50 times a second.
const wire_soon_ns = 10 * std.time.ns_per_ms;
/// So many tokens before a prompt's end the experts begin to be wired, and so long a word of it holds.
pub const soon_tokens = 1024;
const soon_ns = 15 * std.time.ns_per_s;
/// Experts whose pages other threads map at a time, before they are wired. False (tests): wired at once.
const most_mapping = 128;
pub var map_first: bool = true;
/// Without a step for so long, the experts are not wired any more.
pub var idle_ns: u64 = 5 * std.time.ns_per_s;
/// The CPU and the GPU share one power budget: what waits here sleeps, and few threads read. ZINC_XGPU_CALM=0,
/// to measure: it spins, and all threads read.
pub var calm: bool = true;
pub var calm_asked: bool = true;
/// How often memory is looked at, and how long it has to be enough before the experts are wired again.
const look_ns = 200 * std.time.ns_per_ms; // (ZINC_DEV_LOOK=ms, to compare)
pub var calm_ns: u64 = 10 * std.time.ns_per_s;
/// File pages of experts outside the tier that may stay in memory while the experts are computed here.
const window = 2 << 30;
/// Layers sent and not served: far fewer than the command buffers metal_hal.c keeps before it waits.
const most_open = 8;
const Fmt = struct { gu: u32, dn: u32 };
/// Rows of a round that are computed together (verify_dev.zig); a step has one.
pub const most_rows = 4;
const most_places = most_rows * xwrap.max_k;
/// What a layer's experts take and give, a row after another: x [rows][hidden], the router's logits
/// [rows][experts], and their sums y [rows][hidden].
const Rows = struct { x: Ptr, logits: Ptr, y: Ptr, n: usize = 1 };

/// The kernel's number of a layer's half; null: no kernel, or not all of one format and size.
fn fmtOf(ms: []const bpx.XMat, rows: usize, cols: usize) ?u32 {
    for (ms) |*m| if (m.kind != ms[0].kind or m.rows != rows or m.cols != cols) return null;
    return switch (ms[0].kind) {
        .bp2, .bp3, .q4, .q8 => ms[0].kind.bits(),
        else => null,
    };
}

pub const XGpu = struct {
    gpa: std.mem.Allocator,
    gpu: *Gpu,
    t: *xtier.Tiers,
    file: []?[4]metal.Wired, // [expert] its pieces
    off: At, // where a place's pieces begin
    stride: usize,
    fmt: []Fmt, // [layer]
    experts: usize,
    hidden: usize,
    inter: usize,
    k: usize,
    rot: ?*XRot,
    f: struct { route: hal.Func, find: hal.Func, quant: hal.Func, mx: hal.Func, act: hal.Func, sum: hal.Func },
    owned: [10]Ptr,
    miss: []align(std.heap.page_size_min) u8, // k places a row for those that are missing
    miss_at: metal.Wired,
    chosen: metal.Gate,
    ready: metal.Gate,

    pool: ?*Pool = null, // the step's
    log: ?*routes.Log = null, // and who wants to know what its rows routed to (spec_sel.zig)
    sent: u64 = 0, // layers sent, since the start: a layer's number in both counts
    served: u64 = 0,
    flushed: u64 = 0,
    li: [most_open]usize = undefined, // [number % most_open]
    rows: [most_open]usize = undefined,
    x_at: [most_open]Ptr = undefined,
    mu: std.atomic.Mutex = .unlocked, // a step (begin to end), or the driver's look between two
    last: u64 = 0, // when a step began or ended
    looked: u64 = 0,
    short: bool = false, // memory was short less than calm_ns ago
    short_at: u64 = 0,
    resting: bool = false, // nothing is wired but the places for the missing ones
    bytes: u64 = 0, // experts of the file with addresses
    rests: u64 = 0,
    layers_run: u64 = 0, // (tests, and what a run was made of)
    read_ns: u64 = 0,
    wire_ns: u64 = 0,
    missed: u64 = 0,
    computed: u64 = 0, // of them, those the processor computed (xgpu_read.zig)
    /// With look_where, the missing experts: all in memory; not, and the tier did not count on them; not, though it did.
    where: [3]u64 = @splat(0),
    look_where: bool = false,
    gone: u64 = 0, // experts the tier counts on whose pages macOS had taken
    room: Room = .{},
    order: []u32, // the experts, the most used first, as of `sorted`
    sorted: u64 = 0,
    next: usize = 0, // where in it the search for experts to wire goes on
    faults: u64 = 0, // when the step began to compute
    waited: u32 = 0, // those of the step before
    soon: u64 = 0, // when a prompt was near its end (0: no)
    pressed: u64 = 0, // when macOS last said that memory is short
    warned: xroom.Warned = .{},
    lab: xroom.Lab.Watch = .{},
    slowest: u64 = 0, // a round's time, those after the first 20
    rounds: u64 = 0,
    used: u64 = 0, // experts that layers used, each once a layer and round (missed: of them, not wired)
    books: xroom.Books = .{},
    peek: ?xpeek.Peek = null,

    /// Null: something stands in the way.
    fn init(gpa: std.mem.Allocator, gpu: *Gpu, model: *const Model, t: *xtier.Tiers) !?*XGpu {
        const c = &model.cfg;
        if (c.top_k > xwrap.max_k or c.hidden_size % 64 != 0 or c.moe_inter % 64 != 0) return null;
        const rotated = t.layers[0].rot != null;
        const n = t.hot.len;
        const fmt = try gpa.alloc(Fmt, t.layers.len);
        errdefer gpa.free(fmt);
        var len: [4]usize = @splat(0); // the largest of each piece
        for (fmt, t.layers) |*f, l| {
            const gu = fmtOf(l.gu, 2 * c.moe_inter, c.hidden_size);
            const dn = fmtOf(l.dn, c.hidden_size, c.moe_inter);
            if (gu == null or dn == null or (l.rot != null) != rotated) {
                gpa.free(fmt);
                return null;
            }
            f.* = .{ .gu = gu.?, .dn = dn.? };
            var rs: [4][]const u8 = undefined;
            _ = prefetch.ranges(l, &.{0}, &rs);
            for (&len, rs) |*a, p| a.* = @max(a.*, p.len);
        }
        var off: At = undefined;
        var at: usize = 0;
        for (&off, len) |*o, l| {
            o.* = at;
            at = std.mem.alignForward(usize, at + l, 64);
        }
        const stride = std.mem.alignForward(usize, at, std.heap.pageSize());
        const rot = if (rotated) try XRot.init(gpa, gpu, c.hidden_size, c.moe_inter) orelse return error.NoRotation else null;
        errdefer if (rot) |r| r.deinit(gpa);
        const file = try gpa.alloc(?[4]metal.Wired, n);
        errdefer gpa.free(file);
        @memset(file, null);
        const order = try gpa.alloc(u32, n);
        errdefer gpa.free(order);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        const miss = try vmem.mmap(null, most_rows * c.top_k * stride, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        errdefer vmem.munmap(miss);
        const chosen = metal.Gate.create() orelse return error.NoEvent;
        errdefer chosen.destroy();
        const ready = metal.Gate.create() orelse return error.NoEvent;
        errdefer ready.destroy();
        const k = c.top_k;
        const H = c.hidden_size;
        const I = c.moe_inter;
        var owned: [10]Ptr = @splat(0);
        errdefer for (owned) |p| if (p != 0) gpu.freeDev(p);
        for (&owned, [_]usize{ 1 + k, k, k * 2 * I, k * I / 4, k * I / 64, k * H, H / 4, H / 64, 3 * k * 8, n * 8 }) |*p, w| p.* = try gpu.allocFor(.scratch, if (p == &owned[9]) w else most_rows * w);
        const f: @FieldType(XGpu, "f") = .{
            .route = try gpu.func("k_route"),
            .find = try gpu.func("k_xl_find"),
            .quant = try gpu.func("k_xe_quant"),
            .mx = try gpu.func("k_xl_mx"),
            .act = try gpu.func("k_xe_act"),
            .sum = try gpu.func("k_xe_sum"),
        };
        const miss_at = B.wire(miss, .stays, gpu.stream) orelse return error.NotWired;
        errdefer B.unwire(miss_at);
        const x = try gpa.create(XGpu);
        x.* = .{ .gpa = gpa, .gpu = gpu, .t = t, .file = file, .order = order, .off = off, .stride = stride, .fmt = fmt, .experts = c.num_experts, .hidden = H, .inter = I, .k = k, .rot = rot, .miss = miss, .miss_at = miss_at, .chosen = chosen, .ready = ready, .owned = owned, .f = f };
        @memset(x.table(), nowhere);
        B.wireCommit();
        if (os.macMem()) |m| x.books.others = m.wired;
        if (round_log.wanted()) round_log.ask_facts = prof.facts;
        const pk = @min(xpeek.asked(), xwrap.max_k);
        if (pk > 0) x.peek = xpeek.Peek.init(gpa, gpu, model, most_open, most_rows, pk) catch null;
        x.last = os.monoNs();
        lock(&live_mu);
        defer live_mu.unlock();
        live = x;
        return x;
    }

    /// No step runs.
    pub fn deinit(x: *XGpu) void {
        {
            lock(&live_mu);
            defer live_mu.unlock();
            if (live == x) live = null;
        }
        B.syncStream(x.gpu.stream) catch {};
        x.letFile();
        _ = B.wireNamed(false, x.gpu.stream);
        B.unwire(x.miss_at);
        B.wireRest(false, x.gpu.stream); // (nothing is left in it: for the next one)
        B.wireCommit();
        count(0, 0);
        vmem.munmap(x.miss);
        x.chosen.destroy();
        x.ready.destroy();
        for (x.owned) |p| x.gpu.freeDev(p);
        if (x.peek) |*p| p.deinit(x.gpa, x.gpu);
        if (x.rot) |r| r.deinit(x.gpa);
        x.gpa.free(x.fmt);
        x.gpa.free(x.file);
        x.gpa.free(x.order);
        x.gpa.destroy(x);
    }

    /// A long idle time begins: the addresses go, too.
    pub fn release(x: *XGpu) void {
        lock(&x.mu);
        defer x.mu.unlock();
        B.syncStream(x.gpu.stream) catch {};
        x.setRest(true);
    }

    fn letFile(x: *XGpu) void {
        for (x.file, 0..) |w, i| if (w != null) x.let(i);
    }
    fn let(x: *XGpu, i: usize) void {
        for (x.file[i].?) |w| B.unwire(w);
        x.file[i] = null;
        x.table()[i] = nowhere;
        x.bytes -= x.t.expert_bytes[i];
    }

    /// Whether other programs need all of the memory: level 4 is macOS's last word before it ends programs, or
    /// by our own count nothing is left for experts. At its warning (2) a part goes back at once (xroom.zig).
    fn look(x: *XGpu, now: u64) bool {
        if (x.looked == 0 or now - x.looked >= lookNs()) {
            x.looked = now;
            const asked_at = round_log.clock();
            defer round_log.event(.look, asked_at);
            const mem = os.macMem();
            const lab = xroom.lab() != null;
            if (lab) if (mem) |m| if (x.lab.look(.{ .total = m.total, .wired = m.wired, .free = m.avail, .pressure = m.pressure }, m.swapins * m.page_size, m.swapouts * m.page_size, x.slowest, now))
                std.debug.print("zn: lab: {s}: every expert given back ({d:.1} GB wired, {d:.1} free, pressure {d}, slowest round {d} ms)\n", .{ @tagName(x.lab.why.?), gb(m.wired), gb(m.avail), m.pressure, x.slowest / std.time.ns_per_ms });
            if (mem) |m| if (!lab and m.pressure >= 2 and now -| x.pressed >= std.time.ns_per_s) {
                x.pressed = now;
                x.room.squeeze(x.bytes);
            };
            const tight = x.lab.why != null or if (short_test) |s| s else if (mem) |m| m.pressure >= 4 or
                (if (x.t.paged) |p| (if (p.room) |f| f(p.share.load(.acquire), @atomicLoad(u64, &p.cap, .monotonic)) == 0 else false) else false) else false;
            if (tight) x.short_at = now;
            x.short = tight or (x.short and now - x.short_at < calm_ns);
        }
        return x.short;
    }

    /// macOS can have the memory, or the trunk is wired again: the experts follow in pieces, as after a prompt.
    /// mu held, nothing sent that reads them.
    fn setRest(x: *XGpu, on: bool) void {
        if (x.resting == on) return;
        x.resting = on;
        if (on) {
            x.letFile();
            x.rests += 1;
        }
        B.wireRest(on, x.gpu.stream);
        if (on) {
            B.wireCommit();
            count(0, 0);
        }
    }
    fn count(experts: u64, trunk: u64) void {
        xpaged.wired.store(experts + trunk, .monotonic);
        xpaged.wired_trunk.store(trunk, .monotonic);
    }

    /// [expert] what the GPU looks up.
    fn table(x: *XGpu) []At {
        return @as([*]At, @ptrFromInt(x.owned[9]))[0..x.file.len]; // (not the tier's length: it may be gone by deinit)
    }
    fn words(p: Ptr, n: usize) []u32 {
        return @as([*]u32, @ptrFromInt(p))[0..n];
    }

    /// The bytes of experts that may be wired as the whole Mac's memory is now: of those that are, or with new ones.
    fn capNow(x: *XGpu, new: bool) u64 {
        const no_cap = std.math.maxInt(u64);
        if (xpaged.lab_room.load(.monotonic) > 0) return no_cap; // (the bench that looks for the edge)
        const m: xroom.Mac = if (mac_test) |f| f(x.bytes) else if (os.macMem()) |m|
            .{ .total = m.total, .wired = m.wired, .free = m.avail, .pressure = m.pressure }
        else
            return no_cap; // (the simulator)
        const percent = if (std.c.getenv("ZINC_XGPU_WIRED")) |v| std.fmt.parseInt(u64, std.mem.span(v), 10) catch xroom.usual_wired else xroom.usual_wired;
        const now = os.monoNs();
        const most = if (new) x.books.grow(m, x.bytes, percent, now, settle_ns) else x.books.keep(m, x.bytes, percent, now, settle_ns);
        return if (xroom.lab() != null) most else @min(most, x.warned.look(m.pressure, x.bytes, now));
    }

    /// Where every expert lies from now on: the one place that knows what they lie in. Before a step, or while
    /// a prompt is read, with nothing sent.
    fn refresh(x: *XGpu, step: bool) void {
        const short = x.look(x.last);
        if (x.resting and !short) x.books.woke(os.monoNs());
        x.setRest(short);
        if (short) return; // all of them are read, which macOS answers from the pages it still has
        const trunk, const changed = B.wireNamed(true, x.gpu.stream);
        defer count(x.bytes, trunk);
        x.books.see(x.bytes + trunk, os.monoNs(), settle_ns);
        // never more than the tier may hold now (it follows what other programs need, and can be ahead of `hot`)
        const budget = x.t.budget.load(.monotonic);
        var allowed: u64 = std.math.maxInt(u64);
        if (x.t.paged.?.room != null) allowed = if (xpaged.lab_room.load(.monotonic) > 0 or xroom.lab() != null) budget else if (step) x.room.step(budget, trunk, if (noFaults()) 0 else x.waited) else x.room.now(budget, trunk);
        const most = x.capNow(false);
        allowed = @min(allowed, most);
        calm = calm_asked;
        const let_go = if (x.bytes > most or x.last -| x.pressed < std.time.ns_per_s) x.file.len else most_let; // (short: now, not in pieces)
        if (prof.on) {
            prof.x.allowed = if (allowed == std.math.maxInt(u64)) 0 else allowed;
            prof.x.back = x.room.back;
        }
        const t0 = Gpu.now();
        if (x.last - x.sorted > std.time.ns_per_s) x.sort();
        var gone: usize = 0;
        for (x.file, x.t.hot, 0..) |w, *h, i| if (w != null and !@atomicLoad(bool, h, .monotonic) and gone < let_go) {
            x.let(i);
            gone += 1;
        };
        var last = x.order.len;
        while (x.bytes > allowed and gone < let_go and last > 0) {
            last -= 1;
            if (x.file[x.order[last]] == null) continue;
            x.let(x.order[last]);
            gone += 1;
        }
        prof.x.wired += gone;
        if (changed or gone > 0) x.commit();
        x.books.see(x.bytes + trunk, os.monoNs(), settle_ns);
        const time: u64 = if (!step) wire_soon_ns else if (x.bytes < @min(allowed, x.t.resident.load(.monotonic)) / 2) wire_all_ns else wire_ns;
        if (x.next >= x.order.len) x.next = 0;
        while (x.bytes < allowed and Gpu.now() - t0 < time) {
            // (before each piece: others take memory too)
            allowed = @min(allowed, x.capNow(true));
            const from = Gpu.now();
            const new = x.wirePiece(allowed, t0 + time);
            x.books.see(x.bytes + trunk, os.monoNs(), settle_ns);
            if (new == 0) break;
            x.commit();
            if (os.macMem()) |m| if (m.pressure >= 2) break;
            if (Gpu.now() - from < piece_ns) continue;
            prof.x.slow += 1;
            break;
        }
        if (x.t.ahead) |a| a.wake();
    }

    fn commit(x: *XGpu) void {
        _ = x;
        B.wireCommit();
        prof.x.commits += 1;
    }

    /// The most used first (the scores change under the tier's lock; an old one does no harm here).
    fn sort(x: *XGpu) void {
        x.sorted = x.last;
        x.next = 0;
        const s = x.gpa.alloc(f32, x.order.len) catch return;
        defer x.gpa.free(s);
        for (s, x.t.score) |*a, *b| a.* = @atomicLoad(f32, b, .monotonic);
        std.sort.pdq(u32, x.order, s, struct {
            fn f(v: []const f32, a: u32, b: u32) bool {
                return if (v[a] != v[b]) v[a] > v[b] else a < b;
            }
        }.f);
    }

    /// Up to `piece` experts of the tier that the GPU cannot reach yet, from order[x.next] on: how many got addresses.
    fn wirePiece(x: *XGpu, allowed: u64, until: u64) usize {
        const p = x.t.paged.?;
        var new: usize = 0;
        while (x.next < x.order.len and new < piece) : (x.next += 1) {
            const i = x.order[x.next];
            if (x.file[i] != null or !@atomicLoad(bool, &x.t.hot[i], .monotonic)) continue;
            if (x.bytes + x.t.expert_bytes[i] > allowed) {
                x.next = x.order.len;
                break;
            }
            var rs: [4][]const u8 = undefined;
            _ = prefetch.ranges(x.t.layers[i / x.experts], &.{@intCast(i % x.experts)}, &rs);
            // one whose pages are not in memory and mapped would hold the step up, so other threads see to that first
            if (map_first) if (x.t.ahead) |a| if (a.mapped[i].load(.acquire) != 2) {
                if (a.mapping.load(.monotonic) < most_mapping) a.map(i);
                continue;
            };
            if (x.t.ahead) |a| a.mapped[i].store(0, .monotonic);
            if (!x.inMemory(rs)) { // (macOS has taken it since)
                if (x.gone == 0) round_log.event(.gone, round_log.clock()); // (the first)
                x.gone += 1;
                if (x.t.ahead) |a| if (!p.unread[i].load(.monotonic)) a.ask(i, true); // (those are on their way)
                if (Gpu.now() < until) continue;
                break;
            }
            var got: [4]metal.Wired = undefined;
            for (&got, rs, 0..) |*g, r, k| g.* = B.wire(r, .rests, x.gpu.stream) orelse {
                for (got[0..k]) |y| B.unwire(y);
                x.next = x.order.len; // (Metal refuses more)
                return new;
            };
            x.file[i] = got;
            x.bytes += x.t.expert_bytes[i];
            new += 1;
            prof.x.wired += 1;
            for (&x.table()[i], got) |*a, g| a.* = g.at;
        }
        return new;
    }

    /// Whether macOS still has the expert's pages: it takes them in long runs, so a page in the middle of each
    /// large piece tells. (Asking about all 83 left time to wire a handful of experts a step.)
    fn inMemory(x: *XGpu, rs: [4][]const u8) bool {
        if (no_pages) return false;
        for ([_][]const u8{ rs[0], rs[2] }) |r| if ((filemap.inMemory(x.gpa, r[r.len / 2 ..][0..1]) orelse 1) == 0) return false;
        return true;
    }

    /// Before a step's layers, with nothing of an earlier step under way.
    fn begin(x: *XGpu, pool: ?*Pool) void {
        lock(&x.mu);
        x.pool = pool;
        if (pool) |p| p.calm.store(calm, .monotonic);
        x.last = os.monoNs();
        x.soon = 0;
        const wiring = round_log.clock();
        x.refresh(true);
        round_log.since(.wiring, wiring);
        x.faults = prof.majors();
        x.wire_ns += os.monoNs() - x.last;
        if (prof.on) prof.x.wiring += os.monoNs() - x.last;
        B.before_wait = .{ .ctx = x, .f = beforeWait };
        B.busy(false); // (one piece of the filler at a time until the first layer has chosen, too)
    }

    /// The step is over, or failed: then what the GPU still waits for is let through and thrown away.
    pub fn end(x: *XGpu) void {
        B.before_wait = null;
        defer x.log = null;
        if (x.pool) |p| p.calm.store(false, .monotonic);
        if (x.served != x.sent) x.giveUp();
        x.flushed = x.sent;
        round_log.sync(prof.syncs());
        const listed = round_log.wanted();
        const t0 = if (listed) os.monoNs() else 0;
        const f0 = if (listed) prof.pieces() else 0;
        B.syncStream(x.gpu.stream) catch {}; // (nothing is left of a step that went well)
        if (listed) round_log.waited(os.monoNs() - t0, null, prof.pieces() - f0);
        B.forget(x.gpu.stream);
        x.waited = std.math.lossyCast(u32, prof.majors() -| x.faults);
        x.rounds += 1;
        if (x.rounds > 20) x.slowest = @max(x.slowest, os.monoNs() -| x.last);
        if (listed) round_log.held(x.waited, x.bytes >> 20, x.room.back);
        if (x.rounds % 25 == 0 and debug_env.pfProf()) x.said();
        x.last = os.monoNs();
        x.mu.unlock();
        check.end();
    }

    /// Whether the GPU has layer li's expert e where it lies.
    const Held = struct {
        x: *XGpu,
        li: usize,
        fn f(h: Held, e: u32) bool {
            return h.x.table()[h.li * h.x.experts + e][0] != 0;
        }
    };

    fn said(x: *const XGpu) void {
        const ms = @as(f64, @floatFromInt(x.read_ns)) / 1e6;
        const k, const g, const u, const t = if (x.peek) |p| .{ p.k, p.guessed, p.used, p.in_time } else .{ 0, 0, 0, 0 };
        std.debug.print("zn: written tokens: {d} steps, {d} experts missing, {d:.0} ms waited for them; peek {d}: guessed {d}, used {d}, in time {d}, wasted {d}\n", .{ x.rounds, x.missed, ms, k, g, u, t, g - u });
    }

    /// Whether layer li of the running model is one of the tier's.
    pub fn has(x: *const XGpu, li: usize, bp: bpx.Layer) bool {
        return li < x.t.layers.len and x.t.layers[li].gu.ptr == bp.gu.ptr;
    }

    /// d.y = layer li's routed experts of d.xl, and the shared expert (d.shy): all of it sent, and what
    /// is known of earlier layers served.
    pub fn run(x: *XGpu, d: *Dev, c: anytype, li: usize, m: anytype, scale_done: bool) !void {
        const Beside = struct {
            d: *Dev,
            c: @TypeOf(c),
            m: @TypeOf(m),
            scale_done: bool,
            fn go(b: @This()) !void {
                try b.d.shared(b.c, b.m, b.scale_done);
            }
        };
        try x.layer(c, li, m, .{ .x = d.xl, .logits = d.xl + 4 * x.hidden, .y = d.y }, Beside{ .d = d, .c = c, .m = m, .scale_done = scale_done });
    }

    /// The same for the n rows of a round, at most most_rows (d.pf's buffers; the shared expert's scale is there).
    pub fn runRows(x: *XGpu, d: *Dev, c: anytype, li: usize, m: anytype, n: usize) !void {
        const Beside = struct {
            d: *Dev,
            c: @TypeOf(c),
            m: @TypeOf(m),
            n: usize,
            fn go(b: @This()) !void {
                try @import("batch_round.zig").shared(b.d, &b.d.pf, b.c, b.m, b.n, false);
            }
        };
        try x.layer(c, li, m, .{ .x = d.pf.x, .logits = d.pf.logits, .y = d.pf.y, .n = n }, Beside{ .d = d, .c = c, .m = m, .n = n });
    }

    /// Row t of a buffer with n 4-byte words a row.
    fn rowAt(p: Ptr, t: usize, n: usize) Ptr {
        return p + 4 * t * n;
    }

    fn layer(x: *XGpu, c: anytype, li: usize, m: anytype, r: Rows, beside: anytype) !void {
        const gpu = x.gpu;
        const s = gpu.stream;
        const bp = m.bp.?;
        std.debug.assert(r.n >= 1 and r.n <= most_rows);
        while (x.sent - x.served >= most_open) x.serve();
        const sel, const wts, const gu, const aq, const as, const yk, const xq, const xs, const list, const where = x.owned;
        const K = x.k;
        var k: u32 = @intCast(K);
        var H: u32 = @intCast(x.hidden);
        var I: u32 = @intCast(x.inter);
        // (one launch for all rows, everywhere here: the encoder runs launches one after another, a launch's rows at once)
        const rows: u32 = @intCast(r.n);
        {
            var l = r.logits;
            var e: u32 = @intCast(x.experts);
            var nm: u32 = @intFromBool(c.norm_topk_prob);
            var ps = sel;
            var pw = wts;
            var p = [_]?*anyopaque{ &l, &e, &k, &nm, &ps, &pw };
            try gpu.launch(x.f.route, .{ rows, 1, 1 }, .{ 32, 1, 1 }, 0, &p);
            var w = where + @sizeOf(At) * li * x.experts;
            var pl = list;
            var q = [_]?*anyopaque{ &ps, &w, &pl, &k };
            try gpu.launch(x.f.find, .{ 1, rows, 1 }, .{ 32, 1, 1 }, 0, &q);
        }
        x.li[x.sent % most_open] = li;
        x.rows[x.sent % most_open] = r.n;
        if (x.peek) |*p| try p.launch(gpu, x.f.route, x.sent, li, r.x, r.n, x.experts);
        x.x_at[x.sent % most_open] = r.x;
        x.sent += 1;
        x.chosen.signal(x.sent, s);
        // what needs nobody: the CPU reads meanwhile
        if (x.rot) |rot| {
            try rot.xToRows(r.x, xq, xs, bp.rot.?.gu_seed, r.n);
        } else {
            var px = r.x;
            var pq = xq;
            var ps = xs;
            var nH: u32 = @intCast(r.n * x.hidden);
            var p = [_]?*anyopaque{ &px, &pq, &ps, &nH };
            try gpu.launch(x.f.quant, .{ (nH / 64 + 7) / 8, 1, 1 }, .{ 256, 1, 1 }, 0, &p);
        }
        gpu.noBarrier(); // (the shared expert reads x too, and the routed ones nothing of it)
        try beside.go();
        gpu.noBarrier();
        const f = x.fmt[li];
        try x.matrices(0, r.n, false, f.gu, xq, xs, x.hidden, gu, 2 * x.inter, x.hidden);
        // (a command buffer a launch: the HAL would soon wait for one that waits for the CPU, both for ever)
        if (B.eager() or prof.each) x.serve();
        x.ready.wait(x.sent, s);
        try x.matrices(2, r.n, false, f.gu, xq, xs, x.hidden, gu, 2 * x.inter, x.hidden);
        {
            var pg = gu;
            var ps = sel;
            var pq = aq;
            var pa = as;
            if (x.rot) |rot| try rot.actRows(pg, ps, pq, pa, x.inter, K, bp.rot.?.dn_seed, r.n) else {
                var p = [_]?*anyopaque{ &pg, &ps, &pq, &pa, &I };
                try gpu.launch(x.f.act, .{ (I / 64 + 7) / 8, k, rows }, .{ 256, 1, 1 }, 0, &p);
            }
        }
        try x.matrices(1, r.n, true, f.dn, aq, as, x.inter, yk, x.hidden, x.inter);
        {
            var no: Ptr = 0;
            var py = yk;
            var pw = wts;
            var ps = sel;
            var y = r.y;
            var p = [_]?*anyopaque{ &py, &no, &no, &pw, &ps, &y, &H };
            try gpu.launch(x.f.sum, .{ (H + 255) / 256, rows, 1 }, .{ 256, 1, 1 }, 0, &p);
        }
        x.layers_run += 1;
        while (x.served < x.sent and x.chosen.value() > x.served) x.serve();
        if (x.sent - x.served <= 2) x.flush(); // the GPU is about to run out of work
    }

    /// One half of the experts in list `which` (k_xl_find's three) of n rows: the first half reads its row's x,
    /// the second its expert's own activations.
    fn matrices(x: *XGpu, which: usize, n: usize, second: bool, fmt: u32, xq: Ptr, xs: Ptr, xstride: usize, out: Ptr, rows: usize, cols: usize) !void {
        var list = x.owned[8] + @sizeOf(At) * x.k * which;
        var down: u32 = @intFromBool(second);
        var q = xq;
        var s = xs;
        var st: u64 = xstride;
        var o = out;
        var r: u32 = @intCast(rows);
        var c: u32 = @intCast(cols);
        var f = fmt;
        var share: u32 = @intCast(if (second) 1 else x.k);
        var p = [_]?*anyopaque{ &list, &down, &q, &s, &st, &o, &r, &c, &f, &share };
        try x.gpu.launch(x.f.mx, .{ xwrap.groups(rows, cols), @intCast(x.k), @intCast(n) }, .{ 256, 1, 1 }, 0, &p);
    }

    fn flush(x: *XGpu) void {
        if (x.flushed == x.sent) return;
        const t0 = round_log.clock();
        B.flushStream(x.gpu.stream);
        round_log.since(.sending, t0);
        x.flushed = x.sent;
        // (ZINC_DEV_HOLD=1, to compare: no filler from the first launches of a step on, not from its first layer's choice)
        if (hold == null) hold = std.c.getenv("ZINC_DEV_HOLD") != null;
        if (hold.?) B.busy(true);
    }

    fn beforeWait(ctx: *anyopaque) void {
        const x: *XGpu = @ptrCast(@alignCast(ctx));
        while (x.served < x.sent) x.serve();
    }

    /// A row's three lists (k_xl_find).
    fn lists(x: *XGpu, row: usize) []At {
        return @as([*]At, @ptrFromInt(x.owned[8] + @sizeOf(At) * 3 * x.k * row))[0 .. 3 * x.k];
    }

    /// The oldest layer not served: its missing experts read, and the GPU let on.
    fn serve(x: *XGpu) void {
        const no = x.served + 1;
        if (x.flushed < no) x.flush();
        const listed = round_log.wanted();
        const t0 = if (prof.on or listed) os.monoNs() else 0;
        const f0 = if (listed) prof.pieces() else 0;
        var spins: u32 = 0;
        while (x.chosen.value() < no) {
            spins +%= 1;
            // (a failed command buffer signals nothing; the wait after this one reports it)
            if (calm and spins > 16) {
                if (!x.chosen.sleep(no, 20) and B.broken(x.gpu.stream)) return x.giveUp();
                continue;
            }
            if (spins % (1 << 16) == 0 and B.broken(x.gpu.stream)) return x.giveUp();
            std.atomic.spinLoopHint();
        }
        if (prof.on) prof.x.wait += os.monoNs() - t0;
        if (listed and os.monoNs() - t0 > 5 * std.time.ns_per_ms) round_log.event(.wait, t0);
        if (listed) round_log.waited(os.monoNs() - t0, x.li[x.served % most_open], prof.pieces() - f0);
        B.busy(false);
        prof.chose(x.li[x.served % most_open]);
        const li = x.li[x.served % most_open];
        var r: reads.Job = .{ .x = x, .li = li };
        var sel: [most_places]u32 = undefined; // each expert once (the next layer writes over the table)
        var ns: usize = 0;
        var gaps: [most_places]reads.Gap = undefined;
        var ng: usize = 0;
        for (0..x.rows[x.served % most_open]) |t| {
            const chose = words(rowAt(x.owned[0], t, 1 + x.k), 1 + x.k);
            const n = @min(chose[0], x.k);
            for (chose[1..][0..n], x.lists(t)[0..n], 0..) |e, w, i| {
                if (e >= x.experts) return x.giveUp(); // (what chose has failed)
                if (std.mem.findScalar(u32, sel[0..ns], e) == null) {
                    sel[ns] = e;
                    ns += 1;
                }
                if (w[0] != 0) continue;
                const at = std.mem.findScalar(u32, r.e[0..r.n], e) orelse new: {
                    r.e[r.n] = e;
                    r.n += 1;
                    break :new r.n - 1;
                };
                gaps[ng] = .{ .row = t, .i = i, .r = at };
                ng += 1;
            }
        }
        if (x.log) |g| x.tell(g, li, x.rows[x.served % most_open]);
        if (x.peek) |*p| {
            for (r.e[0..r.n]) |e| if (p.has(li, e)) {
                var rs: [4][]const u8 = undefined;
                _ = prefetch.ranges(x.t.layers[li], &.{e}, &rs);
                p.used += 1;
                p.in_time += @intFromBool(x.inMemory(rs));
            };
            const next = li + 1;
            const none = x.resting or x.t.ahead == null;
            p.take(x.served, next, if (none) 0 else x.rows[x.served % most_open], x.experts, Held{ .x = x, .li = next }, Held.f);
        }
        const t1 = if (prof.on or x.look_where) x.lookMissing(li, r.e[0..r.n]) else 0;
        const t2 = os.monoNs();
        const reading = round_log.clock();
        r.gaps = gaps[0..ng];
        r.run(x.x_at[x.served % most_open]);
        for (r.gaps) |g| {
            if (r.here[g.r]) continue; // (computed)
            var v: At = undefined;
            for (&v, x.off) |*a, b| a.* = x.miss_at.at + g.r * x.stride + b;
            x.lists(g.row)[x.k + g.i] = v;
            x.lists(g.row)[2 * x.k + g.i] = v;
        }
        round_log.since(.reads, reading);
        x.served = no;
        x.ready.set(no);
        B.busy(true); // (until the next layer has chosen)
        prof.went();
        if (prof.on) prof.x.reads += os.monoNs() - t1;
        x.missed += r.n;
        x.used += ns;
        for (r.here[0..r.n]) |h| x.computed += @intFromBool(h);
        x.read_ns += os.monoNs() - t2;
        x.t.noteAt(li, sel[0..ns]); // (counted; what is not in memory is read ahead from now on)
    }

    /// The experts layer li's n rows chose, for the depth of the next drafts. (Before they count as used.)
    fn tell(x: *XGpu, g: *routes.Log, li: usize, n: usize) void {
        var all: [most_places]u32 = undefined;
        for (0..n) |t| {
            const chose = words(rowAt(x.owned[0], t, 1 + x.k), 1 + x.k);
            if (chose[0] != x.k) return;
            @memcpy(all[t * x.k ..][0..x.k], chose[1..]);
        }
        g.put(li, n, all[0 .. n * x.k], x.k);
    }

    /// To measure: which of them the drive has to give. When the reads begin.
    fn lookMissing(x: *XGpu, li: usize, es: []const u32) u64 {
        prof.x.missing += es.len;
        for (es) |e| {
            var in: usize = 0;
            defer x.where[in] += 1;
            var rs: [4][]const u8 = undefined;
            _ = prefetch.ranges(x.t.layers[li], &.{e}, &rs);
            for (rs) |r| {
                const lo = std.mem.alignBackward(usize, @intFromPtr(r.ptr), std.heap.pageSize());
                const hi = std.mem.alignForward(usize, @intFromPtr(r.ptr) + r.len, std.heap.pageSize());
                if (filemap.inMemory(x.gpa, r)) |n| if (n * std.heap.pageSize() < hi - lo) {
                    prof.x.from_drive += 1;
                    in = if (@atomicLoad(bool, &x.t.hot[li * x.experts + e], .monotonic)) 2 else 1;
                    break;
                };
            }
        }
        return os.monoNs();
    }

    fn giveUp(x: *XGpu) void {
        x.served = x.sent;
        x.ready.set(x.sent);
    }
};

/// The one that lives: for the driver's thread.
var live: ?*XGpu = null;
var live_mu: std.atomic.Mutex = .unlocked;

fn lock(m: *std.atomic.Mutex) void {
    while (!m.tryLock()) std.atomic.spinLoopHint();
}

/// The tier's driver, many times a second: between the turns, or when memory is short, macOS gets the
/// experts' memory back. A step that runs looks for itself.
pub fn rest() void {
    if (!live_mu.tryLock()) return;
    defer live_mu.unlock();
    const x = live orelse return;
    if (!x.mu.tryLock()) return;
    defer x.mu.unlock();
    const now = os.monoNs();
    if (x.soon != 0) {
        if (now -| x.soon < soon_ns) {
            x.last = now;
            return x.refresh(false);
        }
        x.soon = 0;
    }
    if (x.resting) return;
    if (x.look(now) or now - x.last >= idle_ns) x.setRest(true);
}

/// Tests: macOS has taken the pages of every expert.
pub var no_pages: bool = false;

/// Tests: memory is short, or not.
pub var short_test: ?bool = null;

var hold: ?bool = null; // (ZINC_DEV_HOLD)
/// So long macOS's count of wired memory may take to follow.
pub var settle_ns: u64 = 500 * std.time.ns_per_ms;

/// Tests: the Mac's memory while so many bytes of experts are wired.
pub var mac_test: ?*const fn (held: u64) xroom.Mac = null;

/// ZINC_DEV_NO_FAULTS=1, to compare: page faults do not lower what may be wired. (They are counted for the whole
/// process, so those of the threads that map experts to be wired next are among them.)
fn noFaults() bool {
    if (no_faults == null) no_faults = std.c.getenv("ZINC_DEV_NO_FAULTS") != null;
    return no_faults.?;
}
var no_faults: ?bool = null;
fn gb(n: u64) f64 {
    return @as(f64, @floatFromInt(n)) / 1e9;
}

fn lookNs() u64 {
    if (look_dev == 0) look_dev = if (std.c.getenv("ZINC_DEV_LOOK")) |v| (std.fmt.parseInt(u64, std.mem.span(v), 10) catch 200) * std.time.ns_per_ms else look_ns;
    return look_dev;
}
var look_dev: u64 = 0;

/// Tests: on, whatever the environment says.
pub var on_test: ?bool = null;

pub fn asked() bool {
    return on_test orelse if (std.c.getenv("ZINC_XGPU")) |v| v[0] != '0' else hal.mac_gpu;
}

/// The processor reads a prompt and is near its end: the experts are wired beside it, so that the first word
/// finds them.
pub fn soon(d: *Dev, model: *const Model) void {
    if (!made(d, model)) return;
    const x = d.xs.?;
    lock(&x.mu);
    defer x.mu.unlock();
    x.soon = os.monoNs();
}

/// Before a step's layers: whether they run here (d.xs). `end` when it is over.
pub fn begin(d: *Dev, model: *const Model, pool: ?*Pool, log: ?*routes.Log) bool {
    if (!made(d, model)) return false;
    check.begin();
    d.xs.?.begin(pool);
    d.xs.?.log = log;
    return true;
}

fn made(d: *Dev, model: *const Model) bool {
    if (d.xs_off or tape.mode != .off or !asked()) return false; // (a tape cannot carry addresses)
    const t = xtier.current orelse return false;
    if (t.paged == null) return false;
    const bp = model.layers[0].moe.bp orelse return false;
    if (t.layers.len != model.layers.len or t.layers[0].gu.ptr != bp.gu.ptr) return false; // (a draft head)
    if (d.xs) |x| if (x.t != t) {
        x.deinit();
        d.xs = null;
    };
    if (d.xs == null) {
        if (std.c.getenv("ZINC_XGPU_CALM")) |v| calm_asked = v[0] != '0';
        var why: []const u8 = "no kernel for them";
        d.xs = XGpu.init(d.gpa, d.gpu, model, t) catch |e| no: {
            why = @errorName(e);
            break :no null;
        };
        d.xs_off = d.xs == null;
        if (d.xs != null) t.paged.?.widen(window);
        if (!@import("builtin").is_test) if (d.xs_off) std.debug.print("zn: experts stay on the CPU ({s})\n", .{why}) else std.debug.print("zn: the GPU computes the experts where they lie, in the mapped file\n", .{});
    }
    return d.xs != null;
}

test {
    if (hal.metal) _ = @import("xgpu_test.zig");
    _ = reads;
}
