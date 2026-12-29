//! Sampling: the parameters, the mode defaults, the repetition penalties and the token pick.
const std = @import("std");
const scan = @import("scan.zig");
const dash = @import("dash.zig");

pub const SampleParams = struct {
    temperature: f32 = 0.0, // 0.0 -> structural greedy argmax fast path (zero FP ops on logits); callers that want chat use modelDefaults/effective
    top_p: f32 = 0.95,
    min_p: f32 = 0.0,
    top_k: u32 = 0, // 0 = off
    // OpenAI semantics, over the tokens generated so far in this reply (thinking included):
    // presence subtracts once per seen token, frequency subtracts per occurrence.
    presence_penalty: f32 = 0.0,
    frequency_penalty: f32 = 0.0,
    // HF semantics (multiplicative): 1.0 = off; positive seen logits divide, negative multiply.
    repetition_penalty: f32 = 1.0,
    /// No em or en dash outside code and tool calls (dash.zig).
    no_dash: bool = false,
    /// Which fields a request set explicitly (given_* bits); the rest take model defaults.
    given: u32 = 0,

    pub const given_temperature: u32 = 1 << 0;
    pub const given_top_p: u32 = 1 << 1;
    pub const given_top_k: u32 = 1 << 2;
    pub const given_min_p: u32 = 1 << 3;
    pub const given_presence: u32 = 1 << 4;
    pub const given_frequency: u32 = 1 << 5;
    pub const given_repetition: u32 = 1 << 6;

    pub fn hasPenalties(p: SampleParams) bool {
        return p.no_dash or p.weighs();
    }

    /// The tokens that cannot come now, sorted.
    fn barred(p: SampleParams, c: *const Counts) []const u32 {
        return if (p.no_dash) c.dash.banned() else &.{};
    }

    /// Penalties by how often a token came.
    fn weighs(p: SampleParams) bool {
        return p.presence_penalty != 0 or p.frequency_penalty != 0 or p.repetition_penalty != 1.0;
    }
};

/// Qwen's recommended defaults for this family: thinking on wants temperature 1.0 / top_p
/// 0.95 / top_k 20 / presence_penalty 0.0, thinking off 0.7 / 0.8 / 20 / 1.5 (against
/// repetition), except 0.0 when tools are present (coding/agent turns restate code legitimately).
/// Never temperature 0: greedy sampling degrades and loops (Qwen's guidance).
pub fn modelDefaults(thinking: bool, tools_present: bool) SampleParams {
    const presence: f32 = if (thinking or tools_present) 0.0 else 1.5;
    return if (thinking)
        .{ .temperature = 1.0, .top_p = 0.95, .min_p = 0.0, .top_k = 20, .presence_penalty = presence }
    else
        .{ .temperature = 0.7, .top_p = 0.8, .min_p = 0.0, .top_k = 20, .presence_penalty = presence };
}

/// generation_config.json / server defaults, under the request's mode defaults:
/// every field the request did not set takes modelDefaults(thinking, tools_present).
/// For a client request that must get no injected fields, use effectiveClient.
pub fn effective(p: SampleParams, thinking: bool, tools_present: bool) SampleParams {
    return effectiveOver(p, modelDefaults(thinking, tools_present));
}

/// effective with an explicit base (the checkpoint's generation_config.json):
/// given fields win, then base, then that base's own defaults for unset fields.
pub fn effectiveOver(p: SampleParams, base: SampleParams) SampleParams {
    var out = p;
    const d = base;
    if (p.given & SampleParams.given_temperature == 0) out.temperature = d.temperature;
    if (p.given & SampleParams.given_top_p == 0) out.top_p = d.top_p;
    if (p.given & SampleParams.given_top_k == 0) out.top_k = d.top_k;
    if (p.given & SampleParams.given_min_p == 0) out.min_p = d.min_p;
    if (p.given & SampleParams.given_presence == 0) out.presence_penalty = d.presence_penalty;
    if (p.given & SampleParams.given_frequency == 0) out.frequency_penalty = d.frequency_penalty;
    if (p.given & SampleParams.given_repetition == 0) out.repetition_penalty = d.repetition_penalty;
    return out;
}

/// /v1 rule: a client that sent ANY sampling field gets NO injected penalties or mode
/// defaults for the rest; only a client that sent none gets the model defaults.
/// `base` is the server's default_sample (generation_config.json over mode defaults
/// is composed by the caller into `defaults`); sent-none keeps `base` values as-is.
pub fn effectiveClient(p: SampleParams, defaults: SampleParams) SampleParams {
    if (p.given != 0) {
        // neutral base for the fields the client did not send
        var out = p;
        if (p.given & SampleParams.given_temperature == 0) out.temperature = 1.0;
        if (p.given & SampleParams.given_top_p == 0) out.top_p = 1.0;
        if (p.given & SampleParams.given_top_k == 0) out.top_k = 0;
        if (p.given & SampleParams.given_min_p == 0) out.min_p = 0;
        if (p.given & SampleParams.given_presence == 0) out.presence_penalty = 0;
        if (p.given & SampleParams.given_frequency == 0) out.frequency_penalty = 0;
        if (p.given & SampleParams.given_repetition == 0) out.repetition_penalty = 1.0;
        return out;
    }
    var out = defaults;
    out.no_dash = p.no_dash;
    return out;
}

/// Per-request sparse counts of the tokens generated so far (one entry per distinct token).
pub const Counts = struct {
    map: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    dash: dash.State = .{},

    pub fn add(c: *Counts, alloc: std.mem.Allocator, id: u32) !void {
        c.dash.add(id);
        const g = try c.map.getOrPut(alloc, id);
        if (!g.found_existing) g.value_ptr.* = 0;
        g.value_ptr.* += 1;
    }

    pub fn deinit(c: *Counts, alloc: std.mem.Allocator) void {
        c.map.deinit(alloc);
    }
};

fn penalise(logit: f32, count: u32, p: SampleParams) f32 {
    if (!std.math.isFinite(logit)) return logit;
    var v = logit;
    if (p.presence_penalty != 0) v -= p.presence_penalty;
    if (p.frequency_penalty != 0) v -= p.frequency_penalty * @as(f32, @floatFromInt(count));
    const rp = p.repetition_penalty;
    if (rp != 1.0 and rp > 0) v = if (v >= 0) v / rp else v * rp;
    return v;
}

/// Apply the penalties in place, only to the seen tokens (no full-vocabulary pass).
pub fn applyPenalty(logits: []f32, p: SampleParams, counts: *const Counts) void {
    for (p.barred(counts)) |id| {
        if (id < logits.len) logits[id] = -std.math.inf(f32);
    }
    if (!p.weighs()) return;
    var it = counts.map.iterator();
    while (it.next()) |e| {
        const id = e.key_ptr.*;
        if (id < logits.len) logits[id] = penalise(logits[id], e.value_ptr.*, p);
    }
}

/// One touched id and its pre-penalty logit, for save/restore in place.
pub const Saved = struct { id: u32, logit: f32 };

/// Penalise `logits` in place, returning the touched logits to restore. No full-row
/// copy: the caller saves, samples, then restoreRow. `logits` must be mutable
/// (the session's own row) and writable only until restoreRow runs.
pub fn penaliseRow(alloc: std.mem.Allocator, logits: []f32, p: SampleParams, counts: ?*const Counts) ![]Saved {
    if (counts == null or !p.hasPenalties()) return &.{};
    const c = counts.?;
    const off = p.barred(c);
    var live: usize = 0; // callers free the result: allocate exactly the in-range ids
    for (off) |id| live += @intFromBool(id < logits.len);
    var kit = c.map.keyIterator();
    if (p.weighs()) while (kit.next()) |k| {
        live += @intFromBool(k.* < logits.len and !dash.has(off, k.*));
    };
    const saved = try alloc.alloc(Saved, live);
    var n: usize = 0;
    for (off) |id| if (id < logits.len) {
        saved[n] = .{ .id = id, .logit = logits[id] };
        logits[id] = -std.math.inf(f32);
        n += 1;
    };
    if (!p.weighs()) return saved;
    var it = c.map.iterator();
    while (it.next()) |e| {
        const id = e.key_ptr.*;
        if (id >= logits.len or dash.has(off, id)) continue;
        saved[n] = .{ .id = id, .logit = logits[id] };
        logits[id] = penalise(logits[id], e.value_ptr.*, p);
        n += 1;
    }
    return saved;
}

pub fn restoreRow(logits: []f32, saved: []const Saved) void {
    for (saved) |s| logits[s.id] = s.logit;
}

/// applyPenalty for a compact (restricted-output) logit row: ids[i] is row i's token id.
pub fn applyPenaltyIds(logits: []f32, ids: []const u32, p: SampleParams, counts: *const Counts) void {
    for (p.barred(counts)) |id| {
        const at = std.sort.lowerBound(u32, ids, id, struct {
            fn order(k: u32, v: u32) std.math.Order {
                return std.math.order(k, v);
            }
        }.order);
        if (at < ids.len and ids[at] == id) logits[at] = -std.math.inf(f32);
    }
    if (!p.weighs()) return;
    var it = counts.map.iterator();
    while (it.next()) |e| {
        const j = std.sort.binarySearch(u32, ids, e.key_ptr.*, struct {
            fn order(key: u32, value: u32) std.math.Order {
                return std.math.order(key, value);
            }
        }.order);
        if (j) |jj| {
            if (ids[jj] == e.key_ptr.*) logits[jj] = penalise(logits[jj], e.value_ptr.*, p);
        }
    }
}

