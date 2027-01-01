//! Tool calls, asked about and run.
const std = @import("std");
const tool_call = @import("../../server/api/formats/tool_call.zig");
const tool = @import("../tool.zig");
const hosts = @import("../permissions/hosts.zig");
const url_out = @import("../permissions/url_out.zig");
const approvals = @import("../permissions/approvals.zig");
const link_gate = @import("../web/link_gate.zig");
const live_call = @import("../../server/live_call.zig");
const loop = @import("../loop.zig");
const streamed_calls = @import("streamed_calls.zig");
const check_calls = @import("check_calls.zig");
const written = @import("written.zig");
pub const Value = loop.Value;
const Event = loop.Event;
pub const Sink = loop.Sink;
pub const Env = loop.Env;
pub const Step = loop.Step;
pub const Outcome = loop.Outcome;
const run = loop.run;
pub const Streamer = streamed_calls.Streamer;
pub const freeStreamers = streamed_calls.freeStreamers;
const StreamCtx = streamed_calls.StreamCtx;
const Seg = loop.Seg;
const schemaProblem = check_calls.schemaProblem;
const schemaStep = check_calls.schemaStep;
pub const availableNames = check_calls.availableNames;
const nowMs = loop.nowMs;
pub const Called = loop.Called;
pub const Cut = written.Cut;
pub const hook_wait_ms = loop.hook_wait_ms;

/// Serialises a sink (and its JSON payloads) for parallel rounds: workers only emit
/// progress lines, the main thread everything else. The lock is atomic, not Io, so
/// a worker never needs an Io to hold it. One shared guard (the lock) plus a
/// per-call Prog (the call id a progress line belongs to).
const SinkGuard = struct {
    mu: std.atomic.Mutex = .unlocked,
    sink: Sink,

    fn lock(g: *SinkGuard) void {
        while (!g.mu.tryLock()) std.atomic.spinLoopHint();
    }
    pub fn send(g: *SinkGuard, ev: Event) anyerror!void {
        g.lock();
        defer g.mu.unlock();
        try g.sink.send(ev);
    }
};

const Prog = struct {
    g: *SinkGuard,
    id: []const u8,

    fn progress(ctx: *anyopaque, line: []const u8) void {
        const p: *Prog = @ptrCast(@alignCast(ctx));
        p.g.lock();
        defer p.g.mu.unlock();
        p.g.sink.send(.{ .zinc_progress = .{ .id = p.id, .line = line } }) catch {};
    }
};

/// `show` choose asked through the approvals channel: the show_ask event goes out, the
/// person's answer (their choice's label, as words) comes back on /zinc/tools/approve.
/// Only a client that can be asked (sink.can_ask) gets one; otherwise null, at once.
const AskState = struct {
    g: *SinkGuard,
    conversation: []const u8,
    timeout_ms: u64,
};

fn askChoice(ctx: *anyopaque, arena: std.mem.Allocator, id: []const u8, event: []const u8) anyerror!?[]const u8 {
    const s: *AskState = @ptrCast(@alignCast(ctx));
    const sink = s.g.sink;
    if (!sink.can_ask or id.len == 0) return null;
    const pend = try approvals.register(id, s.conversation, "show");
    sink.send(.{ .zinc = event }) catch |e| {
        approvals.drop(id, pend);
        return e;
    };
    var note: []const u8 = "";
    const d = try approvals.waitNote(pend, id, s.timeout_ms, .{ .ctx = sink.ctx, .tick = sink.tick, .cancel = sink.answer_now, .stop = sink.stopped }, arena, &note);
    return if (d == .allow or d == .always) note else null;
}

/// One call's execution, off the main thread: its own arena (today's calls may write
/// concurrently; the turn arena is only touched on the main thread when merging), the
/// tool pointer, and what came back.
const Exec = struct {
    arena: std.heap.ArenaAllocator,
    freed: bool = false,
    t: *const tool.Tool,
    res: tool.Result = .{ .ok = false, .text = "" },
    errname: ?[]const u8 = null,
    ms: u64 = 0,
    id: []const u8 = "",
    args: Value = .{ .object = .empty },
    obj: std.json.ObjectMap = .empty,
    /// Normalized web_search query (phase 1, turn arena); dup_of: earlier call in this round.
    search_norm: ?[]const u8 = null,
    dup_of: ?usize = null,
    output: ?[]const u8 = null,
    prog: Prog = undefined,
    asker: AskState = undefined,
    // the call's own numbering snapshot: read-only turn searches, local table filled by the call
    ctx: tool.Ctx = undefined,

    /// Free the arena once (the round's exits all go through here, a failed send included).
    fn release(e: *Exec) void {
        if (e.freed) return;
        e.freed = true;
        e.arena.deinit();
    }

    fn run(e: *Exec) void {
        const t0 = nowMs();
        e.res = e.t.call(e.t, &e.ctx, e.ctxObj()) catch |err| blk: {
            e.errname = @errorName(err);
            break :blk .{ .ok = false, .text = "", .summary = e.errname.? };
        };
        e.ms = nowMs() - t0;
    }
    fn ctxObj(e: *Exec) std.json.ObjectMap {
        return e.obj;
    }
};

fn hostOf(url: []const u8) []const u8 {
    const after = if (std.mem.indexOf(u8, url, "://")) |i| url[i + 3 ..] else url;
    return after[0 .. std.mem.indexOfAny(u8, after, "/:?#") orelse after.len];
}

/// Why the gate asks: `text` is what the model reads on a no, `reason` what a page shows.
/// `closed`: nobody is asked, it does not run.
const Gate = struct { text: []u8, reason: []const u8, closed: bool = false };

