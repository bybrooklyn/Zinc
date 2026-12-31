//! The engram table's part of a step.
const hal = @import("../../../hardware/hal.zig");
pub const State = @import("../../../models/qwen4/state.zig").State;
pub const ple = @import("../../../engram/ple.zig");
const devstep = @import("../devstep.zig");
const Ptr = devstep.Ptr;
const PleDev = devstep.PleDev;
pub const Dev = devstep.Dev;
const hostBuf = devstep.hostBuf;
pub const off = Dev.off;

pub fn push(d: *Dev, st: *const State) !void {
    // the PLE rings stay host-authoritative until a GPU PLE step uploads them: another
    // state's resident rings come back first, this state's go stale-by-design (dropped)
    if (d.ple_state) |old| if (!pleIs(old, @constCast(st))) try d.plePull(old);
    d.pleInvalidate(@constCast(st));
    if (d.ad) |a| a.hostMoved();
    for (st.layers, d.gdn) |*ls, g| {
        if (g) |gd| {
            try d.gpu.put(gd.s, ls.gdn.?.s);
            try d.gpu.put(gd.hist, ls.gdn.?.hist);
        }
    }
}

/// GDN state GPU -> host (before the CPU prefills or snapshots again).
pub fn pull(d: *Dev, st: *State) !void {
    for (st.layers, d.gdn) |*ls, g| {
        if (g) |gd| {
            try d.gpu.get(ls.gdn.?.s, gd.s);
            try d.gpu.get(ls.gdn.?.hist, gd.hist);
        }
    }
    try d.plePull(st);
}

/// The resident PLE rings (ple_state's) back to their host buffers; a no-op for any
/// other state (its host rings are current). Call before anything reads a host ring:
/// snapshots, multi-row rounds, prefills and host steps (ple.zig step, prefill uses).
/// a and b are the same state (a State copied by value keeps its ring buffers), so
/// every PLE layer's ring must be the other's.
pub fn pleIs(a: *const State, b: *const State) bool {
    if (a == b) return true;
    if (a.layers.len != b.layers.len) return false;
    var any = false;
    for (a.layers, b.layers) |*la, *lb| {
        if (la.ple) |pa| {
            const pb = lb.ple orelse return false;
            if (pa.ring.ptr != pb.ring.ptr or pa.ring.len != pb.ring.len) return false;
            any = true;
        } else if (lb.ple != null) return false;
    }
    return any;
}

pub fn plePull(d: *Dev, st: *State) !void {
    const cur = d.ple_state orelse return;
    if (!pleIs(cur, st)) return;
    d.ple_state = null; // the host is authoritative again, even if a copy below fails
    for (st.layers, d.pledev) |*ls, pd| {
        if (ls.ple) |*ps| if (pd) |p| try d.gpu.get(ps.ring, p.ring);
    }
}

/// Pull only layer li's resident PLE ring back to host while keeping d.ple_state intact,
/// so a single CPU fallback layer stays O(1) without invalidating other GPU PLE layers.
pub fn plePullLayer(d: *Dev, st: *State, li: usize) !bool {
    const cur = d.ple_state orelse return false;
    if (!pleIs(cur, st)) return false;
    if (li >= d.pledev.len) return false;
    const pd = d.pledev[li] orelse return false;
    if (st.layers[li].ple) |*ps| {
        try d.gpu.get(ps.ring, pd.ring);
        return true;
    }
    return false;
}

/// Push layer li's updated host PLE ring back to its resident VRAM ring.
pub fn plePushLayer(d: *Dev, st: *State, li: usize) !void {
    const cur = d.ple_state orelse return;
    if (!pleIs(cur, st)) return;
    if (li >= d.pledev.len) return;
    const pd = d.pledev[li] orelse return;
    if (st.layers[li].ple) |*ps| try d.gpu.put(pd.ring, ps.ring);
}

