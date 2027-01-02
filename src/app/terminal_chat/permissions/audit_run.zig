//! /superverify: on until typed again. The plain pass (audit.zig) goes over the whole chat,
//! newest turn first; where the model pass is on, a thread asks about one turn at a time and the
//! server holds its question while the chat's own reply is written ("gaps"; "beside" only for a
//! strong lead). What is found is shown to be so on the chat's thread, then told to the model.
const std = @import("std");
const audit = @import("audit.zig");
const asks = @import("audit_ask.zig");
const proof = @import("audit_proof.zig");
const convo = @import("../convo.zig");
const Chat = @import("../repl.zig").Chat;
const Allocator = std.mem.Allocator;

const gpa = std.heap.page_allocator; // (kept by two threads, freed with the chat)
const rounds_most = 2;

const Job = struct { key: u64, body: []u8, beside: bool };
const Open = struct { p: proof.Proven, key: u64, tries: u8 = 0, gone: bool = false };

pub const State = struct {
    on: bool = false,
    model: bool = false, // superverify.model: off until its false alarms are counted
    quit: std.atomic.Value(bool) = .init(false),
    mu: std.Io.Mutex = .init,
    thread: ?std.Thread = null,
    running: bool = false, // the thread is at work
    jobs: std.ArrayList(Job) = .empty, // the next one first
    done: std.AutoHashMapUnmanaged(u64, void) = .empty, // turns checked, by what stands in them
    found: std.ArrayList(asks.Finding) = .empty, // by the model, not shown to be so yet
    open: std.ArrayList(Open) = .empty, // told to the chat's model
    arena: std.heap.ArenaAllocator = .init(gpa), // what `found` and `open` say
    port: u16 = 0,
    key: ?[]const u8 = null,
    io: std.Io = undefined,
    checked: usize = 0, // since the last line
    fixed: usize = 0,
    kept: usize = 0, // findings told since then
    leads: usize = 0,
    newest: audit.Kind = .unproven, // of the leads, and what it is about
    about: [120]u8 = undefined,
    about_n: usize = 0,
    held: bool = false, // the user stopped a repair: none starts by itself until their next message
    slot_said: bool = false,
    big_said: bool = false,
    /// While it works by itself: true ends a command it tries, the user is waiting.
    yields: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque) bool } = null,

    /// "Checking 4 of 9" while the thread is at work, else null.
    pub fn progress(s: *State, io: std.Io, buf: []u8) ?[]const u8 {
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        const left = s.jobs.items.len + @intFromBool(s.running);
        if (left == 0) return null;
        return std.fmt.bufPrint(buf, "Checking {d} of {d}", .{ s.checked + 1, s.checked + left }) catch null;
    }

    /// There is something to show or to say while no turn runs.
    pub fn ready(s: *State, io: std.Io) bool {
        if (!s.on or s.held) return false;
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        return s.found.items.len > 0 or (s.checked > 0 and !s.running and s.jobs.items.len == 0);
    }

    pub fn stop(s: *State) void {
        s.quit.store(true, .release);
        if (s.thread) |t| t.join();
        s.thread = null;
        s.quit.store(false, .release);
        for (s.jobs.items) |j| gpa.free(j.body);
        s.jobs.clearRetainingCapacity();
    }

    /// Off, and all of it forgotten.
    pub fn deinit(s: *State) void {
        s.stop();
        s.jobs.deinit(gpa);
        s.done.deinit(gpa);
        s.found.deinit(gpa);
        s.open.deinit(gpa);
        s.arena.deinit();
    }

    fn work(s: *State) void {
        while (!s.quit.load(.acquire)) {
            s.mu.lockUncancelable(s.io);
            const j = if (s.jobs.items.len > 0) s.jobs.orderedRemove(0) else {
                s.running = false;
                s.mu.unlock(s.io);
                return;
            };
            s.mu.unlock(s.io);
            defer gpa.free(j.body);
            var ar: std.heap.ArenaAllocator = .init(gpa);
            defer ar.deinit();
            const got = asks.ask(ar.allocator(), s.port, s.key, j.body, s, quits) catch null;
            s.mu.lockUncancelable(s.io);
            defer s.mu.unlock(s.io);
            const f = got orelse continue; // (no answer: it is asked again at the next feed)
            s.done.put(gpa, j.key, {}) catch {};
            s.checked += 1;
            for (f) |x| s.found.append(gpa, s.keep(x) catch continue) catch {};
        }
        s.mu.lockUncancelable(s.io);
        s.running = false;
        s.mu.unlock(s.io);
    }

    fn keep(s: *State, f: asks.Finding) !asks.Finding {
        const a = s.arena.allocator();
        var x = f;
        x.place = try a.dupe(u8, f.place);
        x.quote = try a.dupe(u8, f.quote);
        x.command = try a.dupe(u8, f.command);
        return x;
    }

    fn quits(ctx: *anyopaque) bool {
        const s: *State = @ptrCast(@alignCast(ctx));
        return s.quit.load(.acquire);
    }
};

