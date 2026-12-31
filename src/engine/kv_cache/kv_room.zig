//! The context limit is a cap: before a request, its KV (prompt + max_tokens) must fit
//! in the RAM free now. BF16 stays exact while it fits, whatever `nvfp4_after` says;
//! only when BF16 would not fit does a request past `nvfp4_after` encode NVFP4 from the
//! first token (never BF16 first, so one long paste cannot be killed mid-prefill after
//! spending BF16-sized pages). At or below `nvfp4_after` — or with it `never` — BF16 or
//! refuse. If neither codec fits, error.ContextTooLargeForMemory up front, with
//! `last_fit` the token count that does fit (no swapping, no OOM).
const std = @import("std");
const cgroup = @import("../../operating_systems/linux/cgroup.zig");
const State = @import("../models/qwen4/state.zig").State;
const KvCodec = @import("../models/qwen4/state.zig").KvCodec;
const Model = @import("../models/qwen4/model.zig").Model;
const attn = @import("../attention/sparse/attn.zig");
const nvfp4 = @import("nvfp4.zig");
const int8kv = @import("int8kv.zig");
const bf16ToF32 = @import("../../model_files/packages/safetensors.zig").bf16ToF32;

/// --kv-nvfp4-after N: below N tokens KV stays BF16 (exact); maxInt: never switch.
pub var nvfp4_after: usize = 131072;
/// Tokens whose BF16 K/V the card holds for every attention layer (placement's plan; 0: not
/// known). Past it layers fall to the CPU one by one, and a token takes twice as long.
pub var card_fit: usize = 0;
/// Past this many held tokens a conversation goes on in NVFP4, which the card holds 3.5 times as
/// many of. ZINC_KV_FAST=N, or `card` for card_fit; maxInt: only when RAM asks for it.
pub var fast_from: usize = std.math.maxInt(usize);

/// Tokens a conversation can have at about full speed: the plan's room, which is counted in BF16,
/// in the codec chats are kept in. (Past it attention stays on the card at the expert cache's cost.)
pub fn cardCtx() usize {
    const codec = start_codec orelse @import("../models/qwen4/state.zig").kvCodecEnv();
    return if (codec == .nvfp4 or fast_from != std.math.maxInt(usize)) card_fit * 3 else if (codec == .int8) card_fit / 10 * 17 else card_fit;
}

pub fn fastEnv() void {
    const v = std.mem.span(@import("../../operating_systems/pc.zig").c.getenv("ZINC_KV_FAST") orelse return);
    fast_from = if (std.mem.eql(u8, v, "card")) (if (card_fit > 0) card_fit else std.math.maxInt(usize)) else std.fmt.parseInt(usize, v, 10) catch return;
}

/// Reply tokens a request is checked for (a client's max_tokens may be the whole context).
pub var reply_horizon: usize = 32768;

/// The least reply worth admitting once prompt + horizon does not fit: an eighth of the
/// horizon (4096). Session.room admits with the reply cut to what fits above it, else refuses.
pub fn replyFloor() usize {
    return reply_horizon / 8;
}
/// RAM left free after a request's KV. Applied to free RAM only (check), never to the
/// --ram/--lite KV share: that share is already money spent, not slack.
pub var margin: u64 = 1 << 30;
/// Free RAM now (null: unknown, no check); tests replace it.
pub var avail: *const fn () ?u64 = procAvail;

/// --kv-nvfp4-after's value: a token count, or never/off.
pub fn parseAfter(v: []const u8) ?usize {
    if (std.mem.eql(u8, v, "never") or std.mem.eql(u8, v, "off")) return std.math.maxInt(usize);
    return std.fmt.parseInt(usize, v, 10) catch null;
}

/// --kv int8 (ZINC_KV=int8): start in int8 KV; bf16|nvfp4 too. Anything else (incl.
/// f32: no caller sets kv_f32 from --kv) is refused by returning null.
pub fn codecOf(v: []const u8) ?KvCodec {
    if (std.mem.eql(u8, v, "int8")) return .int8;
    if (std.mem.eql(u8, v, "nvfp4")) return .nvfp4;
    if (std.mem.eql(u8, v, "bf16")) return .bf16;
    return null;
}

/// KV bytes a token over every attention layer.
pub fn tokenBytes(model: *const Model, codec: KvCodec) usize {
    const c = &model.cfg;
    return attnLayers(model) * attn.kvBytesPerToken(codec, c.head_dim, c.num_kv_heads);
}