/// Drop st's claim on the resident rings without copying: the host was just rewritten
/// (a reset, a snapshot restore), so the device rings are stale.
pub fn pleInvalidate(d: *Dev, st: *State) void {
    if (d.ple_state) |cur| if (pleIs(cur, st)) {
        d.ple_state = null;
    };
}

/// Layer li's PLE buffers, made once (weights up, ring zeroed: the copy in on sync-in).
pub fn pleLayer(d: *Dev, c: anytype, p: anytype, ps: anytype, li: usize) !PleDev {
    if (d.pledev[li]) |pd| return pd;
    try d.gpu.segEnd(); // allocations sync the stream: not inside a graph capture
    try d.owned.ensureUnusedCapacity(d.gpa, 8); // (the appends below cannot fail)
    const H = c.hidden_size;
    const H4 = H * c.hc_count;
    const frames = ps.ring.len / H4;
    var made: [8]Ptr = undefined;
    var nmade: usize = 0;
    errdefer for (made[0..nmade]) |x| d.gpu.freeDev(x);
    const A = struct {
        fn f(dv: *Dev, bag: *[8]Ptr, bn: *usize, n: usize) !Ptr {
            const x = try dv.gpu.allocFor(.step, n);
            bag[bn.*] = x;
            bn.* += 1;
            return x;
        }
        fn up(dv: *Dev, bag: *[8]Ptr, bn: *usize, v: []const f32) !Ptr {
            const x = try f(dv, bag, bn, v.len);
            try dv.gpu.put(x, v);
            return x;
        }
    };
    const alloc = A.f;
    const up = A.up;
    const pd: PleDev = .{
        .emb = try alloc(d, &made, &nmade, c.ple_embed_dim + 1), // +1 word for ring pos
        .kv = try alloc(d, &made, &nmade, H4 + H),
        .key1p = try up(d, &made, &nmade, p.key1p),
        .query1p = try up(d, &made, &nmade, p.query1p),
        .conv1p = try up(d, &made, &nmade, p.conv1p),
        .convw = try up(d, &made, &nmade, p.conv),
        .scratch = try alloc(d, &made, &nmade, H4),
        .ring = try alloc(d, &made, &nmade, frames * H4),
        .frames = frames,
    };
    for (made[0..nmade]) |x| d.owned.appendAssumeCapacity(x);
    d.pledev[li] = pd;
    return pd;
}

/// Ensure st owns the VRAM PLE rings (pulling any previous state's rings back and
/// uploading st's rings on first claim or when layer li's device ring was just made).
pub fn pleClaim(d: *Dev, st: *State, pd: PleDev, ps: *ple.PleState, fresh: bool) !void {
    if (d.ple_state == null or !pleIs(d.ple_state.?, st)) {
        if (d.ple_state) |old| try d.plePull(old);
        for (st.layers, d.pledev) |*ls, pdl| if (ls.ple) |*psl| if (pdl) |pl| {
            try d.gpu.put(pl.ring, psl.ring);
        };
        d.ple_state = st;
    } else if (fresh) {
        try d.gpu.put(pd.ring, ps.ring);
    }
}

/// host_ple, the gather's landing buffer, page-locked and mapped for puts by kernel.
/// Made at the first GPU PLE step only (ZINC_PLE_GPU=1), so handoff keeps its slots for
/// batch_pp when the PLE core runs on the CPU. With no free handoff slot the puts from
/// it are copies (Handoff.map does nothing): still correct, just not by kernel.
pub fn pleHost(d: *Dev, c: anytype) !void {
    if (d.host_ple.len != 0) return;
    d.host_ple = try hostBuf(d.gpa, &d.pinned[2], @max(1, d.pledev.len * (c.ple_embed_dim + 1)));
    d.gpu.hand.map(d.pinned[2]);
}

