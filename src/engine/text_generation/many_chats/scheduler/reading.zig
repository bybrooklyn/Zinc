//! The next piece of a prompt.
const std = @import("std");
const ttft = @import("../../../prompt_processing/ttft.zig");
pub const replay = @import("../replay.zig");
const scheduler = @import("../scheduler.zig");
pub const Ticket = scheduler.Ticket;
pub const Session = scheduler.Session;
const slice_ns = scheduler.slice_ns;
const Scheduler = scheduler.Scheduler;
pub const now = scheduler.now;
const Chunk = Scheduler.Chunk;
pub const chunkDone = Scheduler.chunkDone;
const chunkStop = Scheduler.chunkStop;
pub const firstImage = Scheduler.firstImage;

/// Prefill t's next slice: opts.chunk tokens beside decoding streams, else a few of
/// prefill's own chunks (pings and cancel checks after each).
pub fn prefillChunk(s: *Scheduler, t: *Ticket, alone: bool) void {
    const ss = s.sessionOf(t.slot);
    // (each time: a state forgotten since begin has no mark; one that is not said goes on in the chat it is in)
    if (t.chat != 0 or ss.history.items.len == 0) ss.st.chat = t.chat;
    if (t.replay.len > 0) return replay.chunk(s, t, alone);
    // streaming prefill: take whatever grew, under the ticket's lock
    var grow_done = false;
    if (t.grow_mode) {
        t.take();
        if (t.grow.items.len > 0) {
            t.owned.appendSlice(s.gpa, t.grow.items) catch |e| {
                t.lock.unlock();
                return s.fail(t, e);
            };
            t.grow.clearRetainingCapacity();
            t.prompt = t.owned.items;
        }
        grow_done = t.grow_done;
        t.lock.unlock();
    }
    // alone: 4096-token chunks fit; a draft's are small, so a real request cuts in soon
    const per = if (alone and !t.spec) 8 * @max(1, ss.st.prefill_chunk) else @max(1, s.opts.chunk, s.slice);
    var end = t.fed + @import("../../../prompt_processing/pf_cut.zig").next(t.prompt.len - t.fed, per);
    const fixed = s.marks.get(t) orelse [3]usize{ 0, 0, 0 };
    const cut = ss.nextCut(t.prompt, t.fed, fixed, firstImage(t));
    if (cut > t.fed and cut < end) end = cut;
    // (the marks short of `end`; one at it is shared below)
    var in: Session.Inside = .{ .ss = ss, .prompt = t.prompt, .img = firstImage(t), .fixed = fixed };
    ss.st.pf_want = in.want();
    defer ss.st.pf_want = null;
    const last = end == t.prompt.len and (!t.grow_mode or grow_done);
    if (s.bd) |*b| b.quiesce() catch |e| return s.fail(t, e);
    const pos0 = ss.st.pos;
    var hk: Chunk = .{ .s = s, .t = t };
    ss.st.chunk_hook = .{ .ctx = &hk, .f = chunkDone, .stop = chunkStop };
    defer ss.st.chunk_hook = null;
    const opts = t.rd.?.opts;
    var sink: ?@import("../../../prompt_processing/prefill.zig").Sink = null;
    if (opts) |o| if (o.drafter.accept) |f| {
        sink = .{ .ctx = o.drafter.ctx, .f = f, .tail = o.drafter.tail };
    };
    const saved = s.drafts.enter(t.slot);
    ss.st.pf_ahead = t.prompt.len - end;
    ss.st.pf_rest = t.prompt[end..];
    const t_pf = now(s.io);
    // an exact retry (fed == the whole prompt): the head over the restored state
    // samples the first token; no prefill runs and no chunk mark is left
    const fed: @TypeOf(s.model.prefillFed(&ss.st, t.prompt[t.fed..end], last, null, sink)) =
        if (t.exact and t.fed == t.prompt.len)
            s.model.headLogits(&ss.st, null)
        else
            s.model.prefillFed(&ss.st, t.prompt[t.fed..end], last, null, sink);
    const took = now(s.io) -% t_pf;
    if (alone) s.cache.cost.noteTps(end - t.fed, took) else if (s.opts.chunk_most > 0 and end - t.fed == per)
        s.slice = std.math.clamp(@as(usize, @intCast(@as(u128, per) * slice_ns / @max(1, took))), s.opts.chunk, s.opts.chunk_most);
    ss.st.pf_ahead = 0;
    ss.st.pf_rest = &.{};
    if (last) @import("../../../prompt_processing/prefill_dev.zig").endBufs(&ss.st); // (a last token stepped, not prefilled)
    s.drafts.leave(t.slot, saved);
    const out = fed catch |e| {
        if (e == error.ClientDisconnected) {
            t.fed += ss.st.pos - pos0; // every finished chunk left a consistent state
            return s.finish(t);
        }
        if ((e == error.GpuSyncFailed or e == error.GpuTransferFailed or e == error.GpuLaunchFailed or e == error.GpuGraphFailed or e == error.GpuEventFailed or e == error.GpuDead or e == error.GpuOom) and s.gpuRecover(t, &ss.st, e)) {
            // host path from here: the state was rewound to 0 (t.fed/t.start reset),
            // so re-feed the whole prompt prefix [0, end) on the CPU.
            const retry = s.model.prefillFed(&ss.st, t.prompt[0..end], last, null, sink);
            const out2 = retry catch |e2| return s.fail(t, e2);
            t.fed = end;
            if (s.markAt(t, end) != null) ss.share(t.prompt, .marked);
            t.take();
            t.pings += 1;
            t.lock.unlock();
            if (!last) return;
            if (t.spec) ss.share(t.prompt, .marked);
            ss.endPrompt(t.prompt, t.start) catch |e2| return s.fail(t, e2);
            t.ended = true;
            t.take();
            t.prompt_ns = @max(1, now(s.io) - t.t0);
            t.lock.unlock();
            if (t.budget == 0) return s.finish(t);
            const tok = s.verify(t, @constCast(out2.?), null) catch |e2| return s.fail(t, e2);
            ttft.report();
            if (!s.emitWatched(t, tok)) return;
            t.next = tok;
            return;
        }
        return s.fail(t, e);
    };
    t.fed = end;
    if (s.markAt(t, end)) |kind| ss.share(t.prompt, kind);
    t.take();
    t.pings += 1;
    t.lock.unlock();
    if (!last) return;
    if (t.spec) ss.share(t.prompt, .marked); // the cut point: a real send restores it from any slot
    const t_snap = ttft.now();
    ss.endPrompt(t.prompt, t.start) catch |e| return s.fail(t, e);
    ttft.add(.snapshot, t_snap);
    if (opts) |o| if (o.drafter.mark) |mk_| {
        const sv = s.drafts.enter(t.slot);
        defer s.drafts.leave(t.slot, sv);
        mk_(o.drafter.ctx);
    };
    t.ended = true;
    t.take();
    t.prompt_ns = @max(1, now(s.io) - t.t0);
    t.lock.unlock();
    if (t.budget == 0) return s.finish(t);
    // the first token, from the prompt's logits; it stays pending (decode.zig feeds it)
    const tok = s.verify(t, @constCast(out.?), null) catch |e| return s.fail(t, e); // st's own logits
    ttft.report();
    if (!s.emitWatched(t, tok)) return;
    t.next = tok;
    if (s.bd) |*b| {
        // Plan before allocating: when a new slot does not fit beside the margin,
        // shrink the cache first. attach() is always called (it creates the slot
        // record and decides slot-vs-host: no room, it stays host-resident and
        // decode runs it on the host path).
        b.reclaim(b.attachBytes(&ss.st));
        b.attach(&ss.st) catch {
            b.on_host += 1; // no slot could be made: the host path serves it
        };
    }
}