/// Argmax over a penalised/masked row.
pub fn argmaxPenalised(logits: []const f32, params: SampleParams, counts: ?*const Counts) u32 {
    if (counts == null or !params.hasPenalties()) return argmax(logits);
    var best: u32 = 0;
    var best_v: f32 = -std.math.inf(f32);
    const off = params.barred(counts.?);
    var k: usize = 0; // both go up
    for (logits, 0..) |v, i| {
        const id: u32 = @intCast(i);
        if (k < off.len and off[k] == id) {
            k += 1;
            continue;
        }
        var x = v;
        if (counts.?.map.get(id)) |n| x = penalise(v, n, params);
        if (x > best_v) {
            best_v = x;
            best = id;
        }
    }
    return best;
}

/// Structural greedy argmax (zero expf/softmax/sort overhead). NaN never wins; the first
/// of equal maxima does; all -inf/NaN gives 0.
pub fn argmax(logits: []const f32) u32 {
    const m = scan.max(logits);
    if (m == -std.math.inf(f32)) return 0;
    return @intCast(scan.first(logits, m).?);
}

pub fn sample(alloc: std.mem.Allocator, logits: []const f32, params: SampleParams, rnd: std.Random) !u32 {
    return sampleInnerAlloc(alloc, logits, params, rnd);
}

/// sample with the reply's token counts: penalties applied to a copy, only when set.
pub fn sampleC(alloc: std.mem.Allocator, logits: []f32, params: SampleParams, counts: ?*const Counts, rnd: std.Random) !u32 {
    const saved = try penaliseRow(alloc, logits, params, counts);
    defer {
        restoreRow(logits, saved);
        if (saved.len > 0) alloc.free(saved);
    }
    return sampleInnerAlloc(alloc, logits, params, rnd);
}

/// Sample from an already-penalised row (see penaliseRow); caller passes its allocator.
pub fn samplePenalised(alloc: std.mem.Allocator, logits: []const f32, params: SampleParams, rnd: std.Random) !u32 {
    return sampleInnerAlloc(alloc, logits, params, rnd);
}

fn sampleInnerAlloc(alloc: std.mem.Allocator, logits: []const f32, params: SampleParams, rnd: std.Random) !u32 {
    if (logits.len == 0) return error.EmptyLogits;
    if (params.temperature <= 0.0) return argmax(logits);

    var cands: std.ArrayList(Candidate) = .empty;
    defer cands.deinit(alloc);
    var u: ?f32 = null; // drawn once: the full path reuses it
    if (try wholeVocabHead(alloc, logits, params, &cands)) |m| {
        // the draw lands in the head: the token the full sort would give
        const x = rnd.float(f32);
        u = x;
        var r = x * m;
        for (cands.items) |c| {
            r -= c.p;
            if (r <= 0.0) return c.id;
        }
    }
    if (wholeVocab(logits, params)) {
        const x = u orelse rnd.float(f32);
        u = x;
        if (try drawWhole(alloc, logits, params, x, &cands)) |id| return id;
    }
    cands.clearRetainingCapacity();
    return drawSorted(alloc, logits, null, params, rnd, u, &cands);
}

fn wholeVocab(logits: []const f32, params: SampleParams) bool {
    return params.top_p >= 1.0 and (params.top_k == 0 or params.top_k >= logits.len);
}

/// drawSorted's token on a flat row without sorting the vocabulary, or null. weights() sums in
/// sorted order, this in index order: both are within n * 2^-24 of the true mass, and the walk
/// is monotone in the mass, so a token both ends of that range give is the full sort's.
fn drawWhole(alloc: std.mem.Allocator, logits: []const f32, params: SampleParams, x: f32, cands: *std.ArrayList(Candidate)) !?u32 {
    const inv_t = 1.0 / params.temperature;
    const max_v = scan.max(logits);
    if (!std.math.isFinite(max_v) or !std.math.isFinite(inv_t)) return null;
    const min_logit = if (params.min_p > 0.0) max_v + @log(params.min_p) / inv_t else -std.math.inf(f32);
    var sum: f32 = 0.0;
    for (logits) |v| {
        if (v != -std.math.inf(f32) and v >= min_logit) sum += @exp((v - max_v) * inv_t);
    }
    const slack = @as(f32, @floatFromInt(logits.len)) * 0x1p-22;
    var lo = x * (sum * (1 - slack));
    var hi = x * (sum * (1 + slack));
    for ([_]f32{ 3, 6, 0 }) |w| {
        cands.clearRetainingCapacity();
        if (w == 0) {
            try selectTop(alloc, logits, 1024, min_logit, cands);
        } else if (!try band(alloc, logits, @max(min_logit, max_v - w / inv_t), 1024, cands)) continue;
        const lo0 = lo;
        const hi0 = hi;
        for (cands.items) |c| {
            const q = @exp((c.p - max_v) * inv_t);
            lo -= q;
            hi -= q;
            if (hi <= 0.0) return c.id;
            if (lo <= 0.0) return null; // the ends disagree
        }
        lo = lo0;
        hi = hi0;
    }
    return null;
}

/// The reference path: every candidate weighed and sorted, then one draw (`u` if already taken).
pub fn sampleSorted(alloc: std.mem.Allocator, logits: []const f32, params: SampleParams, rnd: std.Random) !u32 {
    if (logits.len == 0) return error.EmptyLogits;
    if (params.temperature <= 0.0) return argmax(logits);
    var cands: std.ArrayList(Candidate) = .empty;
    defer cands.deinit(alloc);
    return drawSorted(alloc, logits, null, params, rnd, null, &cands);
}

fn drawSorted(alloc: std.mem.Allocator, logits: []const f32, ids: ?[]const u32, params: SampleParams, rnd: std.Random, u: ?f32, cands: *std.ArrayList(Candidate)) !u32 {
    const mass = try weights(alloc, logits, params, cands);
    if (cands.items.len == 0) return idAt(ids, argmax(logits));
    for (cands.items) |*c| c.id = idAt(ids, c.id);

    var r = (u orelse rnd.float(f32)) * mass;
    for (cands.items) |c| {
        r -= c.p;
        if (r <= 0.0) return c.id;
    }
    return cands.items[0].id;
}

/// top_p at 1 with no top_k (or one past the vocabulary) keeps every token, which the full
/// path sorts at every step. The best 1024 as weights() would order them, and the mass it
/// would return, when that mass is provably the same: the rest of the vocabulary is so
/// small that adding it in sorted order cannot change the running sum. Else null (full path).
fn wholeVocabHead(alloc: std.mem.Allocator, logits: []const f32, params: SampleParams, cands: *std.ArrayList(Candidate)) !?f32 {
    if (params.top_p < 1.0 or (params.top_k != 0 and params.top_k < logits.len)) return null;
    const inv_t = 1.0 / params.temperature;
    const max_v = scan.max(logits);
    if (std.math.isInf(max_v) or !std.math.isFinite(inv_t)) return null;
    const min_logit = if (params.min_p > 0.0) max_v + @log(params.min_p) / inv_t else -std.math.inf(f32);
    // Cheap exit for flat rows: the 1025th weight must be under half an ulp of a head sum of at
    // most 1024, i.e. below 2^-14 = e^-9.70; more than 1024 logits within 9.7*t of the best
    // (e^-9.7 > 2^-14) cannot pass, so skip the selection.
    if (!try band(alloc, logits, @max(min_logit, max_v - 9.7 / inv_t), 1024, cands)) return null;
    cands.clearRetainingCapacity();
    try selectTop(alloc, logits, 1025, min_logit, cands);
    if (cands.items.len < 1025) return null;
    for (cands.items) |*c| c.p = @exp((c.p - max_v) * inv_t);
    const items = cands.items;
    // equal weights must be in index order, and none past the head may tie its last
    if (!(items[1024].p < items[1023].p)) return null;
    for (items[0..1023], items[1..1024]) |a, b| if (a.p == b.p and a.id > b.id) return null;
    // the largest weight left out is under half an ulp of the head's sum: every later add rounds away
    var head_sum: f32 = 0.0;
    for (items[0..1024]) |c| head_sum += c.p;
    const half_ulp = (std.math.nextAfter(f32, head_sum, std.math.inf(f32)) - head_sum) / 2;
    if (!(items[1024].p < half_ulp)) return null; // a flat row: the full path
    cands.shrinkRetainingCapacity(1024);
    var sum: f32 = 0.0;
    for (logits) |v| {
        if (v != -std.math.inf(f32) and v >= min_logit) sum += @exp((v - max_v) * inv_t);
    }
    const thresh = params.top_p * sum;
    var cum: f32 = 0.0;
    for (cands.items, 0..) |c, i| {
        cum += c.p;
        if (cum >= thresh) {
            cands.shrinkRetainingCapacity(i + 1);
            return cum;
        }
    }
    return cum;
}