/// Index key bytes a group over every attention layer.
pub fn groupBytes(model: *const Model) usize {
    return attnLayers(model) * 4 * model.cfg.idx_head_dim;
}

fn attnLayers(model: *const Model) usize {
    var n: usize = 0;
    for (model.layers) |l| n += @intFromBool(l.kind == .indexed_attention);
    return n;
}

pub const Need = struct {
    held: usize, // tokens in the state
    total: usize, // after the request
    codec: KvCodec,
    bf16_tok: usize,
    nv_tok: usize,
    i8_tok: usize = 0, // int8 bytes a token (0: untracked, costed as NVFP4)
    key_tok: usize, // index keys a token (codec-free)
    avail: ?u64,
    after: usize = 131072,
    margin: u64 = 1 << 30,
    fast: usize = std.math.maxInt(usize), // held tokens from which NVFP4 is the faster one
};

/// keep: the codec as is; nvfp4: re-encode first.
pub const Choice = enum { keep, nvfp4 };

/// Tokens that fit when the last check refused (prompt + reply); null: not refused.
/// Advisory text for the refusal message; written by the checking thread.
pub var last_fit: ?usize = null;

/// Buffer for refusalText's formatted count (ChatFailure outlives the error frame).
/// Threadlocal: concurrent refusals on two connections must not tear each other's text.
pub threadlocal var refusal_buf: [512]u8 = undefined;

/// The refusal a client sees: how many tokens fit now, and what to do about it.
pub fn refusalText(fit: ?usize, out: []u8) []const u8 {
    const f = fit orelse last_fit orelse return "context too large for available memory (free RAM, or --kv-nvfp4-after to allow 4-bit KV sooner)";
    return std.fmt.bufPrint(out, "context too large for available memory: at most {d} tokens (prompt + reply) fit now; free RAM, /clear or /undo, or lower --kv-nvfp4-after", .{f}) catch "context too large for available memory";
}

fn fitsTok(n: Need, tok: usize, freed: u64) bool {
    const free = n.avail orelse return true; // unknown RAM: nothing to refuse on
    const grow: u64 = n.total -| n.held;
    return grow * (tok + n.key_tok) + n.margin <= free +| freed;
}

/// Refuse, recording in last_fit the largest total (held + growth) whose KV at `tok`
/// bytes a token fits the same budget fitsTok used.
fn refuse(n: Need, tok: usize, freed: u64) error{ContextTooLargeForMemory} {
    const free = n.avail orelse return error.ContextTooLargeForMemory;
    const budget = (free +| freed) -| n.margin;
    const per: u64 = tok + n.key_tok;
    const grow_fit: u64 = if (per == 0) std.math.maxInt(u64) else budget / per;
    last_fit = n.held +| @min(grow_fit, @as(u64, std.math.maxInt(usize)) -| n.held);
    return error.ContextTooLargeForMemory;
}

/// KV bytes a token in the state's codec as it is.
fn curTok(n: Need) usize {
    return switch (n.codec) {
        .bf16 => n.bf16_tok,
        .nvfp4 => n.nv_tok,
        .int8 => if (n.i8_tok > 0) n.i8_tok else n.nv_tok,
    };
}

pub fn decide(n: Need) error{ContextTooLargeForMemory}!Choice {
    last_fit = null;
    const cur = curTok(n);
    const freed: u64 = if (n.codec != .nvfp4) @as(u64, n.held) * (cur -| n.nv_tok) else 0;
    if (n.codec == .bf16 and n.held > n.fast and n.nv_tok < n.bf16_tok and fitsTok(n, n.nv_tok, freed)) return .nvfp4;
    // BF16 first: a request that fits in BF16 stays exact, past `after` or not
    // (NVFP4 loses the GPU prefill-attention path, prefill_dev.zig). Once BF16
    // would not fit: past `after`, NVFP4 from the first (new) token if it fits;
    // at or below it, BF16 or refuse (nvfp4_after = never refuses instead).
    if (fitsTok(n, cur, 0)) return .keep;
    if (n.codec != .nvfp4 and n.nv_tok < cur and n.total > n.after) {
        if (fitsTok(n, n.nv_tok, freed)) return .nvfp4;
        return refuse(n, n.nv_tok, freed);
    }
    return refuse(n, cur, 0);
}