/// Audits run on Zinc's own model only: another one costs money, and nobody picked it.
fn local(c: *Chat) bool {
    return c.eng == .remote and c.eng.remote.far() == null and c.eng.remote.port != 0;
}

/// The chat's thread, between two steps and after a turn (`over`): what is left to check.
pub fn feed(c: *Chat, over: bool) !void {
    const s = &c.audit;
    if (!s.on) return;
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const msgs = c.convo.msgs.items;
    const leads = try audit.leads(a, msgs);
    s.leads = leads.len;
    if (leads.len > 0) {
        s.newest = leads[0].kind;
        const one = try proof.line(a, leads[0].what);
        s.about_n = @min(one.len, s.about.len);
        while (s.about_n > 0 and s.about_n < one.len and one[s.about_n] & 0xc0 == 0x80) s.about_n -= 1;
        @memcpy(s.about[0..s.about_n], one[0..s.about_n]);
    }
    const pieces = try audit.pieces(a, msgs);
    if (!s.model or !local(c) or !c.eng.remote.background) {
        if (over) for (pieces) |p| {
            s.mu.lockUncancelable(c.io);
            defer s.mu.unlock(c.io);
            const k = audit.hash(msgs[p.from..p.to]);
            if (s.done.contains(k)) continue;
            try s.done.put(gpa, k, {});
            s.checked += 1;
        };
        return;
    }
    const r = c.eng.remote;
    if (r.slots == 1 and !s.slot_said) {
        s.slot_said = true;
        try c.note("Superverify needs 2 KV slots to ask the model.", .{});
    }
    s.io = c.io;
    s.port = c.eng.remote.port;
    s.key = c.eng.remote.key;
    s.mu.lockUncancelable(c.io);
    defer s.mu.unlock(c.io);
    for (s.jobs.items) |j| gpa.free(j.body);
    s.jobs.clearRetainingCapacity();
    for (pieces, 0..) |p, i| {
        const strong = for (leads) |l| {
            if (l.at >= p.from and l.at < p.to) break true;
        } else false;
        if (i == 0 and !over and !strong) continue; // the turn that goes on changes with each step
        const key = audit.hash(msgs[p.from..p.to]);
        if (s.done.contains(key)) continue;
        const q = try asks.question(a, msgs, p, leads);
        const beside = strong and i == 0 and !over;
        const body = try asks.request(a, q, c.conv_id, !beside);
        try s.jobs.insert(gpa, if (beside) 0 else s.jobs.items.len, .{ .key = key, .body = try gpa.dupe(u8, body), .beside = beside });
    }
    if (s.jobs.items.len == 0 or s.running) return;
    if (s.thread) |t| t.join(); // (it is done)
    s.running = true;
    s.thread = std.Thread.spawn(.{}, State.work, .{s}) catch null;
    s.running = s.thread != null;
}

fn keyOf(f: asks.Finding) u64 {
    var h = std.hash.Wyhash.init(9);
    for ([_][]const u8{ f.command, f.quote, if (f.command.len + f.quote.len == 0) f.place else "" }) |x| {
        h.update(x);
        h.update("\x00");
    }
    return h.final();
}

const Stop = struct {
    s: *State,
    sink: @import("../turn.zig").Sink,

    fn f(ctx: *anyopaque) bool {
        const x: *Stop = @ptrCast(@alignCast(ctx));
        return x.sink.stop(x.sink.ctx) or if (x.s.yields) |y| y.f(y.ctx) else false;
    }
};

/// Only in Auto: elsewhere nothing runs unasked. `new_only`: what failed before the chat is none.
fn run(c: *Chat, a: Allocator, stop: *Stop, cmd: []const u8, new_only: bool) !proof.Verdict {
    const k = c.coder orelse return .unsure;
    if (k.mode != .auto or k.planning) return .unsure;
    const cache = k.cache orelse return .unsure;
    const scratch = try std.fs.path.join(a, &.{ cache, "audit" });
    const v = try proof.check(a, c.io, .{ .root = k.project.root, .scratch = scratch, .command = cmd, .undo = if (new_only) &k.project.undo else null, .stop = Stop.f, .ctx = stop });
    if (v == .big and !c.audit.big_said) {
        c.audit.big_said = true;
        try c.note("Project too large to try commands: superverify only reads.", .{});
    }
    return v;
}