/// The injection gate (owner: ENFORCE): a fetch_url that hosts.zig wants asked about, a search
/// with a key in it, and once the turn read untrusted content any mcp__* call and any call to
/// Zinc's mutating tools (run_code, write_file, edit_file), need approval in every mode
/// (auto/manual alike). "always" never covers an MCP call, and one prompt covers one; a yes to a page holds
/// for its host in this conversation. Returns the refusal reason when gated; else `obj` has the
/// address as the page wrote it that gave it.
fn gateReason(a: std.mem.Allocator, o: *Outcome, env: Env, conversation: []const u8, name: []const u8, obj: *std.json.ObjectMap) !?Gate {
    const decides = env.decides and env.mode != .manual;
    if (std.mem.eql(u8, name, "fetch_url")) {
        const url = tool.str(obj.*, "url") orelse "";
        if (o.urlAllowed(url)) return null;
        const look: hosts.Look = .{ .chat = try o.chat(conversation), .foreign = o.foreign and !o.pages_free, .said = o.said };
        if (decides) switch (try link_gate.decide(a, url, look, conversation, env.judge)) {
            .no => |n| return .{ .text = try a.dupe(u8, n.text()), .reason = @tagName(n), .closed = true },
            .open => |u| {
                if (u.judged) try o.judged.append(a, try a.dupe(u8, u.url));
                if (std.mem.eql(u8, u.url, url)) return null;
                obj.* = try obj.clone(a); // the call itself stays as the model wrote it
                try obj.put(a, "url", .{ .string = u.url });
                return null;
            },
        };
        const why = switch (try hosts.weigh(a, url, look)) {
            .ask => |why| why,
            .open => |u| {
                if (std.mem.eql(u8, u, url)) return null;
                obj.* = try obj.clone(a); // the call itself stays as the model wrote it
                try obj.put(a, "url", .{ .string = u });
                return null;
            },
        };
        const host = hostOf(url);
        const text = try std.fmt.allocPrint(a, "blocked: {s}; fetch_url to {s} needs approval", .{ why.text(), if (host.len > 0) host else url });
        return .{ .text = text, .reason = if (why == .secret) "holds_key" else "untrusted_text" };
    }
    if (std.mem.eql(u8, name, "web_search")) {
        if (!url_out.wordsCarry(tool.str(obj.*, "query") orelse "", o.said)) return null;
        if (decides) return .{ .text = try a.dupe(u8, "not sent: the search looks like it holds a key. Search without it."), .reason = "holds_key", .closed = true };
        return .{ .text = try a.dupe(u8, "blocked: the search looks like it holds a key; web_search needs approval"), .reason = "holds_key" };
    }
    if (!o.tainted) return null;
    // MCP is another program's hands; Zinc's own mutating tools plant files just as
    // surely (run_code writes the workspace, write_file/edit_file overwrite it), so
    // under taint they ask too. Read-only tools (read_file, search_files) do not.
    if (std.mem.startsWith(u8, name, "mcp__") or mutating(name)) return .{ .text = try std.fmt.allocPrint(a, "blocked: this turn read untrusted content; {s} needs approval", .{name}), .reason = "untrusted_text" };
    return null;
}