/// decide for st growing to `total` tokens. The budget is free RAM now (less the warm
/// start's pending experts copy), capped so the held KV plus this request stays within
/// `--ram`/`--lite`'s KV + sessions shares when a budget is in force: a long prefill
/// is refused before it starts, not OOM-killed. Counting the held share (rather than
/// the gross budget as if all of it were free) keeps an existing conversation's
/// NVFP4 rescue reachable: its held tokens already occupy part of the share.
/// The margin is taken off free RAM only, and folded into avail with margin 0 for
/// decide: a capped share is already-spent money, and subtracting 1 GiB from a
/// share smaller than that (--lite's is 768 MiB) would refuse every request.
pub fn check(model: *const Model, st: *const State, total: usize) !Choice {
    if (st.kv_f32) return .keep;
    return decide(need(model, st, total));
}

/// The most tokens st can hold, counted as check() counts them: in its codec as it is, or
/// with `as` .nvfp4 after the switch check() chose (the held BF16 rows' bytes freed);
/// maxInt when free RAM is unknown. A reply is cut there (finish "length").
pub fn reach(model: *const Model, st: *const State, total: usize, as: Choice) usize {
    if (st.kv_f32) return std.math.maxInt(usize);
    const n = need(model, st, total);
    const free = n.avail orelse return std.math.maxInt(usize);
    const sw = as == .nvfp4 and n.codec != .nvfp4;
    const freed: u64 = if (sw) @as(u64, n.held) * (curTok(n) -| n.nv_tok) else 0;
    const grow = (free +| freed) / @max(1, (if (sw) n.nv_tok else curTok(n)) + n.key_tok);
    return n.held +| @as(usize, @intCast(@min(grow, std.math.maxInt(usize))));
}

/// KV and index-key bytes st holds, as check() counts them against a --ram share.
pub fn heldBytes(model: *const Model, st: *const State) u64 {
    return @as(u64, st.pos) * tokenCost(model, st.kv_codec);
}

/// What check() weighs for st growing to `total` tokens.
fn need(model: *const Model, st: *const State, total: usize) Need {
    const nv_ok = model.cfg.head_dim % nvfp4.blk == 0;
    // the warm start's experts copy will still take its share, and past the working context
    // prefill's gathered K/V its pageable staging
    var free = if (avail()) |a| (a -| @import("../experts/loading/warm.zig").pendingBytes() -| gatherRam(model, st, total)) -| margin else null;
    if (shareRoom(model, st)) |r| free = if (free) |f| @min(f, r) else r;
    return .{
        .held = st.pos,
        .total = total,
        .codec = st.kv_codec,
        .bf16_tok = tokenBytes(model, .bf16),
        .nv_tok = tokenBytes(model, .nvfp4),
        .i8_tok = if (model.cfg.head_dim % int8kv.blk == 0) tokenBytes(model, .int8) else 0,
        .key_tok = groupBytes(model) / @max(1, model.cfg.idx_group),
        .avail = free,
        .after = if (nv_ok) nvfp4_after else std.math.maxInt(usize),
        .fast = if (nv_ok) fast_from else std.math.maxInt(usize),
        .margin = 0,
    };
}

/// The --ram/--lite share (KV + other conversations) left for st to grow into: less its
/// own KV and index keys, and less what other requests hold or reserve (st.charge, 0
/// outside the scheduler). Null: no budget.
pub fn shareRoom(model: *const Model, st: *const State) ?u64 {
    const b = @import("../memory_planner/ram_budget.zig").current orelse return null;
    return (b.kv +| b.sessions) -| heldBytes(model, st) -| st.charge;
}

/// Whether st growing to `total` tokens fits shareRoom in its codec as it is (true without
/// a budget). Free RAM is not read: that stays check()'s.
pub fn shareFits(model: *const Model, st: *const State, total: usize) bool {
    if (st.kv_f32) return true;
    const room = shareRoom(model, st) orelse return true;
    return @as(u64, total -| st.pos) * tokenCost(model, st.kv_codec) <= room;
}

/// KV bytes a token takes in `codec`, its index keys included.
pub fn tokenCost(model: *const Model, codec: KvCodec) usize {
    const tok = switch (codec) {
        .bf16 => tokenBytes(model, .bf16),
        .nvfp4 => tokenBytes(model, .nvfp4),
        .int8 => tokenBytes(model, if (model.cfg.head_dim % int8kv.blk == 0) .int8 else .nvfp4),
    };
    return tok + groupBytes(model) / @max(1, model.cfg.idx_group);
}

