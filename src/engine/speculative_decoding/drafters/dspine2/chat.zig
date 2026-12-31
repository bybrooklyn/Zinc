//! The drafter as a chat uses it: prompt, accepted words, proposals.
const std = @import("std");
pub const Gpu = @import("../../../hardware/gpu.zig").Gpu;
const spec = @import("../../spec.zig");
const dspine2 = @import("../dspine2.zig");
const H = dspine2.H;
const B = dspine2.B;
const qsa = dspine2.qsa;
const max_ctx = dspine2.max_ctx;
const common = dspine2.common;
const special = dspine2.special;
const recent = dspine2.recent;
const Input = dspine2.Input;
const DSpine2 = dspine2.DSpine2;
pub const at = DSpine2.at;

pub fn prompt(ctx: *anyopaque, prefix: []const u32, kept: bool) void {
    const d: *DSpine2 = @ptrCast(@alignCast(ctx));
    d.row = null;
    if (d.look) |*l| { // (it compares the tokens itself)
        const o = l.specOptions().drafter;
        o.prompt.?(o.ctx, prefix, true);
    }
    if (kept and d.ready and std.mem.eql(u32, prefix, d.seen.items)) return;
    // the taps of a prefix's last positions are gone: drafts start again with the next tokens
    d.nb = 0;
    d.seen.clearRetainingCapacity();
    d.ready = true;
    d.seen.appendSlice(d.gpa, prefix) catch {
        d.ready = false;
    };
}

pub fn accept(ctx: *anyopaque, tokens: []const u32, _: []const f32) void {
    const d: *DSpine2 = @ptrCast(@alignCast(ctx));
    if (!d.ready or tokens.len == 0) return;
    d.row = @intCast(tokens.len - 1);
    d.seen.appendSlice(d.gpa, tokens) catch {
        d.ready = false;
        return;
    };
    d.take(tokens.len) catch {
        d.ready = false;
    };
}

/// The target's states at the last of n new tokens, into the buffers draft reads.
pub fn take(d: *DSpine2, tokens: usize) !void {
    const n: usize = @min(3, tokens);
    const t = &d.taps;
    const W = t.width();
    for (0..2) |w| {
        const q = at(d.b.bnd, 3 * w * H);
        for (n..3) |j| try d.gpu.copy(at(q, (j - n) * H), at(q, j * H), H);
        if (t.on_dev) try d.gpu.copy(at(q, (3 - n) * H), t.devRow(5 + w, tokens - n), n * H) else for (0..n) |j|
            try d.gpu.put(at(q, (3 - n + j) * H), t.rows[(tokens - n + j - t.first) * W + (5 + w) * H ..][0..H]);
    }
    for ([_]usize{ 0, 1, 2, 3, 4, 7 }, 0..) |k, i| {
        const to = at(d.b.taps, i * H);
        if (t.on_dev) try d.gpu.copy(to, t.devRow(k, tokens - 1), H) else try d.gpu.put(to, t.rows[(tokens - 1 - t.first) * W + k * H ..][0..H]);
    }
    d.nb = @min(3, d.nb + n);
}

pub fn confidence(ctx: *anyopaque, out: []f32) usize {
    const d: *DSpine2 = @ptrCast(@alignCast(ctx));
    const n = @min(out.len, d.n_conf);
    @memcpy(out[0..n], d.conf[0..n]);
    return n;
}

/// Prompt lookup's draft, for a round DSpine2 has no input for.
pub fn lookup(d: *DSpine2, history: []const u32, out: []u32) usize {
    d.n_conf = 0;
    d.dice.made = 0;
    if (d.look == null) d.look = spec.Lookup.init(d.gpa, B, .{}) catch return 0;
    const o = d.look.?.specOptions().drafter;
    d.looked = true;
    return o.propose(o.ctx, history, out);
}

pub fn observe(ctx: *anyopaque, accepted: usize, drafted: usize) void {
    const d: *DSpine2 = @ptrCast(@alignCast(ctx));
    if (!d.looked) return;
    const o = d.look.?.specOptions().drafter;
    o.observe.?(o.ctx, accepted, drafted);
}

pub fn propose(ctx: *anyopaque, history: []const u32, out: []u32) usize {
    const d: *DSpine2 = @ptrCast(@alignCast(ctx));
    d.n_conf = 0;
    d.dice.made = 0;
    d.looked = false;
    if (out.len == 0) return 0;
    if (!d.ready or d.nb == 0 or history.len != d.seen.items.len + 1) return d.lookup(history, out);
    const t0 = Gpu.now();
    defer d.draft_ns += Gpu.now() - t0;
    var got: [B]u32 = undefined;
    const in = (d.input(history[history.len - 1]) catch null) orelse {
        d.misses +|= 1;
        if (d.misses == 8) std.debug.print("zn: DSpine2 cannot read this chat's keys on the card ({d} tokens): prompt lookup drafts instead\n", .{history.len});
        return d.lookup(history, out);
    };
    d.misses = 0;
    d.readAhead(in.anchor, &.{});
    const wide = for (history[history.len -| recent..]) |t| {
        if (t >= common and t < special) break true;
    } else false;
    const made = d.draft(in, wide, &got, &d.conf) catch |e| {
        std.debug.print("zn: DSpine2 stops drafting: {s}\n", .{@errorName(e)});
        d.ready = false;
        return 0;
    };
    d.drafts += 1;
    const n = @min(out.len, made);
    @memcpy(out[0..n], got[0..n]);
    d.n_conf = n;
    return n;
}

/// The target's state as it stands (null: a layer's KV or a GDN state is not in VRAM).
pub fn input(d: *DSpine2, anchor: u32) !?Input {
    const st = d.st orelse return null;
    const dev = d.dev orelse st.dev orelse return null;
    const a = dev.ad orelse return null;
    if (anchor >= d.lm_head.rows or st.pos != d.seen.items.len) return null;
    if (a.pos != st.pos) try a.sync(st);
    if (a.stale or a.pos != st.pos) return null;
    var in: Input = .{ .anchor = anchor, .pos = st.pos, .taps = d.b.taps, .bnd = .{ d.b.bnd, at(d.b.bnd, 3 * H) }, .nb = d.nb, .k = undefined, .v = undefined, .state = undefined, .codec = if (a.i8) .int8 else if (a.nv4) .nvfp4 else .bf16 };
    for (qsa, &in.k, &in.v) |li, *k, *v| {
        const x = a.layers[li] orelse return null;
        if (!x.on) return null;
        k.* = x.k;
        v.* = x.v;
    }
    for ([_]usize{ 34, 38 }, &in.state) |li, *s| s.* = (dev.gdn[li] orelse return null).s;
    if (a.m.kb == max_ctx / 4) a.keepPicks(&qsa, d.kn.keep) catch {}; // (from the next round on)
    in.picks = a.kept_sel;
    if (d.row) |r| if (r < a.kept_n) {
        in.row = r;
    };
    return in;
}