/// Zinc's built-in tools that change the conversation workspace.
fn mutating(name: []const u8) bool {
    for ([_][]const u8{ "run_code", "write_file", "edit_file" }) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

/// What the client's hooks see: not the server's own tools for a sandbox or a look at the list.
fn hooked(name: []const u8) bool {
    return std.mem.eql(u8, name, "web_search") or std.mem.eql(u8, name, "fetch_url") or std.mem.startsWith(u8, name, "mcp__");
}

/// Ask the client's hooks (`tool_hook` out, the answer on /zinc/tools/approve). Before a call
/// (`done` null): why it must not run, or null. After one: what to put under its result. A call
/// whose hooks cannot be asked, or give no answer in time, does not run.
fn askHook(env: Env, o: *Outcome, sink: Sink, conversation: []const u8, id: []const u8, name: []const u8, args: Value, done: ?struct { ok: bool, text: []const u8 }) !?[]const u8 {
    const a = o.arena.allocator();
    const unasked = "a hook of the user's could not be asked.";
    if (!sink.can_ask) return if (done == null) "Not run: " ++ unasked else null;
    var idb: [approvals.id_len]u8 = undefined;
    const ask = try a.dupe(u8, approvals.nextId(&idb));
    const ev = try std.json.Stringify.valueAlloc(a, .{ .type = "tool_hook", .id = ask, .call = id, .name = name, .args = args, .stage = if (done == null) "before" else "after", .ok = if (done) |d| d.ok else true, .text = if (done) |d| try @import("../../app/terminal_chat/screen/text.zig").utf8Clean(a, d.text) else "", .conversation = conversation }, .{});
    const pend = try approvals.register(ask, conversation, name);
    sink.send(.{ .zinc = ev }) catch |e| {
        approvals.drop(ask, pend);
        return e;
    };
    var note: []const u8 = "";
    const d = try approvals.waitNote(pend, ask, env.hooks.wait_ms, .{ .ctx = sink.ctx, .tick = sink.tick, .cancel = sink.answer_now, .stop = sink.stopped }, a, &note);
    if (done != null) return if (note.len > 0) note else null;
    if (d != .deny) return null;
    if (note.len > 0) return note;
    return if (cutNow(sink) != null) null else "Not run: " ++ unasked; // (cut: the caller cancels)
}

/// The turn was stopped, or told to answer now: a wait that ended for that is no yes.
fn cutNow(sink: Sink) ?Cut {
    if (sink.isStopped()) return .stop;
    return if (sink.answer_now != null and sink.answer_now.?.load(.acquire)) .answer_now else null;
}

/// A call that a hook of the client's stopped.
fn hookStop(o: *const Outcome, sink: Sink, a: std.mem.Allocator, id: []const u8, name: []const u8, args: Value, why: []const u8) !Called {
    const step: Step = .{ .after = o.after, .id = id, .name = name, .args = args, .ok = false, .summary = "Stopped by a hook", .ms = 0, .preview = try tool.clip(a, why, 300), .text = why };
    try sendEnd(a, sink, step);
    return .{ .step = step, .text = why };
}

/// What Zinc itself decided not to do: the model reads why, nobody is asked.
fn closedStep(o: *const Outcome, sink: Sink, a: std.mem.Allocator, id: []const u8, name: []const u8, args: Value, obj: std.json.ObjectMap, gate: Gate) !Called {
    const summary = if (std.mem.eql(u8, name, "fetch_url")) "Not opened" else "Not sent";
    const step: Step = .{ .after = o.after, .id = id, .name = name, .args = args, .ok = false, .summary = summary, .ms = 0, .preview = "", .reason = gate.reason, .text = gate.text, .description = tool.str(obj, "description") orelse "" };
    try sendEnd(a, sink, step);
    return .{ .step = step, .text = gate.text };
}

/// How far the widest yes to this question goes, as the code below holds it: a gated page
/// opens its site for the chat, any other gated call runs once, and in manual mode "always"
/// covers the tool for the chat (a plain "allow" is once).
fn yesCovers(gated: bool, name: []const u8) []const u8 {
    if (!gated) return "tool_in_chat";
    return if (std.mem.eql(u8, name, "fetch_url")) "site_in_chat" else "once";
}

/// The approval round trip (`tool_approval` out, wait, deny/always back), shared by
/// the manual ask and the injection gate. `gated_reason` (non-null: gate) or null
/// (manual): decides the no-ask refusal text and whether "always" is remembered.
/// Returns .allow to run, or the finished blocked/denied call (step returned).
fn askApproval(o: *Outcome, env: Env, conversation: []const u8, sink: Sink, id: []const u8, name: []const u8, args: Value, obj: std.json.ObjectMap, gate: ?Gate) !union(enum) { allow, blocked: Step } {
    const a = o.arena.allocator();
    const gated_reason: ?[]u8 = if (gate) |g| g.text else null;
    var step: Step = .{ .after = o.after, .id = id, .name = name, .args = args, .ok = false, .summary = "", .ms = 0, .preview = "", .description = tool.str(obj, "description") orelse "" };
    if (!sink.can_ask) {
        if (gated_reason) |r| {
            step.summary = "Blocked (tainted turn)";
            step.text = r;
        } else {
            step.summary = "Needs approval (stream the request to approve)";
            step.text = "This call needs the user's approval, which this client cannot give.";
        }
        try sendEnd(a, sink, step);
        return .{ .blocked = step };
    }
    const ev = try std.json.Stringify.valueAlloc(a, .{ .type = "tool_approval", .id = id, .after = o.after, .name = name, .args = args, .description = step.description, .conversation = conversation, .reason = if (gate) |g| g.reason else "manual_mode", .scope = yesCovers(gate != null, name) }, .{});
    // registered before it is announced: a decision sent the instant it arrives finds it
    const pend = try approvals.register(id, conversation, name);
    sink.send(.{ .zinc = ev }) catch |e| {
        approvals.drop(id, pend);
        return e;
    };
    const d = try approvals.waitOn(pend, id, env.approval_timeout_ms, .{ .ctx = sink.ctx, .tick = sink.tick, .cancel = sink.answer_now, .stop = sink.stopped });
    if (d == .deny) {
        const why: ?Cut = if (sink.isStopped()) .stop else if (sink.answer_now != null and sink.answer_now.?.load(.acquire)) .answer_now else null;
        step.summary = if (why) |w| w.summary() else if (gated_reason != null) "Blocked (tainted turn)" else "Denied";
        try sendEnd(a, sink, step);
        step.text = if (why) |w| w.text() else if (gated_reason) |r| r else "The user denied this tool call.";
        return .{ .blocked = step };
    }
    if (d == .always and gated_reason == null) try approvals.allowAlways(conversation, name);
    if (gated_reason != null and std.mem.eql(u8, name, "fetch_url")) hosts.note(try o.chat(conversation), tool.str(obj, "url") orelse "", .allowed);
    return .allow;
}

/// Run one step's calls. Serial (today's path) unless env.parallel and more than one call:
/// approvals are still asked one by one on this thread, in call order; the approved calls
/// then run together, at most parallel_max at a time, except the serial ones (run_code,
/// MCP tools that do not say they only read) which run alone in order. Results are merged into the turn in call order, so
/// source numbers and the model-facing text are exactly as if run one by one.
pub fn runRound(o: *Outcome, env: Env, conversation: []const u8, calls: []const tool_call.Parsed, sink: Sink, cut_in: ?Cut) ![]Called {
    const a = o.arena.allocator();
    var cut = cut_in;
    // Fast path: serial, exactly as before (also /v1, which never sets parallel).
    if (!env.parallel or calls.len <= 1) {
        const out = try a.alloc(Called, calls.len);
        for (calls, out) |p, *c| {
            if (cut == null and sink.isStopped()) cut = .stop;
            c.* = try callOneFlag(o, env, conversation, p.name, p.arguments, shownId(p), true, sink, cut, null);
        }
        return out;
    }
    // Phase 1 (this thread): ids, args, approvals one by one, tool_start each.
    const exs = try a.alloc(Exec, calls.len);
    for (exs) |*e| e.* = .{ .arena = .init(o.arena.child_allocator), .t = undefined }; // defined before any path reads it
    defer for (exs) |*e| e.release(); // an early return (a dropped client) must not leak the arenas
    const skip = try a.alloc(?Called, calls.len);
    @memset(skip, null);
    const approved = try a.alloc(bool, calls.len);
    @memset(approved, false);
    const guard: *SinkGuard = try a.create(SinkGuard);
    guard.* = .{ .sink = sink };
    for (calls, exs, skip, approved, 0..) |p, *e, *sk, *ap, i| {
        if (cut == null and sink.isStopped()) cut = .stop;
        if (cut) |why| {
            sk.* = try cancelledStep(o, sink, shownId(p), p.name, p.arguments, why);
            continue;
        }
        const t = env.reg.find(p.name) orelse return error.NoSuchTool;
        const args0: Value = std.json.parseFromSliceLeaky(Value, a, p.arguments, .{}) catch .{ .object = .empty };
        if (env.harness) if (try schemaProblem(a, env, p.name, args0)) |problem| {
            const names = try availableNames(a, env, null);
            sk.* = try schemaStep(o, sink, shownId(p), p.name, p.arguments, problem, names);
            continue;
        };
        var idb: [approvals.id_len]u8 = undefined;
        const id = shownId(p) orelse try a.dupe(u8, approvals.nextId(&idb));
        const args: Value = args0;
        const obj = if (args == .object) args.object else std.json.ObjectMap.empty;
        e.t = t;
        e.obj = obj; // (the gate can change it)
        if (env.hooks.before and hooked(t.name)) {
            if (try askHook(env, o, sink, conversation, id, t.name, args, null)) |why| {
                sk.* = try hookStop(o, sink, a, id, t.name, args, why);
                continue;
            }
            if (cutNow(sink)) |why| {
                sk.* = try cancelledStep(o, sink, id, p.name, p.arguments, why);
                continue;
            }
        }
        // Same round, same search twice: the later call is answered from the earlier one's
        // merged results (phase 3), never run twice. Near-duplicates count (cites.normQuery).
        if (std.mem.eql(u8, t.name, "web_search")) {
            if (tool.str(obj, "query")) |q| {
                var b: [512]u8 = undefined;
                const nq = tool.normQuery(&b, q);
                e.search_norm = try a.dupe(u8, nq);
                for (exs[0..i], skip[0..i], 0..) |prev, pskip, k| if (nq.len > 0 and pskip == null and prev.dup_of == null) if (prev.search_norm) |pn| if (std.mem.eql(u8, pn, e.search_norm.?)) {
                    e.dup_of = k;
                    break;
                };
            }
        }
        const gated = try gateReason(a, o, env, conversation, t.name, &e.obj);
        if (gated) |g| if (g.closed) {
            sk.* = try closedStep(o, sink, a, id, t.name, args, obj, g);
            continue;
        };
        const manual = gated == null and env.mode == .manual and !t.free and !approvals.alwaysAllowed(conversation, t.name);
        if (gated != null or manual) {
            switch (try askApproval(o, env, conversation, sink, id, t.name, args, obj, gated)) {
                .allow => {},
                .blocked => |b| {
                    sk.* = .{ .step = b, .text = b.text };
                    continue;
                },
            }
        }
        const subject = tool.str(obj, t.subject) orelse "";
        const start = if (subject.len > 0) try std.fmt.allocPrint(a, "{s} \u{201c}{s}\u{201d}", .{ t.verb, subject }) else t.verb;
        try sink.send(.{ .zinc = try std.json.Stringify.valueAlloc(a, .{ .type = "tool_start", .id = id, .after = o.after, .name = t.name, .args = args, .description = tool.str(obj, "description") orelse "", .summary = start }, .{}) });
        std.debug.print("zn: tool {s} (conversation {s})\n", .{ t.name, conversation });
        e.arena = .init(o.arena.child_allocator);
        const ea = e.arena.allocator();
        e.id = id;
        e.args = args;
        e.ctx = .{ .arena = ea, .env = env.tenv, .conversation = conversation, .first_source = o.cites.next(), .turn = &o.cites, .reg = env.reg, .harness_warm = o.harness_warm, .prefetch = if (std.mem.eql(u8, t.name, "web_search")) env.tenv.prefetch else null };
        e.ctx.call_id = id;
        e.asker = .{ .g = guard, .conversation = conversation, .timeout_ms = env.approval_timeout_ms };
        e.ctx.ask = .{ .ctx = &e.asker, .f = askChoice };
        if (env.parallel) {
            e.prog = .{ .g = guard, .id = id };
            e.ctx.progress = Prog.progress;
            e.ctx.progress_ctx = &e.prog;
        }
        ap.* = true;
    }
    // Phase 2: run the approved calls, bounded; serial-flagged tools alone, in order.
    const cap = @max(1, @min(env.parallel_max, 4));
    var i: usize = 0;
    while (i < exs.len) {
        if (sink.isStopped()) {
            // a stop: what has not run yet is cancelled (its tool_start went out: same id)
            for (exs[i..], skip[i..], approved[i..], calls[i..]) |*e, *sk, ap, p| if (sk.* == null and ap) {
                sk.* = try cancelledStep(o, sink, e.id, p.name, p.arguments, .stop);
                e.release();
            };
            break;
        }
        if (skip[i] != null or exs[i].dup_of != null) {
            i += 1;
            continue;
        }
        if (exs[i].t.serial) {
            const output = try Output.listen(env, exs[i].arena.allocator(), guard.sink, exs[i].id, exs[i].t.name, &exs[i].ctx);
            exs[i].run();
            if (output) |x| {
                x.flush(true) catch {};
                exs[i].output = x.kept() catch null;
            }
            i += 1;
            continue;
        }
        // a batch of non-serial calls up to the bound (serial calls and skips break it)
        var j = i;
        while (j < exs.len and j - i < cap and skip[j] == null and exs[j].dup_of == null and !exs[j].t.serial) j += 1;
        if (j - i <= 1) {
            exs[i].run();
        } else {
            var threads: [8]?std.Thread = @splat(null);
            // only the threads we spawn; the rest run here if spawning fails
            for (exs[i..j], 0..) |*e, k| {
                e.ctx.in_order = true;
                threads[k] = std.Thread.spawn(.{}, Exec.run, .{e}) catch null;
                if (threads[k] == null) e.run();
            }
            for (threads[0 .. j - i]) |t| if (t) |th| th.join();
            for (exs[i..j]) |*e| if (e.ctx.spill) |w| if (env.tenv.store) |st| st.writeWorkspace(e.arena.allocator(), conversation, w.name, w.data) catch {};
        }
        i = j;
    }
    // Phase 3 (this thread, call order): merge into the turn, report each end, free arenas.
    const out = try a.alloc(Called, calls.len);
    for (calls, exs, skip, out, approved, 0..) |p, *e, sk, *c, _, ii| {
        _ = p;
        _ = ii;
        if (sk) |s| {
            c.* = s;
            continue;
        }
        if (e.dup_of) |d| {
            // answered from the earlier call in this round, already merged above
            var out2: std.ArrayList(u8) = .empty;
            try out2.appendSlice(a, "Already searched this turn; its results were");
            for (out[d].step.sources) |src| try out2.print(a, " [{d}]", .{src.n});
            try out2.appendSlice(a, ". Open one with fetch_url, or search with different words.");
            const step: Step = .{ .after = o.after, .id = e.id, .name = e.t.name, .args = e.args, .ok = true, .summary = "Same search again", .ms = e.ms, .preview = try tool.clip(a, out2.items, 300), .text = out2.items, .description = tool.str(e.obj, "description") orelse "" };
            try sendEnd(a, sink, step);
            c.* = .{ .step = step, .text = out2.items };
            e.release();
            continue;
        }
        var raw = e.res;
        if (e.errname) |en| {
            raw = .{ .ok = false, .text = try std.fmt.allocPrint(a, "error: {s}", .{en}), .summary = en };
        }
        const res = try tool.intoTurn(&o.cites, a, raw);
        // intoTurn may hand back slices into the worker's arena (no renumbering): copy
        // everything the turn keeps into the turn arena before freeing that arena.
        var text: []const u8 = try a.dupe(u8, try tool.clip(a, res.text, env.tenv.max_result));
        if (env.hooks.after and sink.can_ask and hooked(e.t.name)) if (try askHook(env, o, sink, conversation, e.id, e.t.name, e.args, .{ .ok = res.ok, .text = text })) |more| {
            text = try std.mem.concat(a, u8, &.{ text, more });
        };
        const srcs = try a.alloc(tool.Source, res.sources.len);
        for (res.sources, srcs) |s, *d| {
            d.* = .{ .n = s.n, .title = try a.dupe(u8, s.title), .url = try a.dupe(u8, s.url), .domain = try a.dupe(u8, s.domain), .date = try a.dupe(u8, s.date), .icon = if (s.icon) |ic| try a.dupe(u8, ic) else null };
        }
        const files = try a.alloc(tool.FileOut, res.files.len);
        for (res.files, files) |s, *d| d.* = .{ .name = try a.dupe(u8, s.name), .url = try a.dupe(u8, s.url) };
        const shown = try a.alloc(tool.Shown, res.shown.len);
        for (res.shown, shown) |s, *d| {
            d.* = .{ .name = try a.dupe(u8, s.name), .caption = try a.dupe(u8, s.caption), .label = try a.dupe(u8, s.label), .source = try a.dupe(u8, s.source), .mime = try a.dupe(u8, s.mime), .title = try a.dupe(u8, s.title) };
            if (s.url) |u| d.url = try a.dupe(u8, u);
            if (s.chart) |u| d.chart = try a.dupe(u8, u);
            if (s.mermaid) |u| d.mermaid = try a.dupe(u8, u);
        }
        var step: Step = .{ .after = o.after, .id = e.id, .name = e.t.name, .args = e.args, .ok = res.ok, .summary = try a.dupe(u8, res.summary), .ms = e.ms, .preview = try a.dupe(u8, try tool.clip(a, if (res.preview.len > 0) res.preview else text, 300)), .description = tool.str(e.obj, "description") orelse "" };
        step.text = text;
        if (e.output) |x| step.output = try a.dupe(u8, x);
        step.sources = srcs;
        step.files = files;
        step.shown = shown;
        if (res.file) |x| {
            step.file = .{ .path = try a.dupe(u8, x.path), .added = x.added, .removed = x.removed, .lines = x.lines };
            step.diff = try a.dupe(u8, res.diff);
        }
        o.next_source = o.cites.next();
        try been(o, conversation, e.t, e.obj, srcs, res.links, res.images);
        try sendPaid(a, sink, res);
        try sendEnd(a, sink, step);
        c.* = .{ .step = step, .text = text };
        e.release();
    }
    return out;
}

pub fn shownId(p: tool_call.Parsed) ?[]const u8 {
    return if (p.live_id.len > 0) p.live_id else null;
}

/// A call the page saw written and that becomes no step.
pub fn dropShown(a: std.mem.Allocator, sink: Sink, id: []const u8, reason: []const u8) !void {
    if (id.len > 0) try live_call.sendDrop(a, sink, id, reason);
}

test "a stored step keeps the end of a long output, marked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var o: Output = .{ .a = arena.allocator(), .sink = undefined, .id = "t" };
    for (0..5000) |i| {
        var line: [16]u8 = undefined;
        try o.remember(try std.fmt.bufPrint(&line, "line {d}\n", .{i}));
    }
    const s = (try o.kept()).?;
    try std.testing.expect(std.mem.startsWith(u8, s, "[... earlier output cut]\nline "));
    try std.testing.expect(std.mem.endsWith(u8, s, "line 4999\n") and s.len <= Output.keep + 32);
}