/// Tokens one conversation reaches in --ram/--lite's KV + other-conversations shares, in
/// the codec a new one starts in. A BF16 share past nvfp4_after goes on in NVFP4, so it
/// reaches the NVFP4 count; below that BF16 is the limit (no earlier switch). Null: no budget.
pub fn budgetFit(model: *const Model) ?usize {
    const b = @import("../memory_planner/ram_budget.zig").current orelse return null;
    const cap = b.kv +| b.sessions;
    const key = groupBytes(model) / @max(1, model.cfg.idx_group);
    const codec = start_codec orelse @import("../models/qwen4/state.zig").kvCodecEnv();
    const tok = switch (codec) {
        .bf16 => tokenBytes(model, .bf16),
        .nvfp4 => tokenBytes(model, .nvfp4),
        .int8 => tokenBytes(model, if (model.cfg.head_dim % int8kv.blk == 0) .int8 else .nvfp4),
    };
    const fit: usize = @intCast(@min(cap / @max(1, tok + key), std.math.maxInt(usize)));
    if (codec == .nvfp4 or model.cfg.head_dim % nvfp4.blk != 0 or fit <= nvfp4_after) return fit;
    return @max(fit, @as(usize, @intCast(@min(cap / @max(1, tokenBytes(model, .nvfp4) + key), std.math.maxInt(usize)))));
}

/// The context cap: --ctx as given; else the saved or default one, lowered under a RAM
/// budget to what its share holds (budgetFit), so replies, compaction and /v1/models follow.
pub fn contextCap(asked: usize, explicit: bool, fit: ?usize) usize {
    if (explicit) return asked;
    return if (fit) |f| @min(asked, @max(f, 1)) else asked;
}

/// RAM prefill's gathered K/V may stage for a context of `total` tokens (pf_attn.zig).
/// Only the GPU prefill path stages it; a CPU run stages nothing.
pub fn gatherRam(model: *const Model, st: *const State, total: usize) u64 {
    if (total <= @import("../memory_planner/placement.zig").working) return 0;
    // the GPU path is a device trunk (st.trunk) doing a device prefill; st.gpu parents
    // a per-matvec run whose prefill is on the CPU, so it stages nothing here
    if (st.trunk == null) return 0;
    const pf = @import("../attention/sparse/pf_attn.zig").PfAttn;
    const c = &model.cfg;
    return @min(total, pf.max_gather) * 4 * c.num_kv_heads * c.head_dim;
}

/// Re-encode st's BF16 or int8 KV rows as NVFP4, a layer at a time (its old pages go back before
/// the next layer's are encoded), pages spread over the pool, and switch the state's codec.
/// (One thread took ~15 s at 131072 tokens.)
pub fn toNvfp4(st: *State, model: *const Model) !void {
    if (st.kv_codec == .nvfp4 or st.kv_f32) return;
    const c = &model.cfg;
    const hd = c.head_dim;
    if (hd % nvfp4.blk != 0 or hd > max_hd) return error.UnsupportedHeadDim;
    for (st.layers) |*ls| if (ls.attn) |*as| {
        const eight = st.kv_codec == .int8;
        for ([_][2]*@TypeOf(as.k){ .{ if (eight) &as.k8 else &as.k, &as.k4 }, .{ if (eight) &as.v8 else &as.v, &as.v4 } }) |p| {
            const src = p[0];
            const dst = p[1];
            try dst.resetTo(st.allocator, src.len);
            var job: Job = .{ .src = src, .dst = dst, .nkv = c.num_kv_heads, .hd = hd, .eight = eight };
            if (st.pool) |pl| pl.run(dst.pages.items.len, &job, Job.work) else for (0..dst.pages.items.len) |i| Job.work(&job, i);
            src.truncate(0);
            src.trim();
        }
    };
    st.kv_codec = .nvfp4;
}

const max_hd = 1024;

