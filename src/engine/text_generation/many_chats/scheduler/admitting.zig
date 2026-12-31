//! A request gets its slot and its memory, or waits.
const std = @import("std");
const builtin = @import("builtin");
const engine = @import("../../../models/qwen4/model.zig");
const ttft = @import("../../../prompt_processing/ttft.zig");
pub const Snapshot = @import("../../../chats/snapshot.zig").Snapshot;
pub const decode = @import("../decode.zig");
const caller = @import("../../../tenant.zig");
const kv_share = @import("../kv_share.zig");
const shutdown = @import("../../../../operating_systems/shutdown.zig");
const attn_dev = @import("../../../attention/sparse/attn_dev.zig");
const scheduler = @import("../scheduler.zig");
pub const Ticket = scheduler.Ticket;
pub const Session = scheduler.Session;
const Scheduler = scheduler.Scheduler;
pub const now = scheduler.now;
const Chunk = Scheduler.Chunk;

/// ZINC_KV_VRAM_ONLY: the reply tokens granted once ss's attention mirror, every layer
/// whole, holds the prompt and the reply in VRAM: `grant` as asked; cut (finish
/// "length") to what fits once the expert cache gave back what it could, while a
/// short reply (kv_room.replyFloor) still fits; else error.ContextTooLargeForVram,
/// attn_dev.last_vram_fit the tokens that fit. Never the CPU attention core instead.
pub fn vramRoom(s: *Scheduler, ss: *Session, prompt_len: usize, grant: usize) !usize {
    const b = if (s.bd) |*x| x else return grant; // no device trunk: nothing to mirror
    var layers: usize = 0;
    for (s.model.layers) |l| layers += @intFromBool(l.kind == .indexed_attention);
    const nv4 = ss.st.kv_codec == .nvfp4;
    const held = if (b.find(&ss.st)) |sl| (if (sl.ad) |a| a.bytes() else 0) else 0;
    const total = prompt_len +| grant;
    var short = attn_dev.vramShort(&s.model.cfg, layers, nv4, total, b.d.gpu.freeVram(), held);
    if (short > 0) if (@import("../../../hardware/hal.zig").oom_hook) |h| {
        _ = h(short); // the expert cache and idle mirrors give VRAM back
        short = attn_dev.vramShort(&s.model.cfg, layers, nv4, total, b.d.gpu.freeVram(), held);
    };
    if (short == 0) return grant;
    const fit = attn_dev.last_vram_fit orelse 0;
    const floor = @min(grant, engine.kv_room.replyFloor());
    if (fit >= prompt_len +| floor and grant > 0) return fit - prompt_len;
    return error.ContextTooLargeForVram;
}

/// Windows: drop the read-only file views (weights already in VRAM, the PLE table) from
/// the working set, so free RAM counts them; false elsewhere (nothing to take back).
pub fn trimMapped() bool {
    if (@import("builtin").os.tag != .windows) return false;
    @import("../../../../operating_systems/windows/win_mem.zig").trimViews();
    return true; // main's trimViews voids the count: re-check room after trimming
}

/// A request on `slot` refused for RAM: free what idle work holds before refusing it —
/// drafts end, the shared prefixes spill to disk (the pinned one stays), idle
/// conversations are saved and evicted. Free RAM counts all of it as used, so without
/// this a long conversation was refused while its own server's caches held the room.
/// True when anything was freed (the caller checks again).
pub fn reclaim(s: *Scheduler, slot: usize) bool {
    var specs: usize = 0;
    for (s.active.items) |x| specs += @intFromBool(x.spec);
    s.cancelSpecs();
    // With a --ram/--lite budget, room() is capped by the share less st.charge, which is 0 here: freeing
    // idle conversations or prefix entries cannot raise it, so keep them and let the request refuse
    // (review of #88, 1f21a93e: it evicted every idle conversation for a refusal it could not lift).
    if (engine.ram_budget.current != null) return specs > 0;
    const held = s.cache.held;
    const b = s.cache.budget;
    // entries only: evictFreeing drops sole-held ones (freeing their pages);
    // shrinkTo(0) also drops entries a live conversation shares pages with
    while (s.cache.evictFreeing()) {}
    s.cache.budget = b;
    // idle conversations in kv_share's order (saved ones first, then the rest),
    // never a slot a live ticket holds: evictIdle alone would take a prefilling
    // or waiting slot's session out from under its ticket, and a paused peer's
    // (the pause-and-resume design). One holder at a time, as settle does.
    var evicted: usize = 0;
    while (kv_share.reclaim(s, slot, std.math.maxInt(usize))) |_| evicted += 1;
    s.reclaimed += evicted;
    return specs > 0 or evicted > 0 or s.cache.held < held;
}