/// run_code's output for the page while it runs (`tool_progress` with `output`): whole lines,
/// at most 4 KB an event.
const Output = struct {
    a: std.mem.Allocator,
    sink: Sink,
    id: []const u8,
    under: ?tool.Ctx.Emit = null, // the prefill of the result
    buf: std.ArrayList(u8) = .empty,
    last: u64 = 0,
    all: std.ArrayList(u8) = .empty,
    cut: bool = false,

    const most = 4096;
    const keep = 16 * 1024;

    fn put(ctx: *anyopaque, bytes: []const u8) void {
        const o: *Output = @ptrCast(@alignCast(ctx));
        if (o.under) |u| u.put(bytes);
        o.remember(bytes) catch {};
        o.buf.appendSlice(o.a, bytes) catch return;
        if (o.buf.items.len >= most or nowMs() -| o.last >= 100) o.flush(false) catch {};
    }

    fn remember(o: *Output, bytes: []const u8) !void {
        try o.all.appendSlice(o.a, bytes);
        if (o.all.items.len <= 2 * keep) return;
        std.mem.copyForwards(u8, o.all.items, o.all.items[o.all.items.len - keep ..]);
        o.all.items.len = keep;
        o.cut = true;
    }

    /// What the stored step keeps: the end, from a line's start, marked when cut.
    fn kept(o: *const Output) !?[]const u8 {
        var s = o.all.items;
        if (s.len == 0) return null;
        const cut = o.cut or s.len > keep;
        if (s.len > keep) s = s[s.len - keep ..];
        if (!cut) return try live_call.clean(o.a, s);
        if (std.mem.indexOfScalar(u8, s, '\n')) |at| if (at + 1 < s.len) {
            s = s[at + 1 ..];
        };
        return try std.mem.concat(o.a, u8, &.{ "[... earlier output cut]\n", try live_call.clean(o.a, s) });
    }

    /// `all`: the unended last line too.
    fn flush(o: *Output, all: bool) !void {
        var done: usize = 0;
        while (done < o.buf.items.len) {
            const left = o.buf.items[done..];
            const head = left[0..@min(left.len, most)];
            var n = if (std.mem.lastIndexOfScalar(u8, head, '\n')) |at| at + 1 else 0;
            if (n == 0) n = if (left.len >= most) live_call.wholeChars(head) else if (all) left.len else break;
            try o.sink.send(.{ .zinc = try std.json.Stringify.valueAlloc(o.a, .{ .type = "tool_progress", .id = o.id, .output = try live_call.clean(o.a, left[0..n]) }, .{}) });
            done += n;
            o.last = nowMs();
        }
        std.mem.copyForwards(u8, o.buf.items, o.buf.items[done..]);
        o.buf.items.len -= done;
    }

    /// The call's emit with the page listening to it, for run_code in a web chat.
    fn listen(env: Env, a: std.mem.Allocator, sink: Sink, id: []const u8, name: []const u8, ctx: *tool.Ctx) !?*Output {
        if (!env.live or !std.mem.eql(u8, name, "run_code")) return null;
        const o = try a.create(Output);
        o.* = .{ .a = a, .sink = sink, .id = id, .under = ctx.emit };
        ctx.emit = .{ .ctx = o, .f = put };
        return o;
    }
};