/// One token's PLE layer on the GPU (ple.zig step without the streams round trips):
/// gather on the host, the two projections and k_ple_core in VRAM, the ring resident.
/// False (nothing touched) when this layer cannot run there: the caller takes the CPU path.
pub fn pleStep(d: *Dev, c: anytype, st: *State, p: anytype, ps: *ple.PleState, token: u32, li: usize) !bool {
    const gpu = d.gpu;
    if (d.ple_off or hal.metal or hal.hip) return false; // (no k_ple_core on Metal/HIP)
    if (gpu.find(p.key) == null or gpu.find(p.value) == null) return false;
    if (d.k_ple == null) {
        d.k_ple = gpu.func("k_ple_core") catch {
            d.ple_off = true;
            return false;
        };
        d.k_ple_p = gpu.func("k_ple_core_p") catch null;
    }
    const fresh = d.pledev[li] == null;
    const pd = d.pleLayer(c, p, ps, li) catch {
        d.ple_off = true;
        return false;
    };
    try pleHost(d, c);
    if (d.ple_state == null or !pleIs(d.ple_state.?, st)) { // sync this state's rings in
        if (d.ple_state) |old| try d.plePull(old);
        // every layer that has a device ring takes this state's (the others hold the
        // previous state's content: one claim covers them all)
        for (st.layers, d.pledev) |*ls, pdl| if (ls.ple) |*psl| if (pdl) |pl| {
            try gpu.put(pl.ring, psl.ring);
        };
        d.ple_state = st;
    } else if (fresh) {
        // a layer's first GPU step while the claim holds: its ring is new, the host's is
        try gpu.put(pd.ring, ps.ring);
    }
    var H: u32 = @intCast(c.hidden_size);
    const H4 = c.hidden_size * c.hc_count;
    const E = c.ple_embed_dim;
    const hp = d.host_ple[li * (E + 1) ..][0 .. E + 1];
    // the gather on the host, into this layer's page-locked ring: the put is a kernel in
    // the segment (no copy call, no segment end), as host_y's puts are
    ple.gather(c, st, p, ps, token, hp[0..E]);
    @memcpy(st.ple_emb[0..E], hp[0..E]);
    var pos: u32 = @intCast(ps.next);
    hp[E] = @bitCast(pos);
    try gpu.put(pd.emb, hp);
    try gpu.mvDevMany(&.{ p.key, p.value }, pd.emb, pd.kv);
    var streams = d.streams;
    var key = pd.kv;
    var value = off(pd.kv, H4);
    var key1p = pd.key1p;
    var query1p = pd.query1p;
    var conv1p = pd.conv1p;
    var convw = pd.convw;
    var scratch = pd.scratch;
    var ring = pd.ring;
    var frames: u32 = @intCast(pd.frames);
    var hc: u32 = @intCast(c.hc_count);
    var K: u32 = @intCast(p.kernel);
    var dil: u32 = @intCast(p.dilation);
    var eps: f32 = c.rms_norm_eps;
    if (d.k_ple_p) |kp| {
        var pos_ptr = off(pd.emb, E);
        var pa = [_]?*anyopaque{ &streams, &key, &value, &key1p, &query1p, &conv1p, &convw, &scratch, &ring, &pos_ptr, &frames, &H, &hc, &K, &dil, &eps };
        try gpu.launch(kp, .{ hc, 1, 1 }, .{ 1024, 1, 1 }, 0, &pa);
    } else {
        // fallback without k_ple_core_p: ring position changes every token
        try gpu.segEnd();
        const graphs = gpu.graphs_on;
        gpu.graphs_on = false;
        defer gpu.graphs_on = graphs;
        var pa = [_]?*anyopaque{ &streams, &key, &value, &key1p, &query1p, &conv1p, &convw, &scratch, &ring, &pos, &frames, &H, &hc, &K, &dil, &eps };
        try gpu.launch(d.k_ple.?, .{ hc, 1, 1 }, .{ 1024, 1, 1 }, 0, &pa);
    }
    ps.next = (ps.next + 1) % pd.frames;
    d.ple_steps += 1;
    return true;
}