const Candidate = struct { id: u32, p: f32 };

/// Retain the same unnormalized weights and order used by sample. NaN counts as masked.
/// No candidates (callers then take argmax) when all are masked, a logit is +inf, or
/// 1/temperature is not finite.
fn weights(alloc: std.mem.Allocator, logits: []const f32, params: SampleParams, cands: *std.ArrayList(Candidate)) !f32 {
    const inv_t = 1.0 / params.temperature;
    const max_v = scan.max(logits);
    if (std.math.isInf(max_v) or !std.math.isFinite(inv_t)) return 0;

    // min_p filter before sorting (fast O(V) pass)
    const min_logit = if (params.min_p > 0.0) max_v + @log(params.min_p) / inv_t else -std.math.inf(f32);
    var sum: f32 = 0.0;
    const k = params.top_k;
    if (k > 0 and k <= 1024) {
        // keep only the k best while scanning (descending): no sort of the whole vocabulary,
        // which cost several ms a token at 248K entries
        try selectTop(alloc, logits, k, min_logit, cands);
        if (cands.items.len == 0) return 0;
        for (cands.items) |*c| {
            c.p = @exp((c.p - max_v) * inv_t);
            sum += c.p;
        }
    } else nucleus: {
        // top_k off: the nucleus almost always lies in the best 1024, so find those without
        // sorting the vocabulary and stop where their mass reaches top_p of the total
        // (the total summed as the full path does); otherwise sort everything below
        if (k == 0 and params.top_p < 1.0) {
            var total: f32 = 0.0;
            for (logits) |v| {
                if (v != -std.math.inf(f32) and v >= min_logit) total += @exp((v - max_v) * inv_t);
            }
            const want = params.top_p * total;
            // first the tokens within 6*t, then 16*t of the best (each one below weighs < e^-6,
            // e^-16 of it): when the nucleus lies there it is the same prefix of the best 1024
            for ([_]f32{ 6, 16, 0 }) |w| {
                if (w == 0) {
                    try selectTop(alloc, logits, 1024, min_logit, cands);
                } else if (!try band(alloc, logits, @max(min_logit, max_v - w / inv_t), 1024, cands)) continue;
                var cum: f32 = 0.0;
                for (cands.items, 0..) |*c, i| {
                    c.p = @exp((c.p - max_v) * inv_t);
                    cum += c.p;
                    if (cum >= want) {
                        cands.shrinkRetainingCapacity(i + 1);
                        return cum;
                    }
                }
                cands.clearRetainingCapacity();
            }
        }
        for (logits, 0..) |v, i| {
            // Masked tokens do not count toward top_k, even with min_p off.
            if (v != -std.math.inf(f32) and v >= min_logit) {
                const p = @exp((v - max_v) * inv_t);
                sum += p;
                try cands.append(alloc, .{ .id = @intCast(i), .p = p });
            }
        }
        if (cands.items.len == 0) return 0;

        std.mem.sort(Candidate, cands.items, {}, struct {
            fn gt(_: void, a: Candidate, b: Candidate) bool {
                return a.p > b.p;
            }
        }.gt);

        if (k > 0 and cands.items.len > k) {
            cands.shrinkRetainingCapacity(k);
            sum = 0.0;
            for (cands.items) |c| sum += c.p;
        }
        break :nucleus;
    }
    const thresh = params.top_p * sum;
    var cum: f32 = 0.0;
    var keep: usize = 0;
    for (cands.items, 0..) |c, i| {
        cum += c.p;
        keep = i + 1;
        if (cum >= thresh) break;
    }

    cands.shrinkRetainingCapacity(keep);
    return cum;
}

/// The k largest logits at or above min_logit into cands, in descending order (raw logits in .p).
fn selectTop(alloc: std.mem.Allocator, logits: []const f32, k: u32, min_logit: f32, cands: *std.ArrayList(Candidate)) !void {
    try cands.ensureTotalCapacity(alloc, k);
    var i: usize = 0;
    while (i < logits.len) : (i += scan.L) {
        // skip 16 at a time while none can enter (the bar only rises)
        const full = cands.items.len == k;
        if (i + scan.L <= logits.len and !scan.any(logits, i, if (full) cands.items[k - 1].p else -std.math.inf(f32), min_logit)) continue;
        for (logits[i..@min(i + scan.L, logits.len)], i..) |v, id| insert(cands, k, min_logit, v, id);
    }
}

/// Every logit at or above lo (finite) into cands (raw logits in .p), best first, ties by
/// id; false, with cands empty, if there are more than max.
fn band(alloc: std.mem.Allocator, logits: []const f32, lo: f32, max: usize, cands: *std.ArrayList(Candidate)) !bool {
    try cands.ensureTotalCapacity(alloc, max);
    var i: usize = 0;
    while (i < logits.len) : (i += scan.L) {
        if (i + scan.L <= logits.len and !scan.any(logits, i, -std.math.inf(f32), lo)) continue;
        for (logits[i..@min(i + scan.L, logits.len)], i..) |v, id| {
            if (!(v >= lo)) continue;
            if (cands.items.len == max) {
                cands.clearRetainingCapacity();
                return false;
            }
            cands.appendAssumeCapacity(.{ .id = @intCast(id), .p = v });
        }
    }
    std.mem.sort(Candidate, cands.items, {}, struct {
        fn better(_: void, a: Candidate, b: Candidate) bool {
            return a.p > b.p or (a.p == b.p and a.id < b.id);
        }
    }.better);
    return true;
}

fn insert(cands: *std.ArrayList(Candidate), k: u32, min_logit: f32, v: f32, i: usize) void {
    if (v == -std.math.inf(f32) or !(v >= min_logit)) return; // NaN too
    const n = cands.items.len;
    if (n == k and v <= cands.items[n - 1].p) return;
    if (n < k) cands.appendAssumeCapacity(undefined);
    var j = cands.items.len - 1;
    while (j > 0 and cands.items[j - 1].p < v) : (j -= 1) cands.items[j] = cands.items[j - 1];
    cands.items[j] = .{ .id = @intCast(i), .p = v };
}

/// Verify a point-mass proposal. Partition the target distribution into the
/// proposed token and its complement, using a single uniform draw.
pub fn verify(alloc: std.mem.Allocator, logits: []const f32, params: SampleParams, proposal: ?u32, rnd: std.Random) !u32 {
    return verifyInner(alloc, logits, params, proposal, rnd);
}

/// verify with the reply's token counts: penalties in place (touched ids saved/restored).
pub fn verifyC(alloc: std.mem.Allocator, logits: []f32, params: SampleParams, counts: ?*const Counts, proposal: ?u32, rnd: std.Random) !u32 {
    const saved = try penaliseRow(alloc, logits, params, counts);
    defer {
        restoreRow(logits, saved);
        if (saved.len > 0) alloc.free(saved);
    }
    return verifyInner(alloc, logits, params, proposal, rnd);
}

/// verify with counts and a compact (restricted-output) row: ids[i] maps row i to a token id.
pub fn verifyIds(alloc: std.mem.Allocator, logits: []f32, ids: []const u32, params: SampleParams, counts: ?*const Counts, proposal: ?u32, rnd: std.Random) !u32 {
    if (counts != null and params.hasPenalties()) applyPenaltyIds(logits, ids, params, counts.?);
    return verifyInner(alloc, logits, params, proposal, rnd);
}

/// VerifyPenalised from an already-penalised row (see penaliseRow).
pub fn verifyPenalised(alloc: std.mem.Allocator, logits: []const f32, params: SampleParams, proposal: ?u32, rnd: std.Random) !u32 {
    return verifyInner(alloc, logits, params, proposal, rnd);
}

fn verifyInner(alloc: std.mem.Allocator, logits: []const f32, params: SampleParams, proposal: ?u32, rnd: std.Random) !u32 {
    if (logits.len == 0) return error.EmptyLogits;
    if (proposal == null or params.temperature <= 0.0) return sample(alloc, logits, params, rnd);
    return verifyAt(alloc, logits, null, params, proposal, rnd.float(f64));
}

fn verifyAt(alloc: std.mem.Allocator, logits: []const f32, ids: ?[]const u32, params: SampleParams, proposal: ?u32, u: f64) !u32 {
    if (logits.len == 0) return error.EmptyLogits;
    std.debug.assert(proposal != null and params.temperature > 0.0); // verifyInner guards both

    var cands: std.ArrayList(Candidate) = .empty;
    defer cands.deinit(alloc);
    if (ids == null and wholeVocab(logits, params)) {
        if (try verifyWhole(alloc, logits, params, proposal.?, u, &cands)) |id| return id;
        cands.clearRetainingCapacity();
    }
    _ = try weights(alloc, logits, params, &cands);
    var proposed_mass: f64 = 0;
    var residual_mass: f64 = 0;
    var fallback = idAt(ids, argmax(logits));
    for (cands.items) |*c| c.id = idAt(ids, c.id);
    for (cands.items) |c| {
        if (c.id == proposal.?) {
            proposed_mass = c.p;
        } else if (c.p > 0) {
            residual_mass += c.p;
            fallback = c.id;
        }
    }
    var r = u * (proposed_mass + residual_mass);
    if (r < proposed_mass or (proposed_mass > 0 and residual_mass == 0)) return proposal.?;
    r -= proposed_mass;
    for (cands.items) |c| {
        if (c.id == proposal.?) continue;
        r -= c.p;
        if (r < 0) return c.id;
    }
    return fallback;
}