/// A call that is not run, as a step (its tool turn tells the model so). `id_in`: the id
/// its tool_start already carried, else a new one.
pub fn cancelledStep(o: *Outcome, sink: Sink, id_in: ?[]const u8, name: []const u8, arguments: []const u8, why: Cut) !Called {
    const a = o.arena.allocator();
    var idb: [approvals.id_len]u8 = undefined;
    const id = id_in orelse try a.dupe(u8, approvals.nextId(&idb));
    const args: Value = std.json.parseFromSliceLeaky(Value, a, arguments, .{}) catch .{ .object = .empty };
    const step: Step = .{ .after = o.after, .id = id, .name = name, .args = args, .ok = false, .summary = why.summary(), .ms = 0, .preview = "", .text = why.text() };
    try sendEnd(a, sink, step);
    return .{ .step = step, .text = step.text };
}

pub fn callOne(o: *Outcome, env: Env, conversation: []const u8, name: []const u8, arguments: []const u8, ask: bool, sink: Sink) !Called {
    return callOneFlag(o, env, conversation, name, arguments, null, ask, sink, null, null);
}

pub fn callOneFlag(o: *Outcome, env: Env, conversation: []const u8, name: []const u8, arguments: []const u8, id_in: ?[]const u8, ask: bool, sink: Sink, cut: ?Cut, stream: ?StreamCtx) !Called {
    if (cut) |why| return cancelledStep(o, sink, id_in, name, arguments, why);
    const a = o.arena.allocator();
    const t = env.reg.find(name) orelse return error.NoSuchTool;
    const args0: Value = std.json.parseFromSliceLeaky(Value, a, arguments, .{}) catch .{ .object = .empty };
    if (env.harness) if (try schemaProblem(a, env, name, args0)) |problem| {
        const names = try availableNames(a, env, null);
        return schemaStep(o, sink, id_in, name, arguments, problem, names);
    };
    var idb: [approvals.id_len]u8 = undefined;
    const id = id_in orelse try a.dupe(u8, approvals.nextId(&idb));
    const args: Value = args0;
    var obj = if (args == .object) args.object else std.json.ObjectMap.empty;
    var step: Step = .{ .after = o.after, .id = id, .name = t.name, .args = args, .ok = false, .summary = "", .ms = 0, .preview = "", .description = tool.str(obj, "description") orelse "" };

    if (env.hooks.before and hooked(t.name)) {
        if (try askHook(env, o, sink, conversation, id, t.name, args, null)) |why| return hookStop(o, sink, a, id, t.name, args, why);
        if (cutNow(sink)) |why| return cancelledStep(o, sink, id, name, arguments, why); // no hook said yes
    }
    const gated = try gateReason(a, o, env, conversation, t.name, &obj);
    if (gated) |g| if (g.closed) return closedStep(o, sink, a, id, t.name, args, obj, g);
    const manual = gated == null and env.mode == .manual and !t.free and !approvals.alwaysAllowed(conversation, t.name);
    if (ask and (gated != null or manual)) {
        switch (try askApproval(o, env, conversation, sink, id, t.name, args, obj, gated)) {
            .allow => {},
            .blocked => |b| return .{ .step = b, .text = b.text },
        }
    }
    const subject = tool.str(obj, t.subject) orelse "";
    const start = if (subject.len > 0) try std.fmt.allocPrint(a, "{s} \u{201c}{s}\u{201d}", .{ t.verb, subject }) else t.verb;
    try sink.send(.{ .zinc = try std.json.Stringify.valueAlloc(a, .{ .type = "tool_start", .id = id, .after = o.after, .name = t.name, .args = args, .description = step.description, .summary = start }, .{}) });
    std.debug.print("zn: tool {s} (conversation {s})\n", .{ t.name, conversation });
    const t0 = nowMs();
    var ctx: tool.Ctx = .{ .arena = a, .env = env.tenv, .conversation = conversation, .first_source = o.next_source, .turn = &o.cites, .reg = env.reg, .harness_warm = o.harness_warm, .prefetch = if (std.mem.eql(u8, t.name, "web_search")) env.tenv.prefetch else null };
    // Function scope: ctx.progress_ctx points at prog for the whole call
    // (a block-local would dangle once the tool runs).
    var g: SinkGuard = .{ .sink = sink };
    var prog: Prog = .{ .g = &g, .id = id };
    var asker: AskState = .{ .g = &g, .conversation = conversation, .timeout_ms = env.approval_timeout_ms };
    ctx.call_id = id;
    ctx.ask = .{ .ctx = &asker, .f = askChoice };
    if (env.parallel) { // harness only (agent sets parallel from turn mode): progress lines + first-byte retry in the tool
        ctx.progress = Prog.progress;
        ctx.progress_ctx = &prog;
    }
    // Streaming (serial path only, caller-gated): created here, begun lazily
    // on the worker at the first emitted byte. run_code emits its result's
    // prefix live on both paths (one-shot and warm shells).
    var streamer: ?*Streamer = null;
    const after = env.hooks.after and sink.can_ask and hooked(t.name); // (it may add to the result)
    if (env.prefill != null and stream != null and !after) {
        const sc = stream.?;
        const pp: *?*Streamer = sc.pending;
        const first = pp.* == null;
        const header2 = [_]Seg{ .{ .text = "<|im_end|>\n", .special = true }, .{ .text = "<|im_start|>tool\n", .special = true } };
        const header1 = [_]Seg{.{ .text = "<|im_start|>tool\n", .special = true }};
        const header: []const Seg = if (first) &header2 else &header1;
        // after a rollback pp.* is null again: base is the step history
        const base = if (pp.*) |p| p.ids.items else sc.history;
        if (Streamer.init(env, base, header, pp.*, a) catch null) |s| {
            streamer = s;
            ctx.emit = .{ .ctx = s, .f = Streamer.put };
            pp.* = s;
        }
    }
    const output = try Output.listen(env, a, sink, id, t.name, &ctx);
    // the grow ticket's slot is free while the tool runs
    if (env.prefill) |pf| if (pf.release_for_tool) |rel| rel(pf.ctx);
    // Worker started: failure to merge/clip must join it and roll back, never
    // free its buffers under a running thread (freeStreamers also joins).
    errdefer if (streamer) |s| {
        _ = s.join();
        if (s.began()) env.prefill.?.rollback(env.prefill.?.ctx);
    };
    const raw: tool.Result = t.call(t, &ctx, obj) catch |e| .{ .ok = false, .text = try std.fmt.allocPrint(a, "error: {s}", .{@errorName(e)}), .summary = @errorName(e) };
    if (output) |x| x.flush(true) catch {};
    const res = try tool.intoTurn(&o.cites, a, raw); // one number per page across the turn
    var text = try tool.clip(a, res.text, env.tenv.max_result);
    if (after) if (try askHook(env, o, sink, conversation, id, t.name, args, .{ .ok = res.ok, .text = text })) |more| {
        text = try std.mem.concat(a, u8, &.{ text, more });
    };
    if (streamer) |s| {
        s.finish(text, env.tenv.max_result);
        if (s.isBad()) {
            env.prefill.?.rollback(env.prefill.?.ctx);
            if (stream) |sc| freeStreamers(sc.pending); // joins and frees the chain; the next call re-bases on history
        }
    }
    step.ok = res.ok;
    step.summary = res.summary;
    step.ms = nowMs() - t0;
    step.preview = try tool.clip(a, if (res.preview.len > 0) res.preview else text, 300);
    step.text = text;
    if (output) |x| step.output = try x.kept();
    step.sources = res.sources;
    step.files = res.files;
    step.shown = res.shown;
    step.file = res.file;
    if (res.file != null) step.diff = res.diff;
    o.next_source = o.cites.next();
    try been(o, conversation, t, obj, res.sources, res.links, res.images);
    try sendPaid(a, sink, res);
    try sendEnd(a, sink, step);
    return .{ .step = step, .text = text };
}