/// End every draft now (its state stays consistent, what it prefilled kept).
pub fn cancelSpecs(s: *Scheduler) void {
    var i: usize = 0;
    while (i < s.active.items.len) {
        if (s.active.items[i].spec) s.finish(s.active.items[i]) else i += 1;
    }
}

/// A draft's admission: only on an idle scheduler, on its conversation's slot or a free
/// one, with room (slots.pickSpec). The newest draft wins.
pub fn admitSpec(s: *Scheduler, t: *Ticket, list: []const *Ticket) void {
    s.cancelSpecs();
    if (t.cancel.load(.acquire)) return s.done(t, error.ClientDisconnected);
    var real = s.realActive();
    for (list) |x| real = real or !x.spec;
    caller.current = t.tenant;
    const slot = (if (real) error.Busy else s.slots.pickSpecImages(t.prompt, t.images)) catch |e| {
        s.spec_skipped += 1;
        return s.done(t, e);
    };
    s.begin(t, slot) catch |e| { // nothing forgotten: the state is what its history says
        s.slots.release(slot);
        s.spec_skipped += 1;
        s.done(t, e);
    };
}

pub fn admit(s: *Scheduler) void {
    s.lock.lockUncancelable(s.io);
    var list = s.incoming; // taken out: reuse may read the disk
    s.incoming = .empty;
    s.lock.unlock(s.io);
    defer list.deinit(s.gpa);
    var n: usize = 0; // those that wait stay at the front
    var behind = false; // one has waited for memory a while: the later ones queue behind it
    for (list.items) |t| {
        if (shutdown.requested()) {
            s.done(t, error.ShuttingDown);
            continue;
        }
        if (t.spec) {
            s.admitSpec(t, list.items);
            continue;
        }
        if (t.cancel.load(.acquire)) { // its client left, or a time cap ran out, while queued:
            s.done(t, null); // it ends as a cancelled one does (finish); a client that left has its own error
            continue;
        }
        if (t.mem_since != 0) switch (s.memHold(t)) {
            .keep => {
                behind = behind or s.waitedLong(t);
                list.items[n] = t;
                n += 1;
                continue;
            },
            .give_up => {
                s.mem_timeouts += 1;
                if (!builtin.is_test) std.debug.print("zn serve: a request waited {d} s for memory: 503 (529 to Anthropic clients), retry later\n", .{(now(s.io) -| t.mem_since) / std.time.ns_per_s});
                s.done(t, error.MemoryBusy);
                continue;
            },
            .retry => {},
        };
        if (behind and !t.grow_mode) { // held behind one waiting for memory: it waits too
            const at = now(s.io);
            if (t.mem_since == 0) { // keep-alives, and --queue-timeout bounds it
                t.mem_since = at;
                s.mem_waits += 1;
            }
            s.memPing(t, at);
            list.items[n] = t;
            n += 1;
            continue;
        }
        caller.current = t.tenant;
        const slot = s.slots.pickIndex(t.prompt, t.images) catch |e| {
            if (e == error.AllBusy) { // a seat frees one soon
                list.items[n] = t;
                n += 1;
            } else s.done(t, e);
            continue;
        };
        s.begin(t, slot) catch |e| {
            if (e == error.MemoryWait) { // fits alone, not beside the others: their end frees room
                s.memWait(t, slot);
                if (t.grow_mode) { // a streamed prefill does not wait: the turn prefills it later
                    s.done(t, error.StreamRefused);
                    continue;
                }
                behind = behind or s.waitedLong(t);
                list.items[n] = t;
                n += 1;
                continue;
            }
            s.sessionOf(slot).forget();
            s.slots.release(slot);
            s.done(t, e);
            continue;
        };
        if (t.mem_since != 0 and !builtin.is_test) std.debug.print("zn serve: the request that waited for memory starts after {d:.1} s\n", .{@as(f64, @floatFromInt(now(s.io) -| t.mem_since)) / std.time.ns_per_s});
    }
    if (n == 0) return;
    s.lock.lockUncancelable(s.io);
    defer s.lock.unlock(s.io);
    s.incoming.insertSlice(s.gpa, 0, list.items[0..n]) catch for (list.items[0..n]) |t| s.done(t, error.OutOfMemory);
}