/// verifyAt when every token is kept: the proposal's test needs only the masses, and a rejection
/// walks the best tokens in weights()'s order. Null (the full sort) when the draw is past them.
fn verifyWhole(alloc: std.mem.Allocator, logits: []const f32, params: SampleParams, proposal: u32, u: f64, cands: *std.ArrayList(Candidate)) !?u32 {
    const inv_t = 1.0 / params.temperature;
    const max_v = scan.max(logits);
    if (!std.math.isFinite(max_v) or !std.math.isFinite(inv_t)) return null;
    const min_logit = if (params.min_p > 0.0) max_v + @log(params.min_p) / inv_t else -std.math.inf(f32);
    var proposed: f64 = 0;
    var rest: f64 = 0;
    for (logits, 0..) |v, id| {
        if (v == -std.math.inf(f32) or !(v >= min_logit)) continue;
        const q = @exp((v - max_v) * inv_t);
        if (id == proposal) proposed = q else rest += q;
    }
    const at = u * (proposed + rest);
    if (at < proposed or (proposed > 0 and rest == 0)) return proposal;
    for ([_]f32{ 3, 6, 0 }) |w| {
        cands.clearRetainingCapacity();
        if (w == 0) {
            try selectTop(alloc, logits, 1024, min_logit, cands);
        } else if (!try band(alloc, logits, @max(min_logit, max_v - w / inv_t), 1024, cands)) continue;
        var r = at - proposed;
        for (cands.items) |c| {
            if (c.id == proposal) continue;
            r -= @exp((c.p - max_v) * inv_t);
            if (r < 0) return c.id;
        }
    }
    return null;
}

/// A drafter's own guess: the token x and the distribution q it was drawn from, as weights
/// over candidate ids.
pub const Drawn = struct { x: u32, ids: []const u32, w: []const f32 };

/// The drafter's candidates a row.
pub const own_top = 1024;

/// The drafter's draw from its short row of scores (ids[i] is row i's token, under 0: none) with the random
/// number r: q is the softmax at the temperature, cut to the top_k best and to the top_p of their mass, in whole
/// numbers, w = exp * 2^24 cut to an integer (no min_p, penalties or grammar: q may be anything, as long as
/// verifySampled gets the one drawn from). The kept ids and weights go into qi and qv, best first. Null:
/// nothing to draw from. The kernel ds2_dice does this on the card; this one is its reference in tests.
pub fn drawOwn(scores: []const f32, ids: []const i32, params: SampleParams, r: u64, qi: []u32, qv: []f32) ?Drawn {
    std.debug.assert(params.temperature > 0.0 and ids.len == scores.len and scores.len <= own_top and qi.len >= scores.len and qv.len >= scores.len);
    var order: [own_top]u32 = undefined;
    var m: usize = 0;
    for (scores, ids, 0..) |v, id, i| if (id >= 0 and std.math.isFinite(v)) {
        order[m] = @intCast(i);
        m += 1;
    };
    if (m == 0) return null;
    std.mem.sort(u32, order[0..m], scores, struct {
        fn best(v: []const f32, a: u32, b: u32) bool {
            return v[a] > v[b] or (v[a] == v[b] and a < b);
        }
    }.best);
    const inv_t = ownInvT(params);
    const top = scores[order[0]];
    const k = if (params.top_k == 0) m else @min(m, params.top_k);
    var w: [own_top]u32 = undefined;
    var total: u64 = 0;
    for (order[0..k], w[0..k]) |i, *x| {
        x.* = @intFromFloat(@exp((scores[i] - top) * inv_t) * 0x1p24);
        total += x.*;
    }
    const lim: u64 = @intFromFloat(@ceil(@as(f64, std.math.clamp(params.top_p, 0, 1)) * @as(f64, @floatFromInt(total))));
    var cum: u64 = 0;
    var n: usize = 0;
    while (n < k and w[n] > 0 and (n == 0 or cum < lim)) : (n += 1) cum += w[n];
    var left: u64 = @intCast((@as(u128, r) * cum) >> 64);
    var x: u32 = @intCast(ids[order[0]]);
    var drawn = false;
    for (order[0..n], w[0..n], qi[0..n], qv[0..n]) |i, wi, *id, *v| {
        id.* = @intCast(ids[i]);
        v.* = @floatFromInt(wi);
        if (drawn) continue;
        if (left < wi) {
            x = id.*;
            drawn = true;
        } else left -= wi;
    }
    return if (n == 0) null else .{ .x = x, .ids = qi[0..n], .w = qv[0..n] };
}

/// 1 / temperature as drawOwn and ds2_dice take it (finite, so the best score's weight is 1).
pub fn ownInvT(params: SampleParams) f32 {
    return @min(1.0 / params.temperature, 1e30);
}

/// q's probability of one token, for verifySampled.
const Guess = struct {
    id: u32,
    p: f64,
    fn less(_: void, a: Guess, b: Guess) bool {
        return a.id < b.id;
    }
    fn at(q: []const Guess, id: u32) f64 {
        const i = std.sort.binarySearch(Guess, q, id, struct {
            fn order(key: u32, g: Guess) std.math.Order {
                return std.math.order(key, g.id);
            }
        }.order) orelse return 0;
        return q[i].p;
    }
};

/// Speculative sampling check of a token x drawn from the drafter's distribution q: q is the
/// weights qv over the candidate ids qi, normalised here by their sum (the drafter draws with
/// the same numbers). x is accepted with probability min(1, p(x)/q(x)); a rejection draws from
/// the residual max(0, p - q) normalised, and never returns x. p is the distribution weights()
/// gives the row. Together the emitted token has p's distribution exactly.
pub fn verifySampled(alloc: std.mem.Allocator, logits: []const f32, params: SampleParams, x: u32, qi: []const u32, qv: []const f32, rnd: std.Random) !u32 {
    return sampledOn(alloc, logits, null, params, x, qi, qv, rnd);
}

/// verify, or verifySampled where the draft was drawn, on a row cut to its best logits (at least
/// params.top_k of them, or all it has): logits[i] is token ids[i]'s, ids ascending. The whole row's token from
/// the same random numbers: the top_k best and their order are all weights() reads. For a temperature over 0,
/// top_k 1 .. 1024 and no penalties.
pub fn verifyTop(alloc: std.mem.Allocator, logits: []const f32, ids: []const u32, params: SampleParams, proposal: ?u32, drawn: ?Drawn, rnd: std.Random) !u32 {
    std.debug.assert(params.temperature > 0 and params.top_k >= 1 and params.top_k <= 1024 and !params.hasPenalties() and ids.len == logits.len);
    if (logits.len == 0) return error.EmptyLogits;
    if (drawn) |q| return sampledOn(alloc, logits, ids, params, q.x, q.ids, q.w, rnd);
    if (proposal) |p| return verifyAt(alloc, logits, ids, params, p, rnd.float(f64));
    var cands: std.ArrayList(Candidate) = .empty;
    defer cands.deinit(alloc);
    return drawSorted(alloc, logits, ids, params, rnd, null, &cands);
}

/// The token of a row's entry i (ids: a cut row's, verifyTop).
fn idAt(ids: ?[]const u32, i: u32) u32 {
    return if (ids) |m| m[i] else i;
}

fn sampledOn(alloc: std.mem.Allocator, logits: []const f32, ids: ?[]const u32, params: SampleParams, x: u32, qi: []const u32, qv: []const f32, rnd: std.Random) !u32 {
    if (logits.len == 0) return error.EmptyLogits;
    if (params.temperature <= 0.0) return verifyPenalised(alloc, logits, params, x, rnd);
    std.debug.assert(qi.len == qv.len);
    var qsum: f64 = 0;
    for (qv) |v| qsum += v;
    const q = try alloc.alloc(Guess, qi.len);
    defer alloc.free(q);
    for (q, qi, qv) |*g, id, v| g.* = .{ .id = id, .p = v / qsum };
    std.mem.sort(Guess, q, {}, Guess.less);
    if (ids == null and wholeVocab(logits, params)) return verifySampledWhole(logits, params, x, q, rnd);

    var cands: std.ArrayList(Candidate) = .empty;
    defer cands.deinit(alloc);
    const mass: f64 = try weights(alloc, logits, params, &cands);
    if (cands.items.len == 0 or !(mass > 0)) return idAt(ids, argmax(logits));
    for (cands.items) |*c| c.id = idAt(ids, c.id);

    var px: f64 = 0;
    for (cands.items) |c| {
        if (c.id == x) px = c.p / mass;
    }
    if (rnd.float(f64) * Guess.at(q, x) < px) return x;

    // residual: weights max(0, p - q) over the kept tokens; p alone if they are all equal
    var z: f64 = 0;
    for (cands.items) |c| z += @max(0, c.p / mass - Guess.at(q, c.id));
    const use_p = !(z > 0);
    if (use_p) z = 1;
    var r = rnd.float(f64) * z;
    var pick = cands.items[0].id;
    for (cands.items) |c| {
        const w = if (use_p) c.p / mass else @max(0, c.p / mass - Guess.at(q, c.id));
        if (!(w > 0)) continue;
        pick = c.id;
        r -= w;
        if (r < 0) return c.id;
    }
    return pick;
}