/// What a call that ran changes for those after it: whose text is in the chat, where it has been.
fn been(o: *Outcome, conversation: []const u8, t: *const tool.Tool, obj: std.json.ObjectMap, sources: []const tool.Source, links: []const []const u8, images: []const []const u8) !void {
    const a = o.arena.allocator();
    if (std.mem.eql(u8, t.name, "web_search")) {
        for (sources) |src| hosts.found(try o.chat(conversation), src.url);
        // a hit that is itself a picture may be shown: it stood in the search's results
        const urls = try a.alloc([]const u8, sources.len);
        for (sources, urls) |src, *u| u.* = src.url;
        hosts.offerImages(try o.chat(conversation), urls);
    }
    if (std.mem.eql(u8, t.name, "fetch_url")) {
        const opened = tool.str(obj, "url") orelse "";
        for (o.judged.items) |u| {
            if (std.mem.eql(u8, u, opened)) break;
        } else hosts.visited(try o.chat(conversation), opened);
        hosts.offer(try o.chat(conversation), links);
        hosts.offerImages(try o.chat(conversation), images);
    }
    if (!t.untrusted) return;
    o.tainted = true;
    o.foreign = true;
}

/// The calls of a step that ran here and all that each gave, for a client that keeps the
/// conversation itself. `beside`: the same reply also calls tools of the client's.
pub fn sendRound(a: std.mem.Allocator, sink: Sink, calls: []const tool_call.Parsed, places: []const usize, called: []const Called, beside: bool) !void {
    const One = struct { id: []const u8, name: []const u8, arguments: []const u8, at: usize, text: []const u8 };
    const list = try a.alloc(One, calls.len);
    for (calls, places, called, list) |c, at, r, *x| x.* = .{ .id = r.step.id, .name = c.name, .arguments = c.arguments, .at = at, .text = try @import("../../app/terminal_chat/screen/text.zig").utf8Clean(a, r.text) };
    try sink.send(.{ .zinc = try std.json.Stringify.valueAlloc(a, .{ .type = "round", .beside = beside, .calls = list }, .{}) });
}