/// The chat's thread. Findings that are shown to be so go to the model: the serious ones at its
/// next step, the rest at the end of the turn (`over`). True: a message was added. `out`: no
/// turn runs, so the messages go there, to be sent as one that begins a turn.
pub fn deliver(c: *Chat, over: bool, out: ?*std.ArrayList(u8)) !bool {
    const s = &c.audit;
    if (!s.on) return false;
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var added = false;
    var stop: Stop = .{ .s = s, .sink = c.sink() };
    // what was told before: does its command pass now?
    if (over) for (s.open.items) |*o| {
        if (o.gone or o.p.f.command.len == 0) continue;
        switch (try run(c, a, &stop, o.p.f.command, false)) {
            .fails => |code| {
                o.p.code = code;
                if (o.tries < rounds_most) {
                    o.tries += 1;
                    try tell(c, a, o.p, out);
                    added = true;
                } else {
                    o.gone = true;
                    try c.note("Still failing after two tries: {s}", .{try proof.line(a, o.p.f.place)});
                }
            },
            .passes => {
                o.gone = true;
                s.fixed += 1;
            },
            else => {}, // nothing can be said: it stays open
        }
    };
    var i: usize = 0;
    var cut = false; // one was not tried to the end
    while (true) {
        s.mu.lockUncancelable(c.io);
        const f: ?asks.Finding = if (i < s.found.items.len) s.found.items[i] else null;
        const now = f != null and (over or f.?.serious);
        if (now) _ = s.found.orderedRemove(i);
        s.mu.unlock(c.io);
        const x = f orelse break;
        if (!now) {
            i += 1;
            continue;
        }
        const key = keyOf(x);
        const known = for (s.open.items) |o| {
            if (o.key == key) break true;
        } else false;
        if (known) continue;
        var p: proof.Proven = .{ .f = x };
        if (x.command.len > 0) {
            const v = try run(c, a, &stop, x.command, true);
            if (Stop.f(&stop)) { // not tried to the end: it waits
                s.mu.lockUncancelable(c.io);
                defer s.mu.unlock(c.io);
                try s.found.insert(gpa, i, x);
                cut = true;
                break;
            }
            p.code = if (v == .fails) v.fails else continue;
        } else if (!proof.quoted(c.convo.msgs.items, x.quote)) continue;
        try s.open.append(gpa, .{ .p = p, .key = key, .tries = 1 });
        s.kept += 1;
        try tell(c, a, p, out);
        added = true;
    }
    if (over and !added and !cut) try report(c);
    return added;
}

fn tell(c: *Chat, a: Allocator, p: proof.Proven, out: ?*std.ArrayList(u8)) !void {
    const text = try proof.note(a, p);
    if (out) |o| { // (each begins with the mark: none of it counts as the user's words)
        if (o.items.len > 0) try o.appendSlice(c.gpa, "\n\n");
        return o.appendSlice(c.gpa, text);
    }
    {
        const held = c.lockCrew();
        defer c.unlockCrew(held);
        try c.convo.add(.{ .role = .user, .aside = true, .content = try c.convo.arena.allocator().dupe(u8, text) });
    }
}

/// One quiet line for what was checked since the last one.
fn report(c: *Chat) !void {
    const s = &c.audit;
    s.mu.lockUncancelable(c.io);
    const left = s.jobs.items.len + @intFromBool(s.running);
    const n = s.checked;
    if (left == 0) s.checked = 0;
    s.mu.unlock(c.io);
    if (left > 0 or n == 0) return; // (the live line says how far it is)
    // without the model nothing is shown to be wrong: the user hears what to ask for
    if (!s.model and s.leads > 0) return switch (s.newest) {
        .failed => c.note("Checked {d}. Still failing: {s}. Ask for a fix.", .{ n, s.about[0..s.about_n] }),
        .unproven => c.note("Checked {d}. Changed and not run since. Ask for a run.", .{n}),
    };
    if (s.kept == 0) try c.note("Checked {d}: nothing found", .{n}) else try c.note("Checked {d}: {d} found, {d} fixed", .{ n, s.kept, s.fixed });
    s.kept = 0;
    s.fixed = 0;
}

/// "/superverify": on, or off again. "count [model]": audit_count.zig.
pub fn command(c: *Chat, arg: []const u8) !void {
    if (std.mem.startsWith(u8, arg, "count")) return @import("audit_count.zig").run(c, std.mem.endsWith(u8, arg, "model"));
    const s = &c.audit;
    if (s.on) {
        s.on = false;
        s.stop();
        s.done.clearRetainingCapacity();
        return c.note("Superverify off.", .{});
    }
    s.on = true;
    try c.note("Superverify on. /superverify again: off.", .{});
    try feed(c, true);
    _ = try deliver(c, true, null);
}
