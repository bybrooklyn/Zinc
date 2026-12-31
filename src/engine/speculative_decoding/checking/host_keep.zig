//! A round checked on the processor and cut back to its first n rows, without running them again: the pass kept what
//! those rows need (gdn_round.zig: the GDN projections, the index keys, the final streams), so the state becomes the
//! one that feeding the n tokens one after another leaves, bit for bit. It cost a second pass before, on a Mac nearly
//! as much as the round.
const std = @import("std");
const Config = @import("../../models/qwen4/config.zig").Config;
const gdn_round = @import("../../attention/linear/gdn_round.zig");
const Snapshot = @import("../../chats/snapshot.zig").Snapshot;
const hyper = @import("../../models/qwen4/hyper.zig");
const ple = @import("../../engram/ple.zig");

/// Attention layer li's index keys of the round's n rows (iq as projected: chunk rotates its other half in place).
pub fn keepKeys(c: *const Config, r: *gdn_round.Round, li: usize, iq: []const f32, n: usize) void {
    const D = c.idx_head_dim;
    const to = r.keys[li] orelse return;
    for (0..n) |t| @memcpy(to[t * D ..][0..D], iq[(t * (c.idx_heads + 1) + c.idx_heads) * D ..][0..D]);
}

/// The state after the round over `tokens` becomes the one after its first n; snap is from the round's start. False:
/// not possible here (nothing done), the caller restores and runs the n tokens again.
pub fn keep(m: anytype, st: anytype, snap: *const Snapshot, r: *gdn_round.Round, tokens: []const u32, n: usize) bool {
    const c = &m.cfg;
    const W = st.streams.len;
    if (snap.gdn or r.n_segs != 1 or r.n != tokens.len or n == 0 or n > tokens.len or st.pos != snap.pos + tokens.len) return false;
    for (st.layers) |*ls| if (ls.ple) |p| if (tokens.len * W > p.ring.len) return false; // (a row's frame is overwritten)
    if (st.kv_codec != snap.codec) return false;
    gdn_round.commitChain(r, m, st, n);
    const P = snap.pos + n;
    const gsz = c.idx_group;
    for (st.layers, snap.layers, r.keys) |*ls, *l, keys| {
        if (ls.attn) |*as| {
            as.truncate(P);
            as.groups.truncate(P / gsz);
            // the open group: what it held before the round, if it began there, and the kept rows since
            const open = P % gsz;
            const before = open > n;
            if (before) @memcpy(as.tail, l.tail) else @memset(as.tail, 0);
            const D = as.tail.len;
            for (if (before) 0 else n - open..n) |t| for (as.tail, keys.?[t * D ..][0..D]) |*x, k| {
                x.* += k;
            };
            as.tail_n = open;
            as.tail_pos3 = st.pos3(P - open);
        }
        if (ls.ple) |*p| {
            @memcpy(p.hist, l.ple_hist);
            for (tokens[0..n]) |t| ple.push(p.hist, t);
            const frames = p.ring.len / W;
            for (n..tokens.len) |j| {
                const at = (l.ple_next + j) % frames * W;
                @memcpy(p.ring[at..][0..W], l.ple_ring[at..][0..W]);
            }
            p.next = (l.ple_next + n) % frames;
        }
    }
    st.pos = P;
    @memcpy(st.streams, r.final[(n - 1) * W ..][0..W]);
    hyper.pre(c, st, &m.mixer, st.x[0..c.hidden_size], null);
    return true;
}