/// What a search cost, and what is wrong with the key for it (zn chat counts and says it).
fn sendPaid(a: std.mem.Allocator, sink: Sink, r: tool.Result) !void {
    if (r.dollars <= 0 and r.trouble.len == 0) return;
    try sink.send(.{ .zinc = try std.json.Stringify.valueAlloc(a, .{ .type = "paid", .by = r.by, .dollars = r.dollars, .trouble = r.trouble }, .{}) });
}

/// A finished step in words, for a page's list of steps: "Searched “x”", "Ran code".
/// (The model's own `description` is beside it, when it wrote one.)
pub fn doneLabel(a: std.mem.Allocator, name: []const u8, args: Value, ok: bool) ![]const u8 {
    const Words = struct { name: []const u8, did: []const u8, not: []const u8, arg: []const u8 = "" };
    const w: Words = for ([_]Words{
        .{ .name = "web_search", .did = "Searched", .not = "search", .arg = "query" },
        .{ .name = "fetch_url", .did = "Read", .not = "read", .arg = "url" },
        .{ .name = "read_file", .did = "Read", .not = "read", .arg = "name" },
        .{ .name = "search_files", .did = "Searched files for", .not = "search files for", .arg = "query" },
        .{ .name = "write_file", .did = "Wrote", .not = "write", .arg = "path" },
        .{ .name = "edit_file", .did = "Edited", .not = "edit", .arg = "path" },
        .{ .name = "run_code", .did = "Ran code", .not = "run code" },
        .{ .name = "show", .did = "Showed pictures", .not = "show pictures" },
    }) |x| {
        if (std.mem.eql(u8, x.name, name)) break x;
    } else return std.fmt.allocPrint(a, "{s} {s}", .{ if (ok) "Used" else "Could not use", name });
    // (a program that ran and failed still ran; `ok` says it failed)
    const ran = ok or std.mem.eql(u8, name, "run_code");
    const head = if (ran) w.did else try std.fmt.allocPrint(a, "Could not {s}", .{w.not});
    const v: ?Value = if (args == .object) args.object.get(w.arg) else null;
    const subject = if (v) |x| if (x == .string) x.string else "" else "";
    return if (subject.len == 0) head else std.fmt.allocPrint(a, "{s} \u{201c}{s}\u{201d}", .{ head, subject });
}

pub fn sendEnd(a: std.mem.Allocator, sink: Sink, s: Step) !void {
    try sink.send(.{ .zinc = try std.json.Stringify.valueAlloc(a, .{ .type = "tool_end", .id = s.id, .done = try doneLabel(a, s.name, s.args, s.ok), .after = s.after, .ok = s.ok, .summary = s.summary, .ms = s.ms, .preview = s.preview, .sources = s.sources, .files = s.files, .shown = s.shown, .file = s.file, .diff = s.diff, .description = s.description, .reason = if (s.reason.len > 0) s.reason else null }, .{ .emit_null_optional_fields = false }) });
}