/// verifySampled when p keeps every token (but what min_p drops): no list and no sort of the
/// vocabulary. One pass for the mass; a rejection takes one more, the residual in id order
/// (any order draws from it). q: sorted by id, each id once.
fn verifySampledWhole(logits: []const f32, params: SampleParams, x: u32, q: []const Guess, rnd: std.Random) u32 {
    const inv_t = 1.0 / params.temperature;
    const max_v = scan.max(logits);
    if (!std.math.isFinite(max_v) or !std.math.isFinite(inv_t)) return argmax(logits);
    const min_logit = if (params.min_p > 0.0) max_v + @log(params.min_p) / inv_t else -std.math.inf(f32);
    const W = struct {
        fn of(v: f32, lo: f32, top: f32, k: f32) f64 {
            return if (v != -std.math.inf(f32) and v >= lo) @exp((v - top) * k) else 0;
        }
    };
    var mass: f64 = 0;
    for (logits) |v| mass += W.of(v, min_logit, max_v, inv_t);
    const px = if (x < logits.len) W.of(logits[x], min_logit, max_v, inv_t) / mass else 0;
    if (rnd.float(f64) * Guess.at(q, x) < px) return x;

    // the residual's mass is p's (1) less what q covers of it
    var z: f64 = 1;
    for (q) |g| {
        if (g.id < logits.len) z -= @min(g.p, W.of(logits[g.id], min_logit, max_v, inv_t) / mass);
    }
    const use_p = !(z > 0);
    if (use_p) z = 1;
    var r = rnd.float(f64) * z;
    var pick = argmax(logits);
    var next: usize = 0; // q's next id
    for (logits, 0..) |v, id| {
        var w = W.of(v, min_logit, max_v, inv_t) / mass;
        if (next < q.len and q[next].id == id) {
            if (!use_p) w = @max(0, w - q[next].p);
            next += 1;
        }
        if (!(w > 0)) continue;
        pick = @intCast(id);
        r -= w;
        if (r < 0) break;
    }
    return pick;
}

test "temperature alone: draws and verification without the full sort give its tokens" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(11);
    const rnd = prng.random();
    const logits = try a.alloc(f32, 20_000);
    defer a.free(logits);
    var cands: std.ArrayList(Candidate) = .empty;
    defer cands.deinit(a);
    var fast: [2]usize = @splat(0);
    for ([_]f32{ 0.5, 1.5, 3 }) |spread| for ([_]f32{ 0, 0.001 }) |min_p| {
        for (logits) |*v| v.* = spread * rnd.floatNorm(f32);
        logits[7] = 5 * spread;
        logits[9] = -std.math.inf(f32);
        const params: SampleParams = .{ .temperature = 0.8, .top_p = 1, .top_k = 0, .min_p = min_p };
        var full: std.ArrayList(Candidate) = .empty;
        defer full.deinit(a);
        const mass = try weights(a, logits, params, &full);
        // every kept token in the same order: weights' f32 sums cut the far tail
        var all: std.ArrayList(Candidate) = .empty;
        defer all.deinit(a);
        try selectTop(a, logits, @intCast(logits.len), if (min_p > 0) scan.max(logits) + @log(min_p) * 0.8 else -std.math.inf(f32), &all);
        for (all.items) |*c| c.p = @exp((c.p - scan.max(logits)) * (1.0 / params.temperature));
        for (0..200) |i| {
            const x = rnd.float(f32);
            cands.clearRetainingCapacity();
            if (try drawWhole(a, logits, params, x, &cands)) |id| {
                fast[0] += 1;
                var r = x * mass;
                const want = for (full.items) |c| {
                    r -= c.p;
                    if (r <= 0) break c.id;
                } else full.items[0].id;
                try std.testing.expectEqual(want, id);
            }
            const prop: u32 = if (i % 3 == 0) 9 else if (i % 3 == 1) 7 else rnd.uintLessThan(u32, 20_000);
            const u = rnd.float(f64);
            cands.clearRetainingCapacity();
            if (try verifyWhole(a, logits, params, prop, u, &cands)) |id| {
                fast[1] += 1;
                var pm: f64 = 0;
                var rm: f64 = 0;
                for (all.items) |c| if (c.id == prop) {
                    pm = c.p;
                } else {
                    rm += c.p;
                };
                var r = u * (pm + rm) - pm;
                const want = if (r < 0) prop else for (all.items) |c| {
                    if (c.id == prop) continue;
                    r -= c.p;
                    if (r < 0) break c.id;
                } else return error.TestUnexpectedResult;
                try std.testing.expectEqual(want, id);
            }
        }
    };
    try std.testing.expect(fast[0] > 100 and fast[1] > 300);
}

test "point-mass verification distribution is exact under a uniform sweep" {
    const a = std.testing.allocator;
    const logits = [_]f32{ 5.0, 4.2, 3.6, 3.0, 2.4, 1.8, 1.2, 0.6, 0, -0.6, -1.2, -2, -3, -4, -6, -10 };
    const params: SampleParams = .{ .temperature = 1.3, .top_k = 6, .top_p = 0.85, .min_p = 0.04 };
    var cands: std.ArrayList(Candidate) = .empty;
    defer cands.deinit(a);
    const mass = try weights(a, &logits, params, &cands);
    try std.testing.expect(cands.items.len >= 3);
    var outside: u32 = 6;
    for (cands.items) |c| if (c.id == outside) {
        outside = @intCast(logits.len - 1);
    };
    try std.testing.expect(outside < logits.len);
    for (cands.items) |c| try std.testing.expect(c.id != outside);
    const n = 100_000;
    const proposals = [_]?u32{ cands.items[0].id, cands.items[1].id, cands.items[2].id, outside };
    for (proposals) |proposal| {
        var hist: [logits.len]usize = @splat(0);
        for (0..n) |i| {
            const u = (@as(f64, @floatFromInt(i)) + 0.5) / @as(f64, n);
            hist[try verifyAt(a, &logits, null, params, proposal, u)] += 1;
        }
        for (cands.items) |c| {
            const want = @as(f64, c.p) / @as(f64, mass);
            const got = @as(f64, @floatFromInt(hist[c.id])) / @as(f64, n);
            try std.testing.expect(@abs(got - want) <= 2e-5);
        }
        for (logits, 0..) |_, id| {
            var kept = false;
            for (cands.items) |c| kept = kept or c.id == id;
            if (!kept) try std.testing.expectEqual(@as(usize, 0), hist[id]);
        }
        // the outside proposal never appears; its histogram is sample's
        // distribution (weights() is the distribution sample() draws from)
        try std.testing.expectEqual(@as(usize, 0), hist[outside]);
        var total: usize = 0;
        for (hist) |h| total += h;
        try std.testing.expectEqual(@as(usize, n), total);
    }
}

