//! Continuous batching: one thread owns the model and serves every slot's request at once.
//! Each tick either prefills one chunk of a new prompt or takes every decoding request one
//! round further (decode.zig: drafts verified per request, the rounds batched). Prefill
//! and decode share time evenly while both have work, so a long prompt does not stall the
//! streams. Prompts restore shared prefixes from the prefix cache, and leave them there at
//! the end of their system turns or where they part from another conversation.
const std = @import("std");
const builtin = @import("builtin");
const engine = @import("../../models/qwen4/model.zig");
const batch = @import("batch.zig");
const BatchDev = @import("batch_dev.zig").BatchDev;
const prefix_cache = @import("../../chats/prefix_cache.zig");
const PrefixCache = prefix_cache.Cache;
const caller = @import("../../tenant.zig");
const sampler = @import("../choosing_words/sampler.zig");
pub const repeat_guard = @import("../choosing_words/repeat_guard.zig");
const ttft = @import("../../prompt_processing/ttft.zig");
pub const Slots = @import("slots.zig").Slots;
const lane = @import("lane.zig");
pub const Snapshot = @import("../../chats/snapshot.zig").Snapshot;
const Saver = @import("../../chats/disk_saver.zig").Saver;
const decode = @import("decode.zig");
pub const replay = @import("replay.zig");
const Drafts = @import("drafts.zig").Drafts;
const kv_share = @import("kv_share.zig");
pub const Ticket = lane.Ticket;
pub const Session = engine.Session;
pub const shutdown = @import("../../../operating_systems/shutdown.zig");
const after_sleep = @import("after_sleep.zig");
const attn_dev = @import("../../attention/sparse/attn_dev.zig");
const saved_points = @import("scheduler/saved_points.zig");
pub const warming = @import("scheduler/warming.zig");
const admitting = @import("scheduler/admitting.zig");
const reading = @import("scheduler/reading.zig");
const pausing = @import("scheduler/pausing.zig");
const choosing = @import("scheduler/choosing.zig");
const growing = @import("scheduler/growing.zig");
const failing = @import("scheduler/failing.zig");

pub const Options = struct {
    chunk: usize = 256, // prefill tokens a tick
    /// Beside decoding streams a tick's slice may grow to this many tokens while it takes no
    /// longer than slice_ns (0: always chunk).
    chunk_most: usize = 0,
    prefix_budget: usize = 256 << 20,
    /// Prefill leaves a prefix-cache entry every this many tokens (null: the cache's 1024; 0: off).
    prefix_every: ?usize = null,
    /// The MTP head: each slot drafts with a copy of its own (settings.speculative's depth).
    mtp: ?*engine.Mtp = null,
    /// Or DSpine2 (settings.speculative is its options): a view a slot.
    dspine2: ?*engine.dspine2.DSpine2 = null,
    /// Conversations idle this long are saved (slots' conv store), checked when idle.
    conv_idle_ns: u64 = 5 * 60 * std.time.ns_per_s,
    /// A request waiting for the KV share (kv_share.zig) gives up after this (503/529):
    /// serve passes its --queue-timeout. Its client gets a keep-alive every mem_ping_ms.
    mem_wait_ms: u64 = 600_000,
    mem_ping_ms: u64 = 5_000,
};

/// How long a prompt's slice may hold up the streams that write.
pub const slice_ns = std.time.ns_per_s;

pub const ParkHook = struct { ctx: *anyopaque, f: *const fn (*anyopaque) void };

