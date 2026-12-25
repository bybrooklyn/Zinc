//! A short read (a tool's answer) as one round of the chat's decode: the experts in the VRAM
//! cache run there beside the CPU's rest, and attention reads the chat's K/V where the last reply
//! left it. As a prompt's chunk, all of its experts run on the CPU, and up to 64 tokens its
//! attention too, over the whole chat. ZINC_SHORT_READ=N: reads of 2 to N tokens (0: none).
//! The floats are a round's: a step's to the bit for up to 16 tokens, for more those of text
//! written again (spec_copy.zig).
const std = @import("std");
const Scheduler = @import("scheduler.zig").Scheduler;
const Ticket = @import("lane.zig").Ticket;
const debug_env = @import("debug_env");
const State = @import("../engine/state.zig").State;
const Sink = @import("../engine/prefill.zig").Sink;
const hyper = @import("../engine/hyper.zig");
const ttft = @import("../engine/ttft.zig");

/// Tests; else ZINC_SHORT_READ.
pub var force: ?usize = null;
/// Reads done as rounds so far (tests).
pub var taken: usize = 0;

/// Feed toks, the prompt's last ones, for the logits after them: as a round, else as prefillFed.
pub fn feed(s: *Scheduler, t: *Ticket, toks: []const u32, sink: ?Sink) anyerror!?[]const f32 {
    const ss = s.sessionOf(t.slot);
    if (fits(t, &ss.st, toks.len) and try round(s, t, &ss.st, toks, sink)) {
        const t0 = ttft.now();
        defer ttft.add(.head, t0);
        return s.model.headLogits(&ss.st, null);
    }
    return s.model.prefillFed(&ss.st, toks, true, null, sink);
}

fn fits(t: *const Ticket, st: *const State, n: usize) bool {
    if (n < 2 or n > force orelse debug_env.shortRead() or t.spec or t.rd == null) return false;
    if (st.trace != null or @import("../engine/exact.zig").on()) return false;
    // the last reply left the chat's K/V in VRAM (else a round makes it first, all of it)
    const a = @import("../engine/attn_dev.zig").idle orelse return false;
    if (a.st != st or !a.full()) return false;
    if (st.spans.items.len > 0 and st.spans.items[st.spans.items.len - 1].start >= st.pos) return false; // a picture in it
    // a restart point inside it: only a chunk saves one on the way
    if (st.pf_want) |w| {
        const at = w.next(w.ctx, st.pos);
        if (at > st.pos and at < st.pos + n) return false;
    }
    return true;
}

/// False: no room for it, nothing fed. The state is on the host after it too (endPrompt saves it),
/// its slot kept for the reply.
fn round(s: *Scheduler, t: *Ticket, st: *State, toks: []const u32, sink: ?Sink) !bool {
    const b = if (s.bd) |*x| x else return false;
    const m = s.model;
    const d = b.d;
    const n = toks.len;
    const W = st.streams.len;
    const t0 = ttft.now();
    b.reclaim(b.attachBytes(st));
    try b.attach(st);
    // every buffer before the round: nothing in it asks for VRAM
    const room = b.slotted(st) and b.longRows(m, st, n) >= n and b.vramReady(m, st, n) and
        if (d.pf.ensure(d, &m.cfg, n)) |_| true else |_| false;
    if (!room) {
        try b.detach(st);
        return false;
    }
    try b.longRound(m, st, toks, true);
    // the last row as a chunk leaves it (headLogits mixes it down); a drafter's rows
    const last = d.pf.streams + (n - 1) * W * 4;
    var rows: []f32 = &.{};
    if (sink) |x| if (!t.rd.?.opts.?.drafter.taps) {
        const r = &t.rd.?.long_rows;
        try r.resize(s.gpa, n * W);
        const skip = if (x.tail > 0) n -| x.tail else 0;
        try d.gpu.get(r.items[skip * W ..], d.pf.streams + skip * W * 4);
        rows = r.items;
    };
    if (rows.len > 0) @memcpy(st.streams, rows[(n - 1) * W ..]) else try d.gpu.get(st.streams, last);
    hyper.pre(&m.cfg, st, &m.mixer, st.x[0..m.cfg.hidden_size], null);
    try b.soloKeep(m, st, 0, toks, n);
    try b.landGdn(st);
    if (sink) |x| x.put(toks, rows);
    taken += 1;
    ttft.note(0, 0, 1, "one round");
    ttft.add(.chunks, t0);
    return true;
}