test "own dice: a token drafted from q and checked against p keeps p's chances" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x0d1ce);
    const rnd = prng.random();
    const logits = [_]f32{ 1.2, 0.3, -0.5, 2.0, 0.9, -1.1, 1.6, -3.0 };
    const qv = [_]f32{ 0.05, 0.4, 0.1, 0.02, 0.2, 0.1, 0.1, 0.03 };
    const qi = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 7 };
    const cases = [_]SampleParams{
        .{ .temperature = 1.0, .top_p = 1, .top_k = 0, .min_p = 0 },
        .{ .temperature = 0.8, .top_p = 1, .top_k = 3, .min_p = 0 },
        .{ .temperature = 1.0, .top_p = 0.85, .top_k = 0, .min_p = 0.05 },
        .{ .temperature = 0.9, .top_p = 0.9, .top_k = 5, .min_p = 0 },
    };
    const n: usize = 200_000;
    for (cases) |params| {
        // p by hand: min_p against the best, then top_k, then top_p over what is left
        var p: [8]f64 = @splat(0);
        var mx: f64 = -std.math.inf(f64);
        for (logits) |v| mx = @max(mx, @as(f64, v));
        var keep: [8]bool = @splat(false);
        for (logits, 0..) |v, i| keep[i] = params.min_p <= 0 or @exp((@as(f64, v) - mx) / @as(f64, params.temperature)) >= params.min_p;
        if (params.top_k > 0) {
            var order = [_]usize{ 0, 1, 2, 3, 4, 5, 6, 7 };
            std.mem.sort(usize, &order, &logits, struct {
                fn gt(l: *const [8]f32, x: usize, y: usize) bool {
                    return l[x] > l[y];
                }
            }.gt);
            var rank: usize = 0;
            for (order) |i| {
                if (!keep[i]) continue;
                rank += 1;
                if (rank > params.top_k) keep[i] = false;
            }
        }
        var total: f64 = 0;
        for (logits, 0..) |v, i| if (keep[i]) {
            p[i] = @exp((@as(f64, v) - mx) / @as(f64, params.temperature));
            total += p[i];
        };
        if (params.top_p < 1) {
            var order = [_]usize{ 0, 1, 2, 3, 4, 5, 6, 7 };
            std.mem.sort(usize, &order, &p, struct {
                fn gt(w: *const [8]f64, x: usize, y: usize) bool {
                    return w[x] > w[y];
                }
            }.gt);
            var cum: f64 = 0;
            var stop: usize = 0;
            for (order) |i| {
                if (p[i] == 0) continue;
                cum += p[i];
                stop += 1;
                if (cum >= params.top_p * total) break;
            }
            for (order[stop..]) |i| p[i] = 0;
        }
        total = 0;
        for (p) |w| total += w;
        for (&p) |*w| w.* /= total;

        var direct: [8]usize = @splat(0);
        var drafted: [8]usize = @splat(0);
        var few: [8]usize = @splat(0); // a q over some ids only, as the drafter keeps it
        const few_i = [_]u32{ 6, 3, 1 };
        const few_v = [_]f32{ 2.0, 1.0, 1.0 };
        var qsum: f64 = 0;
        for (qv) |v| qsum += v;
        for (0..n) |_| {
            direct[try sample(a, &logits, params, rnd)] += 1;
            // the draft: a token from q, then the check against p
            var u = rnd.float(f64) * qsum;
            var x: u32 = 7;
            for (qv, 0..) |v, i| {
                u -= v;
                if (u < 0) {
                    x = @intCast(i);
                    break;
                }
            }
            drafted[try verifySampled(a, &logits, params, x, &qi, &qv, rnd)] += 1;
            var sc: [3]f32 = undefined;
            var fi: [3]i32 = undefined;
            for (&sc, &fi, few_v, few_i) |*v, *id, w, i| {
                v.* = @log(w);
                id.* = @intCast(i);
            }
            var di: [3]u32 = undefined;
            var dv: [3]f32 = undefined;
            const d = drawOwn(&sc, &fi, .{ .temperature = 1, .top_p = 1, .top_k = 0 }, rnd.int(u64), &di, &dv).?;
            few[try verifySampled(a, &logits, params, d.x, d.ids, d.w, rnd)] += 1;
        }
        for (p, 0..) |pi, i| {
            for ([_]usize{ direct[i], drafted[i], few[i] }) |c| {
                const f = @as(f64, @floatFromInt(c)) / @as(f64, @floatFromInt(n));
                if (pi == 0) {
                    try std.testing.expectEqual(@as(usize, 0), c);
                } else {
                    const bound = 5 * @sqrt(pi * (1 - pi) / @as(f64, @floatFromInt(n)));
                    try std.testing.expect(@abs(f - pi) <= bound);
                }
            }
        }
    }
}

test "penalties: presence once, frequency per count, repetition multiplicative" {
    const a = std.testing.allocator;
    var c: Counts = .{};
    defer c.deinit(a);
    try c.add(a, 0);
    try c.add(a, 0);
    try c.add(a, 1);
    var lg = [_]f32{ 4, -2, 10 };
    applyPenalty(&lg, .{ .presence_penalty = 1.5, .frequency_penalty = 0.25 }, &c);
    try std.testing.expectEqual(@as(f32, 4 - 1.5 - 0.5), lg[0]);
    try std.testing.expectEqual(@as(f32, -2 - 1.5 - 0.25), lg[1]);
    try std.testing.expectEqual(@as(f32, 10), lg[2]);
    var lg2 = [_]f32{ 4, -2, 10 };
    applyPenalty(&lg2, .{ .repetition_penalty = 2.0, .presence_penalty = 0 }, &c);
    try std.testing.expectEqual(@as(f32, 2), lg2[0]);
    try std.testing.expectEqual(@as(f32, -4), lg2[1]);
    // greedy: a strong presence penalty dethrones the seen token
    var prng = std.Random.DefaultPrng.init(7);
    var counts: Counts = .{};
    defer counts.deinit(a);
    try counts.add(a, 0);
    var lg3 = [_]f32{ 5, 1 };
    try std.testing.expectEqual(@as(u32, 1), try sampleC(a, &lg3, .{ .presence_penalty = 10 }, &counts, prng.random()));
    try std.testing.expectEqualSlices(f32, &.{ 5, 1 }, &lg3); // restored
    try std.testing.expectEqual(@as(u32, 1), argmaxPenalised(&.{ 5, 1 }, .{ .presence_penalty = 10 }, &counts));
    // compact rows: ids map to full token ids
    var compact = [_]f32{ 5, 1 };
    applyPenaltyIds(&compact, &.{ 7, 9 }, .{ .presence_penalty = 2 }, &counts);
    try std.testing.expectEqual(@as(f32, 5), compact[0]);
    try counts.add(a, 7);
    applyPenaltyIds(&compact, &.{ 7, 9 }, .{ .presence_penalty = 2 }, &counts);
    try std.testing.expectEqual(@as(f32, 3), compact[0]);
}

test "model defaults follow Qwen guidance; explicit fields win" {
    const on = modelDefaults(true, false);
    try std.testing.expectEqual(@as(f32, 1.0), on.temperature);
    try std.testing.expectEqual(@as(f32, 0.95), on.top_p);
    try std.testing.expectEqual(@as(u32, 20), on.top_k);
    try std.testing.expectEqual(@as(f32, 0), on.presence_penalty);
    try std.testing.expectEqual(@as(f32, 0), modelDefaults(true, true).presence_penalty);
    const off = modelDefaults(false, false);
    try std.testing.expectEqual(@as(f32, 0.7), off.temperature);
    try std.testing.expectEqual(@as(f32, 0.8), off.top_p);
    try std.testing.expectEqual(@as(f32, 1.5), off.presence_penalty);
    // thinking off with tools: presence 0 in both branches (never penalise tool args)
    try std.testing.expectEqual(@as(f32, 0), modelDefaults(false, true).presence_penalty);
    try std.testing.expectEqual(@as(f32, 0.7), modelDefaults(false, true).temperature);
    const req: SampleParams = .{ .temperature = 0, .given = SampleParams.given_temperature };
    try std.testing.expectEqual(@as(f32, 0), effective(req, true, false).temperature);
    try std.testing.expectEqual(@as(f32, 0.95), effective(req, true, false).top_p);
}

test "generation_config under mode defaults; any client field disables injection" {
    // a checkpoint field (given in default_sample) survives every mode
    const gen: SampleParams = .{ .temperature = 0.6, .given = SampleParams.given_temperature };
    const over = effectiveOver(gen, modelDefaults(false, true));
    try std.testing.expectEqual(@as(f32, 0.6), over.temperature);
    try std.testing.expectEqual(@as(f32, 0.8), over.top_p); // not set: mode default
    try std.testing.expectEqual(@as(f32, 0), over.presence_penalty); // tools present
    // /v1 rule: sending ANY field -> no injected penalties or mode defaults for the rest
    const sent: SampleParams = .{ .temperature = 0.3, .given = SampleParams.given_temperature };
    const got = effectiveClient(sent, modelDefaults(true, false));
    try std.testing.expectEqual(@as(f32, 0.3), got.temperature);
    try std.testing.expectEqual(@as(f32, 1.0), got.top_p); // neutral, not injected 0.95
    try std.testing.expectEqual(@as(f32, 0), got.presence_penalty);
    try std.testing.expectEqual(@as(f32, 1.0), got.repetition_penalty);
    // sending none -> the defaults verbatim
    const none: SampleParams = .{};
    try std.testing.expectEqual(modelDefaults(true, false), effectiveClient(none, modelDefaults(true, false)));
}

test "penaliseRow/restoreRow round-trips touched ids only" {
    const a = std.testing.allocator;
    var counts: Counts = .{};
    defer counts.deinit(a);
    try counts.add(a, 0);
    try counts.add(a, 2);
    var lg = [_]f32{ 5, 1, 3 };
    const saved = try penaliseRow(a, &lg, .{ .presence_penalty = 2 }, &counts);
    defer if (saved.len > 0) a.free(saved);
    try std.testing.expectEqual(@as(f32, 3), lg[0]);
    try std.testing.expectEqual(@as(f32, 1), lg[1]); // untouched
    try std.testing.expectEqual(@as(f32, 1), lg[2]);
    restoreRow(&lg, saved);
    try std.testing.expectEqualSlices(f32, &.{ 5, 1, 3 }, &lg);
    // no penalties / no counts: empty save, row untouched
    const none = try penaliseRow(a, &lg, .{}, &counts);
    try std.testing.expectEqual(@as(usize, 0), none.len);
    try std.testing.expectEqualSlices(f32, &.{ 5, 1, 3 }, &lg);
}