pub const Scheduler = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    model: *const engine.Model,
    slots: *Slots,
    opts: Options,
    slice: usize = 0, // the next slice beside decoding streams (0: opts.chunk)
    bd: ?BatchDev = null,
    watch: ?after_sleep.Watch = null, // with bd
    sc: batch.Scratch,
    cache: PrefixCache,
    queue: lane.Queue,
    lock: std.Io.Mutex = .init,
    incoming: std.ArrayList(*Ticket) = .empty,
    active: std.ArrayList(*Ticket) = .empty,
    marks: std.AutoHashMapUnmanaged(*Ticket, [3]usize) = .empty, // Session.marks
    drafts: Drafts,
    saver: Saver, // the disk cache's writes, off this thread (Session.disk)
    logits: []f32, // a batched round's [rows][vocab]
    rows: []f32, // and final streams
    seats: std.atomic.Value(usize) = .init(0),
    real_active: std.atomic.Value(u32) = .init(0), // non-spec, non-parked active tickets (/zinc/stats)
    quit: std.atomic.Value(bool) = .init(false),
    hold: std.atomic.Value(bool) = .init(false), // tests: no ticks while set
    park_hook: ?ParkHook = null, // tests: parkGrows pauses after slot_released is set, before it frees rd/slot
    work: std.atomic.Mutex = .unlocked, // held for each tick, or by `pause`
    pausers: std.atomic.Value(u32) = .init(0), // threads waiting in `pause`: the loop lets them in first
    swept: u64 = 0, // when idle conversations were last looked at
    busy_at: u64 = 0, // when a tick last did work
    speed: @import("../../../operating_systems/windows/qos.zig").Speed = .{},
    beat: std.atomic.Value(u64) = .init(0), // prefill chunks and decode rounds done (lane.Queue.beat)
    wake: std.atomic.Value(u32) = .init(0), // bumped by submit/stop: the idle loop sleeps on it
    thread: ?std.Thread = null,
    tid: std.atomic.Value(std.Thread.Id) = .init(0), // the loop's thread (tests)
    owed: i64 = 0, // decode time owed to the streams after prefill chunks (ns)
    // figures for /health
    steps: u64 = 0,
    tokens: u64 = 0,
    max_batch: usize = 0,
    drafted: u64 = 0,
    accepted: u64 = 0,
    trees: u64 = 0, // rounds with a second branch
    undrafted: u64 = 0, // rounds whose drafts had no room to be verified
    long_rounds: u64 = 0, // rounds of a long copied run (spec_copy)
    // read-ahead (drafts, docs/29): set by a real request's submit, ends the drafts running
    preempt: std.atomic.Value(bool) = .init(false),
    spec_runs: u64 = 0, // drafts that ran to the end
    spec_cut: u64 = 0, // drafts cut short (a real request, a newer draft, a leaving client)
    spec_tokens: u64 = 0, // tokens drafts prefilled
    spec_skipped: u64 = 0, // drafts refused (busy, no room, memory)
    // the KV share (kv_share.zig)
    ended: u64 = 0, // requests retired: one waiting for memory tries again when it moves
    mem_waits: u64 = 0, // requests that waited for memory
    mem_timeouts: u64 = 0, // and gave up
    mem_pauses: u64 = 0, // replies paused for a window younger requests held
    mem_cuts: u64 = 0, // replies cut beside requests in flight (for now: they may recover)
    mem_overruns: u64 = 0, // oldest-paused windows granted past the share (e-pause-2)
    commit_ok: u32 = 0, // device-round members that committed this tick / lost their state (decode.finish)
    commit_lost: u32 = 0,
    oom_streak: u8 = 0, // device rounds in a row that ran out of memory (replay.dies)
    replays: u64 = 0, // replies rebuilt from their history after a failed GPU round (replay.zig)
    reclaimed: u64 = 0, // idle conversations and prefix entries dropped for room
    kv_high: usize = 0, // the most KV page bytes seen after a tick (pages.live_bytes)
    // serve's system prompt prefix (warm): pending (under `lock`), then the last result
    warm_ids: ?[]u32 = null,
    warmed: Warmed = .{},

    pub fn create(gpa: std.mem.Allocator, io: std.Io, slots: *Slots, opts: Options) !*Scheduler {
        const m = slots.model;
        const n = slots.sessions.len;
        const s = try gpa.create(Scheduler);
        errdefer gpa.destroy(s);
        const set = slots.settings;
        const depth = @max(if (set.speculative) |o| o.max_draft else 0, set.lookup_depth);
        const per = n * (depth + 1); // rows of a round
        var sc = try batch.Scratch.init(gpa, m, per);
        errdefer sc.deinit();
        const logits = try gpa.alloc(f32, per * m.cfg.vocab_size);
        errdefer gpa.free(logits);
        const rows = try gpa.alloc(f32, per * m.cfg.hidden_size * m.cfg.hc_count);
        errdefer gpa.free(rows);
        var drafts = try Drafts.init(gpa, n, opts.mtp, set.speculative);
        errdefer drafts.deinit();
        drafts.block = opts.dspine2;
        if (opts.dspine2) |b| b.dev = slots.settings.dev; // (the slots' States do not name it)
        s.* = .{ .gpa = gpa, .io = io, .model = m, .slots = slots, .opts = opts, .sc = sc, .cache = .init(gpa, opts.prefix_budget), .drafts = drafts, .saver = .init(gpa, io), .logits = logits, .rows = rows, .queue = .{ .ctx = s, .submit = submit, .gpa = gpa, .io = io, .beat = &s.beat } };
        if (slots.settings.dev) |d| {
            s.bd = BatchDev.init(gpa, d, m);
            s.watch = .init();
        }
        s.cache.spill = slots.settings.conv; // evicted prefixes worth reading back go to disk
        s.cache.live_points = true; // begin trims
        s.cache.saver = &s.saver; // their writes run on the saver's helper, never here
        s.cache.chats = .{ .ctx = s, .held = heldWhole, .idle = worthIdle };
        s.saver.store = slots.settings.conv; // the helper's spill store
        slots.saver = &s.saver; // chats pushed out of their slot go the same way
        s.saver.on_spill = .{ .ctx = &s.cache.spill_cost, .f = struct {
            fn f(ctx: *anyopaque, bytes: u64, ns: u64) void {
                const c: *@import("../../chats/disk_saver.zig").CostSink = @ptrCast(@alignCast(ctx));
                c.note(bytes, ns);
            }
        }.f };
        if (opts.prefix_every) |ev| s.cache.every = ev;
        s.busy_at = now(io);
        return s;
    }

    pub fn destroy(s: *Scheduler) void {
        s.stop();
        s.slots.saver = null;
        if (s.warm_ids) |w| s.gpa.free(w);
        if (s.bd) |*b| b.deinit();
        if (s.watch) |*w| w.deinit();
        s.saver.deinit();
        s.cache.deinit();
        s.sc.deinit();
        s.gpa.free(s.logits);
        s.gpa.free(s.rows);
        s.drafts.deinit();
        s.incoming.deinit(s.gpa);
        s.active.deinit(s.gpa);
        s.marks.deinit(s.gpa);
        s.gpa.destroy(s);
    }

    pub fn start(s: *Scheduler) !void {
        s.thread = try std.Thread.spawn(.{}, loop, .{s});
    }

    pub fn stop(s: *Scheduler) void {
        if (s.thread) |t| {
            s.quit.store(true, .release);
            s.kick();
            t.join();
            s.thread = null;
        }
        s.saver.stop(); // queued spills drain, a save in flight ends, its thread joins
    }

    /// End the idle loop's sleep at once.
    pub fn kick(s: *Scheduler) void {
        _ = s.wake.fetchAdd(1, .release);
        s.io.futexWake(u32, &s.wake.raw, 1);
    }

    /// Sleep up to `us` unless `seen` (the wake count read before the last look for work) moved.
    pub fn idleSleep(s: *Scheduler, seen: u32, us: u64) void {
        s.io.futexWaitTimeout(u32, &s.wake.raw, seen, .{ .duration = .{ .raw = .fromMicroseconds(@intCast(us)), .clock = .awake } }) catch {};
    }

    /// For front sessions (Session.front).
    pub fn runner(s: *Scheduler) Session.Runner {
        return .{ .ctx = &s.queue, .f = lane.run };
    }

    /// A seat for one more request (as many as slots), or false.
    pub fn seat(s: *Scheduler) bool {
        var n = s.seats.load(.acquire);
        while (n < s.slots.sessions.len) {
            n = s.seats.cmpxchgWeak(n, n + 1, .acq_rel, .acquire) orelse return true;
        }
        return false;
    }

    pub fn unseat(s: *Scheduler) void {
        _ = s.seats.fetchSub(1, .acq_rel);
    }

    /// Wait out the current tick and hold off the next (unpause after): the pool, the GPU
    /// and the image cache are another thread's meanwhile (a connection's image encode).
    pub fn pause(s: *Scheduler) void {
        _ = s.pausers.fetchAdd(1, .acq_rel);
        while (!s.work.tryLock()) std.Io.sleep(s.io, .fromMicroseconds(200), .awake) catch {};
        _ = s.pausers.fetchSub(1, .acq_rel);
    }

    pub fn unpause(s: *Scheduler) void {
        s.work.unlock();
    }

    pub const Warmed = struct { tokens: usize = 0, how: ?Session.Warmed = null, ms: u64 = 0, err: ?anyerror = null };

    /// Requests handed over and not yet admitted.
    pub fn waiting(s: *Scheduler) usize {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        return s.incoming.items.len;
    }

    fn submit(ctx: *anyopaque, t: *Ticket) void {
        const s: *Scheduler = @ptrCast(@alignCast(ctx));
        t.tenant = caller.current; // (submit runs on the request's thread)
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        s.incoming.append(s.gpa, t) catch {
            t.err = error.OutOfMemory;
            t.done = true;
        };
        if (!t.spec) s.preempt.store(true, .release); // after the append: a draft's chunk sees it
        s.kick();
    }

    fn loop(s: *Scheduler) void {
        s.tid.store(std.Thread.getCurrentId(), .release);
        _ = @import("../../hardware/cpu/prio.zig").set(.decode); // (the step thread)
        var idle: u6 = 0;
        while (!s.quit.load(.acquire) or s.active.items.len > 0) {
            const seen = s.wake.load(.acquire); // before looking for work: a submit after it ends the sleep
            if (!s.hold.load(.acquire) and s.pausers.load(.acquire) == 0 and s.work.tryLock()) {
                if (s.active.items.len > 0 or s.waiting() > 0) s.speed.work(s.io);
                // nothing to run: serve's system prompt prefix, if one waits
                const did = s.tick() or (s.active.items.len == 0 and s.waiting() == 0 and !shutdown.requested() and s.runWarm());
                s.kv_high = @max(s.kv_high, @import("../../kv_cache/pages.zig").live_bytes.load(.monotonic));
                s.work.unlock();
                if (did) {
                    idle = 0;
                    s.busy_at = now(s.io);
                    continue;
                }
            }
            // (under `work`, as a tick: a chat that is deleted, or whose pictures are read, waits for the end of a save)
            if (s.active.items.len == 0 and !shutdown.requested() and now(s.io) -% s.swept > std.time.ns_per_s and s.pausers.load(.acquire) == 0 and s.work.tryLock()) {
                defer s.work.unlock();
                if (now(s.io) -% s.busy_at > std.time.ns_per_s) s.speed.rest();
                s.slots.saveIdle(s.opts.conv_idle_ns);
                s.swept = now(s.io);
                // fold in a finished spill's disk figure (noted on the helper)
                if (s.cache.spill_cost.take()) |f| s.cache.cost.noteDisk(f[0], f[1]);
                // idle release: the shared prefixes go to disk too, when there is room there
                if (s.cache.spill != null and s.cache.entries.items.len > 0 and s.swept -% s.busy_at > s.opts.conv_idle_ns) s.cache.releaseIdle();
            }
            // with no request at all only a submit matters, and that ends the sleep (kick)
            const longest: u64 = if (s.active.items.len == 0 and s.waiting() == 0) 100_000 else 5000;
            s.idleSleep(seen, @min(longest, @as(u64, 100) << idle));
            idle = @min(idle + 1, 10);
        }
        // stopped with requests still queued: their connections wait on `done`
        s.lock.lockUncancelable(s.io);
        var rest = s.incoming;
        s.incoming = .empty;
        s.lock.unlock(s.io);
        defer rest.deinit(s.gpa);
        for (rest.items) |t| s.done(t, error.ShuttingDown);
    }

    /// One unit of work; false when there was none.
    pub fn tick(s: *Scheduler) bool {
        // a stop (operating_systems/shutdown.zig): every request ends here, its state consistent
        if (shutdown.requested()) for (s.active.items) |t| t.cancel.store(true, .release);
        after_sleep.check(s);
        if (s.preempt.swap(false, .acq_rel)) s.cancelSpecs();
        s.parkGrows();
        s.unparkGrows();
        s.resumePaused();
        s.admit();
        if (s.realActive()) s.cancelSpecs(); // a real request got in during the draft's chunk
        var i: usize = 0;
        while (i < s.active.items.len) {
            const t = s.active.items[i];
            if (t.cancel.load(.acquire)) s.finish(t) else i += 1;
        }
        s.holdBackground();
        var pre: ?*Ticket = null;
        var decoding: usize = 0;
        var real: u32 = 0;
        for (s.active.items) |t| {
            if (t.parkedGrow()) continue; // slot released for the tool run
            if (t.yielded) continue;
            if (!t.spec) real += 1;
            if (t.replay.len > 0 or t.fed < t.prompt.len or (t.grow_mode and t.growPending()) or (t.exact and !t.ended)) {
                // an exact retry has fed == prompt.len but still needs its first
                // chunk (the head over the restored state) before it can decode
                if (pre == null) pre = t;
            } else if ((!t.grow_mode or t.ended) and !t.mem_paused) decoding += 1;
        }
        s.real_active.store(real, .monotonic);
        const t0 = now(s.io);
        if (pre != null and (decoding == 0 or s.owed <= 0)) {
            s.prefillChunk(pre.?, decoding == 0);
            s.refreshRealActive();
            if (decoding > 0) s.owed += @intCast(now(s.io) - t0);
            return true;
        }
        if (decoding == 0) return false;
        decode.tick(s);
        _ = s.beat.fetchAdd(1, .monotonic);
        s.refreshRealActive();
        s.owed = @max(0, s.owed - @as(i64, @intCast(now(s.io) - t0)));
        return true;
    }

    pub fn realActive(s: *Scheduler) bool {
        for (s.active.items) |t| if (!t.spec) return true;
        return false;
    }

    /// Background requests wait while another one is answered. They end where they would keep
    /// one from its slot or its memory: who asked asks again.
    fn holdBackground(s: *Scheduler) void {
        var front = false;
        var short = false;
        var any = false;
        for (s.active.items) |t| {
            if (t.background) any = true else if (!t.spec and !t.parkedGrow()) {
                front = true;
                short = short or t.mem_paused;
            }
        }
        if (!any) return;
        {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            for (s.incoming.items) |t| if (!t.background and !t.spec) {
                front = true;
                short = short or s.waitedLong(t);
            };
        }
        short = short or (front and s.slots.sessions.len < 2);
        const at = now(s.io);
        var i: usize = 0;
        while (i < s.active.items.len) {
            const t = s.active.items[i];
            if (t.background and short) {
                t.truncated = true;
                s.finish(t);
                continue;
            }
            i += 1;
            if (!t.background) continue;
            t.yielded = front;
            if (front) s.memPing(t, at);
        }
    }

    /// Publishes the non-spec, non-parked active count for /zinc/stats.
    fn refreshRealActive(s: *Scheduler) void {
        var n: u32 = 0;
        for (s.active.items) |t| if (!t.spec and !t.parkedGrow()) {
            n += 1;
        };
        s.real_active.store(n, .monotonic);
    }

    pub const Chunk = struct { s: *Scheduler, t: *Ticket };

    /// Waiting for memory past two seconds: later requests queue behind it (no starving).
    pub fn waitedLong(s: *Scheduler, t: *const Ticket) bool {
        return t.mem_since != 0 and now(s.io) -| t.mem_since > 2 * std.time.ns_per_s;
    }

    pub fn sessionOf(s: *Scheduler, slot: usize) *Session {
        return &s.slots.sessions[slot].?;
    }

    /// End t's request (normally or cancelled): its state stays consistent for the next turn.
    pub fn finish(s: *Scheduler, t: *Ticket) void {
        if (t.slot_released) { // parked: the slot is another request's now, never touch it
            s.retireReleased(t);
            return s.done(t, error.ClientDisconnected);
        }
        const ss = s.sessionOf(t.slot);
        if (s.bd) |*b| b.detach(&ss.st) catch {
            ss.forget();
        };
        t.kv4 = ss.in4();
        if (t.replay.len > 0) ss.forget(); // cut mid-replay: the state is not its history's
        // a prompt cut short keeps the chunks done, so a retry resumes; images not reached
        // go in again with it (as Session)
        if (!t.ended) {
            if (t.rollback) { // a streamed prefill the text did not extend: undo it whole
                if (t.stash) |sn| sn.restore(&ss.st) catch ss.forget();
                ss.history.shrinkRetainingCapacity(@min(t.start, ss.history.items.len));
                ss.img_hashes.shrinkRetainingCapacity(@min(t.stash_img_n, ss.img_hashes.items.len));
            } else {
                var n: usize = 0;
                while (n < ss.st.spans.items.len and ss.st.spans.items[n].start < ss.st.pos) n += 1;
                ss.st.truncateSpans(n);
                ss.img_hashes.shrinkRetainingCapacity(@min(n, ss.img_hashes.items.len));
                if (t.fed > t.start) ss.history.appendSlice(s.gpa, t.prompt[t.start..t.fed]) catch ss.forget();
            }
        }
        if (t.spec) {
            if (t.ended) s.spec_runs += 1 else s.spec_cut += 1;
            s.spec_tokens += t.fed - t.start;
        }
        // a stop ended it, not its client: nobody may take it for a finished reply
        const broke = t.cancel.load(.acquire) and shutdown.requested();
        s.retire(t);
        s.done(t, if (broke) error.ShuttingDown else null);
    }

    /// Whether t's reply came to its own end and asks for no tool: a chat asked once is over then. (Not
    /// one that was cut: at a thinking cap the same reply goes on in another ticket.)
    pub fn answered(t: *const Ticket, ss: *const Session) bool {
        if (!t.ended or t.truncated or t.cancel.load(.acquire) or ss.history.items.len < t.prompt.len) return false;
        const k = t.guard_skip orelse return true;
        return std.mem.indexOfScalar(u32, ss.history.items[t.prompt.len..], k.open) == null;
    }

    /// The last touch of t: its connection may free it once done is set. A refusal keeps
    /// kv_room's fit count for the client's message.
    pub fn done(_: *Scheduler, t: *Ticket, e: ?anyerror) void {
        t.take();
        t.err = e;
        if (e) |x| if (x == error.ContextTooLargeForMemory) {
            t.fit = engine.kv_room.last_fit;
        };
        t.done = true;
        t.lock.unlock();
    }

    /// Figures as JSON fields (no braces), for /health. Read without the scheduler's lock.
    pub fn report(s: *Scheduler, alloc: std.mem.Allocator) ![]u8 {
        const pc = try s.cache.json(alloc);
        defer alloc.free(pc);
        const w = s.lastWarm();
        const how = if (w.err) |e| @errorName(e) else if (w.how) |h| @tagName(h) else "none";
        return std.fmt.allocPrint(alloc, "\"read_ahead\":{{\"runs\":{d},\"cut\":{d},\"tokens\":{d},\"skipped\":{d}}},\"batch\":{{\"steps\":{d},\"tokens\":{d},\"max_streams\":{d},\"device_batches\":{d},\"streams_without_vram\":{d},\"drafted\":{d},\"accepted\":{d},\"two_branch_rounds\":{d},\"drafts_without_room\":{d},\"long_rounds\":{d},\"mirror_rows\":{d},\"cpu_attention_rows\":{d},\"gpu_replays\":{d}}},\"warm_prompt\":{{\"tokens\":{d},\"how\":\"{s}\",\"ms\":{d}}},\"kv_share\":{{\"waits\":{d},\"timeouts\":{d},\"paused\":{d},\"cut\":{d},\"overruns\":{d},\"freed\":{d}}},{s}", .{ s.spec_runs, s.spec_cut, s.spec_tokens, s.spec_skipped, s.steps, s.tokens, s.max_batch, if (s.bd) |b| b.steps else 0, if (s.bd) |b| b.on_host else 0, s.drafted, s.accepted, s.trees, s.undrafted, s.long_rounds, if (s.bd) |b| b.mirror_rows else 0, if (s.bd) |b| b.cpu_rows else 0, s.replays, w.tokens, how, w.ms, s.mem_waits, s.mem_timeouts, s.mem_pauses, s.mem_cuts, s.mem_overruns, s.reclaimed, pc });
    }

    // Which points of a chat are worth keeping, and where one is made (scheduler/saved_points.zig)
    const heldWhole = saved_points.heldWhole;
    pub const within = saved_points.within;
    const worthIdle = saved_points.worthIdle;
    pub const near = saved_points.near;
    pub const markAt = saved_points.markAt;
    pub const firstImage = saved_points.firstImage;

    // The start of every chat, read before anybody asks (scheduler/warming.zig)
    pub const warm = warming.warm;
    pub const lastWarm = warming.lastWarm;
    const runWarm = warming.runWarm;
    pub const putBack = warming.putBack;
    pub const setWarmed = warming.setWarmed;

    // A request gets its slot and its memory, or waits (scheduler/admitting.zig)
    pub const vramRoom = admitting.vramRoom;
    const trimMapped = admitting.trimMapped;
    pub const reclaim = admitting.reclaim;
    pub const cancelSpecs = admitting.cancelSpecs;
    pub const admitSpec = admitting.admitSpec;
    pub const admit = admitting.admit;
    pub const memWait = admitting.memWait;
    pub const memHold = admitting.memHold;
    pub const memPing = admitting.memPing;
    pub const chunkDone = admitting.chunkDone;
    pub const chunkStop = admitting.chunkStop;
    pub const claim = admitting.claim;
    pub const begin = admitting.begin;

    // The next piece of a prompt (scheduler/reading.zig)
    const prefillChunk = reading.prefillChunk;

    // Replies that pause when memory runs short, and go on (scheduler/pausing.zig)
    pub const recheck = pausing.recheck;
    const rShrinks = pausing.rShrinks;
    pub const makeRoomFor = pausing.makeRoomFor;
    pub const windowEnd = pausing.windowEnd;
    pub const setWindow = pausing.setWindow;
    pub const pauseFor = pausing.pauseFor;
    const resumePaused = pausing.resumePaused;
    pub const resumeOne = pausing.resumeOne;

    // The next word of a reply, chosen, checked and handed over (scheduler/choosing.zig)
    pub const emit = choosing.emit;
    pub const emitWatched = choosing.emitWatched;
    pub const guardFeed = choosing.guardFeed;
    pub const verify = choosing.verify;
    pub const verifyDrawn = choosing.verifyDrawn;
    pub const sound = choosing.sound;
    pub const choose = choosing.choose;
    pub const sample = choosing.sample;

    // Prompts that still grow while a tool runs, and their slots (scheduler/growing.zig)
    pub const releaseGrow = growing.releaseGrow;
    pub const reacquireGrow = growing.reacquireGrow;
    const parkGrows = growing.parkGrows;
    const unparkGrows = growing.unparkGrows;
    pub const beginParked = growing.beginParked;

    // What happens when the card or a request fails (scheduler/failing.zig)
    pub const fail = failing.fail;
    pub const gpuRecover = failing.gpuRecover;
    pub const retireDevices = failing.retireDevices;
    pub const retireReleased = failing.retireReleased;
    pub const retire = failing.retire;
};

pub fn now(io: std.Io) u64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
}

test {
    _ = @import("scheduler_test.zig");
    _ = @import("defer_sched_test.zig");
    _ = @import("once_sched_test.zig");
    _ = @import("../../../server/background_sched_test.zig");
    _ = @import("last_point_sched_test.zig");
    _ = @import("grow_points_test.zig");
    _ = @import("stop_sched_test.zig");
    _ = @import("guard_sched_test.zig");
    _ = @import("think_sched_test.zig");
    _ = @import("exact_test.zig");
    _ = after_sleep;
    _ = @import("disk_sched_test.zig");
    _ = @import("spill_sched_test.zig");
    _ = @import("../../../server/chat_history/draft_test.zig");
    _ = @import("vram_own_test.zig");
    _ = @import("../choosing_words/gen_limit_test.zig");
    _ = @import("kv_budget_sched_test.zig");
    _ = @import("kv_share.zig");
    _ = @import("replay_test.zig");
    _ = @import("idle_wake_test.zig");
    _ = @import("../../../operating_systems/windows/qos.zig");
}