/// toNvfp4's work on one page of the NVFP4 table.
pub const Job = struct {
    src: *const @import("pages.zig").Rows,
    dst: *@import("pages.zig").Rows,
    nkv: usize,
    hd: usize,
    eight: bool = false, // src holds int8 rows
    pub fn work(p: *anyopaque, i: usize) void {
        const j: *Job = @ptrCast(@alignCast(p));
        const rb = nvfp4.rowBytes(j.hd);
        const out = j.dst.fresh(i);
        const t0 = i * j.dst.pageRows();
        var row: [max_hd]f32 = undefined;
        for (0..out.len / j.dst.row_bytes) |k| {
            const in = j.src.row(t0 + k);
            const o = out[k * j.dst.row_bytes ..];
            for (0..j.nkv) |h| {
                if (j.eight) int8kv.decodeRow(in[h * int8kv.rowBytes(j.hd) ..][0..int8kv.rowBytes(j.hd)], row[0..j.hd]) else for (row[0..j.hd], std.mem.bytesAsSlice(u16, in)[h * j.hd ..][0..j.hd]) |*x, b| x.* = bf16ToF32(b);
                nvfp4.encodeRow(row[0..j.hd], o[h * rb ..][0..rb]);
            }
        }
    }
};

/// The codec a state starting fresh uses (`--kv`; tests set it per state).
pub var start_codec: ?KvCodec = null;

/// KV bytes a token of a new conversation takes (slots.zig's budget of them).
pub fn startCost(model: *const Model) usize {
    return tokenCost(model, start_codec orelse @import("../models/qwen4/state.zig").kvCodecEnv());
}

/// Whether the GPU's attention reads int8 rows (CUDA and Vulkan; Metal, HIP and a CPU run stay on BF16).
pub fn int8Here() bool {
    const hal = @import("../hardware/hal.zig");
    return !hal.metal and !hal.hip;
}

/// Int8 where nothing else was asked for and such a GPU serves: half of BF16's room in RAM and VRAM,
/// KL against BF16 K/V under 0.001 after 33K tokens (docs/35).
pub fn pickStart(gpu: bool) void {
    if (start_codec != null or @import("../../operating_systems/pc.zig").c.getenv("ZINC_KV") != null) return;
    if (gpu and int8Here() and @import("../hardware/hal.zig").Backend.deviceCount() > 0) start_codec = .int8;
}

/// MemAvailable from /proc/meminfo.
pub fn procAvail() ?u64 {
    if (@import("../../operating_systems/os.zig").macMem()) |m| return m.avail;
    const io = std.Io.Threaded.global_single_threaded.io();
    var buf: [4096]u8 = undefined;
    const raw = std.Io.Dir.cwd().readFile(io, "/proc/meminfo", &buf) catch return null;
    const at = std.mem.indexOf(u8, raw, "MemAvailable:") orelse return null;
    var it = std.mem.tokenizeAny(u8, raw[at + "MemAvailable:".len ..], " \t\n");
    const kb = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    return capped(kb * 1024, "");
}

/// free, at most our cgroup's headroom: a container's limit kills before MemAvailable runs out.
pub fn capped(free: u64, root: []const u8) u64 {
    const g = cgroup.Cg.self(root) orelse return free;
    return @min(free, g.headroom() orelse free);
}

test {
    _ = @import("kv_room_test.zig");
    _ = @import("kv_fit_test.zig");
}

test "past what the card holds a chat goes on in the small format, a new prompt does not" {
    const n: Need = .{ .held = 50_000, .total = 90_000, .codec = .bf16, .bf16_tok = 20480, .nv_tok = 5920, .i8_tok = 0, .key_tok = 0, .avail = 8 << 30, .after = 131072, .margin = 0, .fast = 40_960 };
    try std.testing.expectEqual(Choice.nvfp4, try decide(n));
    var m = n;
    m.held = 0;
    try std.testing.expectEqual(Choice.keep, try decide(m));
    m = n;
    m.codec = .nvfp4;
    try std.testing.expectEqual(Choice.keep, try decide(m));
    m = n;
    m.fast = std.math.maxInt(usize);
    try std.testing.expectEqual(Choice.keep, try decide(m));
}

test "int8 K/V: re-encoded as NVFP4 where the RAM asks for it, the values kept" {
    const n: Need = .{ .held = 200_000, .total = 300_000, .codec = .int8, .bf16_tok = 20480, .nv_tok = 5920, .i8_tok = 11520, .key_tok = 0, .avail = 200 << 20, .after = 131072, .margin = 0 };
    try std.testing.expectEqual(Choice.nvfp4, try decide(n));
    var m = n;
    m.avail = 4 << 30;
    try std.testing.expectEqual(Choice.keep, try decide(m));
    m = n;
    m.total = 100_000;
    m.held = 10_000;
    try std.testing.expectError(error.ContextTooLargeForMemory, decide(m));
}