test "penaliseRow: a counted id past the row is skipped and the result frees cleanly (#140)" {
    const a = std.testing.allocator;
    var counts: Counts = .{};
    defer counts.deinit(a);
    try counts.add(a, 1);
    try counts.add(a, 99);
    var lg = [_]f32{ 5, 1, 3 };
    const saved = try penaliseRow(a, &lg, .{ .presence_penalty = 2 }, &counts);
    defer a.free(saved);
    try std.testing.expectEqual(@as(usize, 1), saved.len);
    restoreRow(&lg, saved);
    try std.testing.expectEqualSlices(f32, &.{ 5, 1, 3 }, &lg);
}

test "Sampler: greedy argmax and top-p/min-p sampling" {
    const logits = [_]f32{ -1.0, 0.2, 4.5, 1.1, -3.0 };
    try std.testing.expectEqual(@as(u32, 2), argmax(&logits));

    var prng = std.Random.DefaultPrng.init(0x5A39_1E01);
    const id = try sample(std.testing.allocator, &logits, .{ .temperature = 0.7, .top_p = 0.9, .min_p = 0.05 }, prng.random());
    try std.testing.expect(id < logits.len);

    // top_k = 2 can only ever return the two largest logits
    for (0..200) |_| {
        const k = try sample(std.testing.allocator, &logits, .{ .temperature = 5.0, .top_p = 1.0, .top_k = 2 }, prng.random());
        try std.testing.expect(k == 2 or k == 3);
    }
}

test "NaN is masked, +inf wins, all-masked and tiny temperatures stay in range" {
    const a = std.testing.allocator;
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    try std.testing.expectEqual(@as(u32, 2), argmax(&.{ nan, 1, 5 }));
    try std.testing.expectEqual(@as(u32, 0), argmax(&.{ -inf, nan }));
    var prng = std.Random.DefaultPrng.init(1);
    // NaN never drawn, and does not freeze the draw on one token
    for ([_]SampleParams{
        .{ .temperature = 1, .top_p = 1, .top_k = 3 },
        .{ .temperature = 1, .top_p = 1 },
        .{ .temperature = 1, .top_p = 0.99 },
    }) |p| {
        var seen = [_]bool{ false, false, false };
        for (0..200) |_| {
            const id = try sample(a, &.{ 0, nan, 0 }, p, prng.random());
            try std.testing.expect(id != 1);
            seen[id] = true;
        }
        try std.testing.expect(seen[0] and seen[2]);
        try std.testing.expect(try verify(a, &.{ 0, nan, 0 }, p, 1, prng.random()) != 1);
    }
    for ([_]SampleParams{ .{ .temperature = 1, .top_p = 1 }, .{ .temperature = 1, .top_p = 0.9 }, .{ .temperature = 1, .top_k = 2 } }) |p| {
        try std.testing.expectEqual(@as(u32, 1), try sample(a, &.{ 3, inf, inf }, p, prng.random()));
        try std.testing.expectEqual(@as(u32, 0), try sample(a, &.{ -inf, nan, -inf }, p, prng.random()));
        try std.testing.expectEqual(@as(u32, 1), try verify(a, &.{ 3, inf, 0 }, p, 0, prng.random()));
    }
    try std.testing.expectError(error.EmptyLogits, sample(a, &.{}, .{}, prng.random()));
    try std.testing.expectError(error.EmptyLogits, verify(a, &.{}, .{ .temperature = 1 }, 0, prng.random()));
    // a denormal temperature makes 1/t infinite: greedy
    try std.testing.expectEqual(@as(u32, 1), try sample(a, &.{ 0, 5, 1 }, .{ .temperature = 1e-45, .top_p = 0.9 }, prng.random()));
}

test "compact sampling matches full masked sampling with the same seed" {
    const ids = [_]u32{ 1, 3, 4, 7, 10 };
    const compact = [_]f32{ 0.7, 1.5, 1.5, 0.6, -8 };
    var masked: [13]f32 = @splat(-std.math.inf(f32));
    for (ids, compact) |id, logit| masked[id] = logit;
    for ([_]SampleParams{
        .{ .temperature = 0 },
        .{ .temperature = 0.7, .top_p = 1 },
        .{ .temperature = 0.7, .top_p = 0.8 },
        .{ .temperature = 0.7, .top_p = 1, .min_p = 0.35 },
        .{ .temperature = 2.0, .top_p = 1, .top_k = 2 },
        .{ .temperature = 2.0, .top_p = 0.9, .top_k = 8 },
        .{ .temperature = 1.5, .top_p = 0.85, .min_p = 0.3, .top_k = 3 },
    }) |params| {
        var compact_prng = std.Random.DefaultPrng.init(123);
        var masked_prng = std.Random.DefaultPrng.init(123);
        for (0..200) |_| {
            const index = try sample(std.testing.allocator, &compact, params, compact_prng.random());
            const expected = try sample(std.testing.allocator, &masked, params, masked_prng.random());
            try std.testing.expectEqual(expected, ids[index]);
        }
    }
}

test "compact row penalties hit by token id, not by slot index" {
    const a = std.testing.allocator;
    var counts: Counts = .{};
    defer counts.deinit(a);
    try counts.add(a, 7);
    const p: SampleParams = .{ .presence_penalty = 10 };
    const ids = [_]u32{ 3, 7, 9 };
    // by id: token 7 (slot 1) drops to -5, so argmax picks slot 2 (token 9)
    var lg = [_]f32{ 1.0, 5.0, 4.0 };
    applyPenaltyIds(&lg, &ids, p, &counts);
    try std.testing.expectEqual(@as(u32, 2), argmax(&lg));
    // by slot index (the old compact path): slot 1 is checked against counts{1},
    // so token 7 keeps its logit and wins
    try std.testing.expectEqual(@as(u32, 1), argmaxPenalised(&.{ 1.0, 5.0, 4.0 }, p, &counts));
}

test "top-k selection without a full sort keeps the same candidates and weights" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(9);
    const logits = try a.alloc(f32, 5000);
    defer a.free(logits);
    for (logits) |*v| v.* = prng.random().floatNorm(f32) * 3;
    for ([_]u32{ 1, 20, 300 }) |k| {
        var fast: std.ArrayList(Candidate) = .empty;
        defer fast.deinit(a);
        const pa = SampleParams{ .temperature = 0.8, .top_p = 0.9, .top_k = k, .presence_penalty = 0 };
        const sa = try weights(a, logits, pa, &fast);
        var slow_k: std.ArrayList(Candidate) = .empty;
        defer slow_k.deinit(a);
        const sc = try weightsSorted(a, logits, pa, &slow_k);
        try std.testing.expectEqual(slow_k.items.len, fast.items.len);
        for (slow_k.items, fast.items) |x, y| try std.testing.expectEqual(x.id, y.id);
        try std.testing.expectApproxEqRel(sc, sa, 1e-5);
    }
}

/// The original full-sort selection, for the test above.
fn weightsSorted(alloc: std.mem.Allocator, logits: []const f32, params: SampleParams, cands: *std.ArrayList(Candidate)) !f32 {
    const k = params.top_k;
    // top_k above 1024 takes the sorting branch; then cut to k and apply top_p by hand
    _ = try weights(alloc, logits, .{ .temperature = params.temperature, .top_p = 1.0, .min_p = params.min_p, .top_k = 4096 }, cands);
    if (cands.items.len > k) cands.shrinkRetainingCapacity(k);
    var sum: f32 = 0;
    for (cands.items) |c| sum += c.p;
    const thresh = params.top_p * sum;
    var cum: f32 = 0;
    var keep: usize = 0;
    for (cands.items, 0..) |c, i| {
        cum += c.p;
        keep = i + 1;
        if (cum >= thresh) break;
    }
    cands.shrinkRetainingCapacity(keep);
    return cum;
}

test "top_p without top_k keeps the same tokens and mass as sorting the whole vocabulary" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(3);
    const logits = try alloc.alloc(f32, 6000);
    defer alloc.free(logits);
    for (0..20) |round| {
        for (logits) |*v| v.* = prng.random().floatNorm(f32) * @as(f32, @floatFromInt(1 + round % 5));
        const p: SampleParams = .{ .temperature = 0.8, .top_p = if (round % 2 == 0) 0.9 else 0.995, .top_k = 0, .presence_penalty = 0 };
        var fast: std.ArrayList(Candidate) = .empty;
        defer fast.deinit(alloc);
        var full: std.ArrayList(Candidate) = .empty;
        defer full.deinit(alloc);
        const mf = try weights(alloc, logits, p, &fast);
        var pf = p;
        pf.top_k = 100000; // forces the sort of everything
        const ms = try weights(alloc, logits, pf, &full);
        try std.testing.expectEqual(full.items.len, fast.items.len);
        for (fast.items, full.items) |a, b| try std.testing.expectEqual(b.id, a.id);
        try std.testing.expectApproxEqRel(ms, mf, 1e-5);
    }
}