/// begin found no room beside the others (kv_share.admit): the slot goes back with its
/// state (the reused prefix; the images reuse placed past it dropped) and t stays queued.
pub fn memWait(s: *Scheduler, t: *Ticket, slot: usize) void {
    const ss = s.sessionOf(slot);
    var k: usize = 0;
    while (k < ss.st.spans.items.len and ss.st.spans.items[k].start < ss.st.pos) k += 1;
    ss.st.truncateSpans(k);
    ss.img_hashes.shrinkRetainingCapacity(@min(k, ss.img_hashes.items.len));
    s.slots.release(slot);
    if (t.grow_mode) return; // refused, not queued
    const at = now(s.io);
    if (t.mem_since == 0) {
        t.mem_since = at;
        t.mem_ping = at;
        s.mem_waits += 1;
    }
    t.mem_epoch = s.ended;
    t.mem_tried = at;
}

/// A request waiting for memory: tried again once a request has ended since its last
/// try (or each second); its client gets keep-alives (pings), and past mem_wait_ms
/// it gives up.
pub fn memHold(s: *Scheduler, t: *Ticket) enum { keep, retry, give_up } {
    const at = now(s.io);
    if (at -| t.mem_since > s.opts.mem_wait_ms *| std.time.ns_per_ms) return .give_up;
    s.memPing(t, at);
    if (t.mem_epoch != s.ended or at -| t.mem_tried >= std.time.ns_per_s) return .retry;
    return .keep;
}

/// A keep-alive for t's client every mem_ping_ms while it waits or is paused for memory
/// (a client that left ends it: lane.run's hook fails and sets cancel).
pub fn memPing(s: *Scheduler, t: *Ticket, at: u64) void {
    if (at -| t.mem_ping < s.opts.mem_ping_ms *| std.time.ns_per_ms) return;
    t.mem_ping = at;
    t.take();
    t.pings += 1;
    t.lock.unlock();
}

/// After each prefill chunk: a keep-alive for the client, or stop if it left.
pub fn chunkDone(ctx: *anyopaque) anyerror!void {
    const c: *Chunk = @ptrCast(@alignCast(ctx));
    const t = c.t;
    _ = c.s.beat.fetchAdd(1, .monotonic);
    if (t.cancel.load(.acquire)) return error.ClientDisconnected;
    if (t.preempt) |p| if (p.load(.acquire)) return error.ClientDisconnected;
    t.take();
    t.pings += 1;
    t.lock.unlock();
}

/// Inside a chunk, on the processor (pf_stop.zig). (The tick that sees a shutdown waits for us.)
pub fn chunkStop(ctx: *anyopaque) anyerror!void {
    const c: *Chunk = @ptrCast(@alignCast(ctx));
    if (shutdown.requested()) c.t.cancel.store(true, .release);
    if (c.t.cancel.load(.acquire)) return error.ClientDisconnected;
    if (c.t.preempt) |p| if (p.load(.acquire)) return error.ClientDisconnected;
}

pub fn claim(s: *Scheduler, t: *const Ticket) void {
    s.cache.tenant = t.tenant;
    defer s.cache.tenant = 0;
    s.cache.claim(t.prompt, t.chat);
}