test "vector top-k scan keeps the scalar scan's candidates and order" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(17);
    const r = prng.random();
    var xs: [700]f32 = undefined;
    for (0..300) |round| {
        const n = 1 + r.uintLessThan(usize, xs.len);
        for (xs[0..n]) |*v| v.* = switch (r.uintLessThan(u8, 10)) {
            0 => std.math.nan(f32),
            1 => -std.math.inf(f32),
            2, 3 => @floatFromInt(r.uintLessThan(u8, 4)), // ties
            else => r.floatNorm(f32) * 2,
        };
        const k: u32 = 1 + r.uintLessThan(u32, 40);
        const lo: f32 = if (round % 3 == 0) 0.5 else -std.math.inf(f32);
        var got: std.ArrayList(Candidate) = .empty;
        defer got.deinit(a);
        try selectTop(a, xs[0..n], k, lo, &got);
        var want: std.ArrayList(Candidate) = .empty;
        defer want.deinit(a);
        try want.ensureTotalCapacity(a, k);
        for (xs[0..n], 0..) |v, i| insert(&want, k, lo, v, i);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(want.items), std.mem.sliceAsBytes(got.items));
    }
}

test {
    _ = scan;
}

test "the nucleus from the band is the one from the best 1024, weights and all" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(23);
    const r = prng.random();
    const xs = try a.alloc(f32, 3000);
    defer a.free(xs);
    var compared: usize = 0;
    for (0..200) |round| {
        for (xs) |*v| v.* = if (r.uintLessThan(u8, 9) == 0) @floatFromInt(r.uintLessThan(u8, 3)) else r.floatNorm(f32) * 2;
        for (0..1 + round % 20) |_| xs[r.uintLessThan(usize, xs.len)] = 6 + r.float(f32) * 10 * @as(f32, @floatFromInt(round % 3));
        const p: SampleParams = .{ .temperature = 0.3 + r.float(f32) * 1.2, .top_p = 0.5 + r.float(f32) * 0.49, .min_p = if (round % 4 == 0) 0.01 else 0, .top_k = 0, .presence_penalty = 0 };
        var got: std.ArrayList(Candidate) = .empty;
        defer got.deinit(a);
        const mg = try weights(a, xs, p, &got);
        // the selection before the band: the best 1024, cut where the mass reaches top_p
        const inv_t = 1 / p.temperature;
        const mx = scan.max(xs);
        const lo = if (p.min_p > 0) mx + @log(p.min_p) / inv_t else -std.math.inf(f32);
        var want: std.ArrayList(Candidate) = .empty;
        defer want.deinit(a);
        try selectTop(a, xs, 1024, lo, &want);
        var total: f32 = 0;
        for (xs) |v| if (v >= lo) {
            total += @exp((v - mx) * inv_t);
        };
        var cum: f32 = 0;
        const n = for (want.items, 0..) |*c, i| {
            c.p = @exp((c.p - mx) * inv_t);
            cum += c.p;
            if (cum >= p.top_p * total) break i + 1;
        } else continue; // past 1024: the full sort, as before
        try std.testing.expectEqual(cum, mg);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(want.items[0..n]), std.mem.sliceAsBytes(got.items));
        compared += 1;
    }
    try std.testing.expect(compared >= 150);
}

test "top_p 1 draws the same token as the full sort, for many seeds" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(41);
    const r = prng.random();
    const xs = try a.alloc(f32, 20000);
    defer a.free(xs);
    var fast_rows: usize = 0;
    for (0..24) |round| {
        const scale: f32 = 1 + @as(f32, @floatFromInt(round % 8)) * 2; // flat to peaked
        for (xs) |*v| v.* = r.floatNorm(f32) * scale;
        if (round % 5 == 0) for (0..300) |_| {
            xs[r.uintLessThan(usize, xs.len)] = -std.math.inf(f32);
        };
        if (round % 7 == 0) for (0..2000) |_| {
            xs[r.uintLessThan(usize, xs.len)] = 3.5; // ties
        };
        const p: SampleParams = .{ .temperature = 0.4 + r.float(f32) * 1.4, .top_p = 1.0, .min_p = if (round % 4 == 0) 0.001 else 0, .top_k = if (round % 3 == 0) 1 << 20 else 0 };
        var heads: std.ArrayList(Candidate) = .empty;
        defer heads.deinit(a);
        if (try wholeVocabHead(a, xs, p, &heads) != null) fast_rows += 1;
        for (0..40) |seed| {
            var r1 = std.Random.DefaultPrng.init(seed * 7919 + round);
            var r2 = std.Random.DefaultPrng.init(seed * 7919 + round);
            const got = try sampleInnerAlloc(a, xs, p, r1.random());
            const want = try sampleSorted(a, xs, p, r2.random());
            try std.testing.expectEqual(want, got);
            try std.testing.expectEqual(r2.random().int(u64), r1.random().int(u64)); // same draws consumed
        }
    }
    try std.testing.expect(fast_rows >= 6);
}

test "no_dash: a banned token is never picked, the row is whole again after, and code may have it" {
    const gpa = std.testing.allocator;
    defer dash.set(&.{}, &.{}, std.math.maxInt(u32), std.math.maxInt(u32));
    dash.set(&.{ 1, 4 }, &.{}, 6, 7);
    var c: Counts = .{};
    defer c.deinit(gpa);
    var rng = std.Random.DefaultPrng.init(3);
    var row = [_]f32{ 1, 9, 2, 1, 8, 0, 0, 0 };
    const was = row;
    for ([_]SampleParams{ .{ .temperature = 1, .no_dash = true }, .{ .temperature = 1, .no_dash = true, .presence_penalty = 0.5 } }) |p| {
        for (0..200) |_| {
            const id = try sampleC(gpa, &row, p, &c, rng.random());
            try std.testing.expect(id != 1 and id != 4);
            try std.testing.expectEqualSlices(f32, &was, &row);
        }
        try std.testing.expectEqual(@as(u32, 2), argmaxPenalised(&row, p, &c));
        try c.add(gpa, 3);
    }
    var few = [_]f32{ 9, 2, 8 };
    applyPenaltyIds(&few, &.{ 1, 2, 4 }, .{ .no_dash = true }, &c);
    try std.testing.expectEqual(@as(u32, 1), argmax(&few));
    try c.add(gpa, 6); // a tool call begins
    try std.testing.expectEqual(@as(u32, 1), argmaxPenalised(&row, .{ .no_dash = true }, &c));
}

test "a row cut to its best logits gives the whole row's tokens from the same random numbers" {
    const a = std.testing.allocator;
    const V = 3000;
    var prng = std.Random.DefaultPrng.init(5);
    const rnd = prng.random();
    const row = try a.alloc(f32, V);
    defer a.free(row);
    var trials: usize = 0;
    for ([_]u32{ 1, 2, 20, 64 }) |k| for ([_]f32{ 0.3, 0.95, 1 }) |top_p| for ([_]f32{ 0, 0.2 }) |min_p| {
        const params: SampleParams = .{ .temperature = 1, .top_k = k, .top_p = top_p, .min_p = min_p };
        for (0..40) |round| {
            // steps of a quarter: ties at the top and at the k-th
            for (row) |*v| v.* = @round(rnd.floatNorm(f32) * 4) / 4;
            if (round == 0) @memset(row[3..], -std.math.inf(f32)); // fewer than k
            var order: [V]u32 = undefined;
            var m: usize = 0;
            for (row, 0..) |v, id| if (v != -std.math.inf(f32)) {
                order[m] = @intCast(id);
                m += 1;
            };
            std.mem.sort(u32, order[0..m], row, struct {
                fn better(r: []f32, x: u32, y: u32) bool {
                    return r[x] > r[y] or (r[x] == r[y] and x < y);
                }
            }.better);
            const n = @min(m, k);
            std.mem.sort(u32, order[0..n], {}, std.sort.asc(u32));
            var cut: [64]f32 = undefined;
            for (order[0..n], cut[0..n]) |id, *v| v.* = row[id];
            // a draft among the best, one far off, none; then a drawn one
            const q: Drawn = .{ .x = order[rnd.uintLessThan(usize, n)], .ids = &.{ 1, 2, order[0] }, .w = &.{ 3, 2, 5 } };
            const drawn: Drawn = .{ .x = if (round % 2 == 0) order[0] else 1, .ids = q.ids, .w = q.w };
            for ([_]?u32{ q.x, 0, null }) |draft| for ([_]?Drawn{ null, drawn }) |d| {
                var one = std.Random.DefaultPrng.init(trials);
                var two = std.Random.DefaultPrng.init(trials);
                trials += 1;
                const want = if (d) |g| try verifySampled(a, row, params, g.x, g.ids, g.w, one.random()) else try verifyPenalised(a, row, params, draft, one.random());
                try std.testing.expectEqual(want, try verifyTop(a, cut[0..n], order[0..n], params, draft, d, two.random()));
                try std.testing.expectEqual(one.random().int(u64), two.random().int(u64));
            };
        }
    };
}