pub fn begin(s: *Scheduler, t: *Ticket, slot: usize) !void {
    const ss = s.sessionOf(slot);
    // asked once, in a slot of its own (one that goes on in another chat's slot is that chat's)
    if (!t.once) ss.aside = .no else if (ss.aside != .no or (ss.history.items.len == 0 and ss.snap == null)) ss.aside = .going;
    if (ss.disk) |*d| d.saver = &s.saver;
    ss.st.dev = null; // decode steps go through batch_dev
    @import("../../../prompt_processing/prefill_dev.zig").endBufs(&ss.st); // another prompt's, between its slices: room for this one
    ss.prefixes = &s.cache;
    ss.images = t.images;
    defer ss.images = &.{};
    caller.current = t.tenant;
    defer caller.current = 0;
    ttft.ensure();
    const t_look = ttft.now();
    const part = s.near(t.prompt); // before reuse replaces this slot's state
    const r = try ss.reuse(t.prompt);
    ttft.add(.lookup, t_look);
    s.claim(t);
    s.cache.trim(); // the slot may have held another chat
    ttft.note(t.prompt.len - r.start, r.start, 0, "");
    var grant = @min(t.max_tokens, ss.max_context - t.prompt.len);
    if (t.spec) { // no switch to NVFP4, no refusal that forgets: a draft that does not fit is skipped
        // a draft BF16 cannot hold may start NVFP4 on an empty state (nothing to re-encode)
        const total = @min(ss.max_context, t.prompt.len);
        ss.st.charge = kv_share.charge(s, slot, t); // nor room others hold: a draft frees nothing
        defer ss.st.charge = 0;
        const dec = engine.kv_room.check(s.model, &ss.st, total) catch return error.NoRoom;
        if (dec != .keep and !ss.startNvfp4()) return error.NoRoom;
        t.preempt = &s.preempt;
        if (r.kept and r.start > 0 and r.start == ss.st.pos) ss.share(t.prompt, .marked); // the end of the history: the way back
    } else {
        grant = ss.room(t.prompt.len, t.max_tokens) catch |e| blk: {
            if (e != error.ContextTooLargeForMemory) return e;
            // first what the OS can take back without losing anything: mapped weights
            if (trimMapped()) {
                if (ss.room(t.prompt.len, t.max_tokens)) |g| break :blk g else |e2| if (e2 != error.ContextTooLargeForMemory) return e2;
            }
            if (!s.reclaim(slot)) return e;
            break :blk try ss.room(t.prompt.len, t.max_tokens); // with what the idle ones held
        };
        if (attn_dev.vram_only) grant = s.vramRoom(ss, t.prompt.len, grant) catch |e| return e;
        if (kv_share.admit(s, t, slot, grant) == .wait) return error.MemoryWait;
        // where this message starts: a client leaves a stopped reply out of its next prompt, which then parts from the
        // state behind the message, and without a point here most of a long chat is read again
        if (r.kept and r.start > 0 and r.start == ss.st.pos) ss.share(t.prompt, .periodic);
    }
    const opts = s.drafts.options(slot, ss);
    const stream_fed = if (opts) |o| o.drafter.accept != null and !o.drafter.taps else false;
    t.rd = try decode.Round.init(s.gpa, s.model, opts, stream_fed);
    errdefer {
        t.rd.?.deinit(s.gpa);
        t.rd = null;
    }
    if (opts) |o| { // the drafters see the reused prefix
        const saved = s.drafts.enter(slot);
        defer s.drafts.leave(slot, saved);
        if (o.drafter.prompt) |p| p(o.drafter.ctx, t.prompt[0..r.start], r.kept);
        if (o.alt) |a| if (a.prompt) |p| p(a.ctx, t.prompt[0..r.start], r.kept);
    }
    t.slot = slot;
    t.start = r.start;
    t.fed = r.start;
    t.exact = r.hit;
    t.reused = r.start;
    t.restored = ss.restored_tokens;
    t.src = ss.reuse_src;
    t.restore_ns = ss.restore_ns;
    t.budget = grant;
    t.grant = grant;
    if (t.think) |*k| k.granted(grant);
    t.mem_alone = grant;
    t.checked = 1; // recheck at the first token: the prompt's KV is in the slots then
    t.t0 = now(s.io);
    if (t.grow_mode) { // streaming prefill: own the prompt, stash the reused end state
        try t.owned.appendSlice(s.gpa, t.prompt);
        errdefer t.owned.deinit(s.gpa);
        t.prompt = t.owned.items;
        const sn = try s.gpa.create(Snapshot);
        var inited = false;
        errdefer {
            if (inited) sn.deinit();
            s.gpa.destroy(sn);
        }
        sn.* = try Snapshot.init(s.gpa, &ss.st);
        inited = true;
        try sn.save(&ss.st);
        t.stash = sn;
        t.stash_img_n = @min(ss.img_hashes.items.len, sn.spans_len);
    }
    try s.active.append(s.gpa, t);
    const mk = ss.marks(t.prompt, t.fed, part);
    if (mk[2] > 0) s.marks.put(s.gpa, t, mk) catch {};
    t.admitted.store(true, .release);
}
