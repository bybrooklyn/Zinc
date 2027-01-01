//! One provider's model, ready to answer: a reply in Zinc's own terms (turn.zig) from any of
//! the three formats. Waits and asks again where that helps, and says in plain words what is
//! wrong where it does not. The key never leaves this file but in the request's header.
const std = @import("std");
const turn = @import("../../terminal_chat/turn.zig");
const Convo = @import("../../terminal_chat/convo.zig").Convo;
const CallOf = @import("../../terminal_chat/convo.zig").Call;
const table = @import("../models/table.zig");
const ollama = @import("../models/ollama.zig");
const wire = @import("wire.zig");
const prep = @import("../formats/prep.zig");
const Hold = @import("../keep_private/hold.zig").Hold;
const hold_off = &@import("../keep_private/hold.zig").off;
const got_zig = @import("../formats/got.zig");
const Got = got_zig.Got;
const fault_zig = @import("fault.zig");
const Fault = fault_zig.Fault;
const Want = @import("../formats/want.zig").Want;
const Model = @import("../models/model.zig").Model;
const Ratio = @import("../models/ratio.zig").Ratio;
const SampleParams = @import("../../../engine/text_generation/choosing_words/sampler.zig").SampleParams;
const Level = @import("../../../engine/text_generation/thinking/think_level.zig").Level;
const Allocator = std.mem.Allocator;
const own_search = @import("../formats/own_search.zig");
const pause = @import("../formats/pause.zig");
const pauses_zig = @import("../formats/pauses.zig");

/// The logins a chat knows (Convo.know), and how many it knew when the model came into it, and one (0: that is not known).
pub const Held = struct { all: []const []const u8, start: usize };

/// Gives the key for each request, and a new one when that was refused (`stale`).
pub const Keyer = struct {
    renews: bool = true, // false: it is only looked up when it is first needed
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, a: Allocator, stale: bool, stop: ?wire.Stop) anyerror![]const u8,
};

pub const Opts = struct {
    tools: []const u8 = "",
    level: Level = .auto,
    began: ?[]const u8 = null, // Want's
    held: ?Held = null, // null: what the project has now holds for all of the chat
    max: usize = 0,
    whole: bool = false, // Want's
    params: SampleParams = .{},
    seed: ?u64 = null,
    no_calls: bool = false,
    hour: bool = false, // Want's
    chat: []const u8 = "",
    search: bool = false, // Want's
    sources: ?*usize = null, // the numbers that pages have in this chat (searches.zig)
    /// how many messages go without their thinking from now on: it was refused with it once
    bare: *usize,
};

/// What went wrong, for the user: a line of Zinc's, and one with the provider's own words. It
/// has no pointers: it may be copied.
pub const Said = struct {
    kind: ?fault_zig.Kind = null,
    begun: bool = false, // a part of the answer had come
    cost: f64 = 0, // what it cost all the same
    buf: [700]u8 = undefined,
    n: usize = 0,
    own: [500]u8 = undefined,
    m: usize = 0,

    pub fn text(s: *const Said) []const u8 {
        return s.buf[0..s.n];
    }

    /// "Anthropic says: ..."; "" where there is nothing more to say.
    pub fn more(s: *const Said) []const u8 {
        return s.own[0..s.m];
    }

    pub fn set(s: *Said, kind: fault_zig.Kind, comptime fmt: []const u8, args: anytype) error{Server} {
        s.kind = kind;
        s.n = put(&s.buf, fmt, args);
        return error.Server;
    }

    fn put(b: []u8, comptime fmt: []const u8, args: anytype) usize {
        var w: std.Io.Writer = .fixed(b);
        w.print(fmt, args) catch {};
        return @import("../../terminal_chat/screen/text.zig").completePrefix(w.buffered()).len;
    }

    /// Both in one line, for a model that waits for the answer: with what to make of it.
    pub fn told(s: *const Said, a: Allocator) ![]const u8 {
        return std.mem.concat(a, u8, &.{
            s.text(), if (s.m > 0) " " else "", s.more(),
            switch (s.kind orelse .unknown) {
                .refused => " This is a decision of theirs, not a fault: do not send it the same again or in other words that mean the same. Go on without it, or tell the user.",
                .key, .credit, .model => " It stays like this until the user changes it.",
                .often, .busy, .line, .unended => " It was asked more than once already.",
                else => "",
            },
        });
    }
};

pub var pause_ms: i64 = 1000; // a second of waiting; tests shorten it
const tries = 6; // of a provider that is busy
const cuts = 2; // that often it is asked again after it broke off; once on this computer
const patience = 300; // seconds without a way to it, before a task ends for that: the Wi-Fi changes, a train is in a tunnel
pub var beat_ms: i64 = 90_000; // of a provider whose streams are never silent (table.Entry.beats); tests shorten it
const longest_wait = 120; // seconds; a limit for hours is told, not waited for

pub const Conn = struct {
    io: std.Io,
    wire: *wire.Wire,
    entry: table.Entry, // its address may be the user's own
    model: Model,
    by: []const u8, // "openrouter/x": who wrote a message (convo.Msg.by)
    key: []const u8 = "",
    keyer: ?Keyer = null,
    root: []const u8 = "", // the project, for the logins in it
    log: []const u8 = "", // where it is written down who wanted a pause, and why (pauses.zig)
    away: ?bool = null, // (tests have every provider on this computer)
    allowed: bool = false, // the user knows that the server passes this model on (store.Provider.passes)
    looked: std.atomic.Value(u8) = .init(0), // 1: Ollama says it runs here, 2: elsewhere
    given: std.atomic.Value(usize) = .init(0), // the context that Ollama really gives it here (0: not known)
    measured: std.atomic.Value(bool) = .init(false), // it was asked
    told: std.atomic.Value(bool) = .init(false), // the user knows that this is little
    ratio: Ratio = .of(""), // how long its tokens are, by what it wrote here

    /// Whether what is asked leaves this computer.
    pub fn far(c: *const Conn) bool {
        return c.distant() or c.looked.load(.acquire) == 2 or ollama.passed(&c.entry, &c.model).len > 0;
    }

    /// The way to it goes through a network.
    fn distant(c: *const Conn) bool {
        return c.away orelse !table.here(c.entry.url);
    }

    /// A server on this computer can pass a model on. Nothing of a chat goes there before the user
    /// has said yes to that.
    fn passes(c: *const Conn, a: Allocator, stop: ?wire.Stop, said: *Said) !void {
        if (c.distant() or c.allowed) return;
        if (!c.far() and c.looked.load(.acquire) == 0) {
            const out = ollama.look(a, c.wire, &c.entry, c.model.id, stop).len > 0;
            @constCast(&c.looked).store(if (out) 2 else 1, .release);
        }
        if (c.far()) return said.set(.model, "{s} runs at {s}, not on this computer. Pick it in /model to let it have this chat.", .{ c.model.label(), c.runner() });
    }

    /// How long a chat with it can be (0: not known).
    pub fn room(c: *const Conn) usize {
        const n = c.given.load(.acquire);
        return if (n > 0) n else c.model.ctx;
    }

    /// Find out what Ollama gives it; the model is loaded for that, and the user sees so.
    pub fn measure(c: *const Conn, a: Allocator, sink: turn.Sink, stop: ?wire.Stop) !void {
        if (c.distant() or c.far() or !std.mem.eql(u8, c.entry.id, "ollama")) return;
        @constCast(&c.measured).store(true, .release);
        var n = ollama.room(a, c.wire, &c.entry, c.model.id, false, stop);
        if (n == 0) {
            if (sink.tool_start) |f| try f(sink.ctx, try std.mem.concat(a, u8, &.{ "Loading ", c.model.label() }));
            n = ollama.room(a, c.wire, &c.entry, c.model.id, true, stop);
            if (sink.waits) |f| f(sink.ctx, c.speaker());
        }
        if (n > 0) @constCast(&c.given).store(n, .release);
    }

    /// What to say of a context that is too short for work, once; "" when it is long enough.
    pub fn little(c: *const Conn, buf: []u8) []const u8 {
        if (@import("../formats/as_messages.zig").its(&c.entry)) return own_search.told();
        const n = c.given.load(.acquire);
        if (n == 0 or n >= ollama.enough or @constCast(&c.told).swap(true, .acq_rel)) return "";
        return ollama.little(buf, c.model.label(), n);
    }

    /// Nothing is sent that Ollama would cut: it says nothing of it, and the model answers to what
    /// is left. `.long`: older output goes first (trim.zig).
    fn fits(c: *const Conn, a: Allocator, convo: *const Convo, tools: usize, sink: turn.Sink, stop: ?wire.Stop, said: *Said) !void {
        if (!c.measured.load(.acquire)) try c.measure(a, sink, stop);
        const own_ = (convo.system.len + tools) * 10 / 36;
        const all = own_ + weight(convo) * 10 / 36;
        for (0..2) |i| {
            const n = c.given.load(.acquire);
            if (n == 0 or all + @min(2048, n / 8) <= n) return;
            if (i == 0) { // it may have more by now
                try c.measure(a, sink, stop);
                continue;
            }
            if (own_ + 1024 <= n) return said.set(.long, "This chat is longer than what Ollama gives {s} here. /compact makes room, /clear starts a new one.", .{c.model.label()});
            var b: [300]u8 = undefined;
            @constCast(&c.told).store(true, .release);
            return said.set(.model, "{s}", .{ollama.little(&b, c.model.label(), n)});
        }
    }

    /// A program on this computer passes it on.
    fn passed(c: *const Conn) bool {
        return !c.distant() and c.far();
    }

    /// Who is waited for.
    fn speaker(c: *const Conn) []const u8 {
        const h = ollama.passed(&c.entry, &c.model);
        return if (!c.passed()) c.entry.name else if (h.len > 0) ollama.cloud(h) else "Ollama Cloud";
    }

    /// Who really runs it.
    fn runner(c: *const Conn) []const u8 {
        const h = ollama.passed(&c.entry, &c.model);
        return if (h.len > 0) ollama.who(h) else c.entry.name;
    }

    /// A new effort in the middle of a chat is one more message, and costs nothing.
    pub fn steady(c: *const Conn) bool {
        return c.entry.format == .messages and @import("../formats/as_messages.zig").turns(&c.entry, c.model.id);
    }

    /// How much it is told to think at `l`; "": nothing is said, and it thinks as much as is `usual`.
    pub fn effort(c: *const Conn, l: Level) []const u8 {
        return if (c.model.effort(l)) |e| @tagName(e) else "";
    }

    pub fn usual(c: *const Conn) ?[]const u8 {
        return if (c.steady()) @import("../formats/as_messages.zig").usual(c.model.id) else null;
    }

    /// What it costs that it reads `tokens` of a chat anew; `hour`: a pause was longer than five
    /// minutes, and it is asked to keep them for an hour now (Convo.hours).
    pub fn again(c: *const Conn, tokens: usize, hour: bool) f64 {
        if (c.entry.plan or !c.far()) return 0;
        return c.model.anew(tokens, hour and @import("../formats/as_messages.zig").its(&c.entry));
    }

    /// The logins in the project's files, which are not to leave this computer.
    pub fn logins(c: *const Conn, a: Allocator, stop: ?wire.Stop) error{ Interrupted, OutOfMemory }!Hold {
        return if (c.far() and c.root.len > 0 and !hold_off.*) @import("../keep_private/hold.zig").inProject(a, c.io, c.root, stop) else .{};
    }

    /// The user writes: the next request finds its way made (ahead.zig).
    pub fn stir(c: *const Conn) void {
        if (!c.distant()) return;
        const late = if (c.keyer) |k| !k.renews else false;
        c.wire.ahead.stir(c.wire, c.entry.url, writing_ms, if (late) .{ .ctx = @constCast(c), .f = lookUp } else null);
    }
    const writing_ms = 15_000;

    /// The key, out of the keyring: its program can take a while.
    fn lookUp(ctx: *anyopaque) void {
        const c: *const Conn = @ptrCast(@alignCast(ctx));
        _ = c.keyer.?.f(c.keyer.?.ctx, std.heap.page_allocator, false, c.wire.ahead.stop()) catch {};
    }

    /// It has a sign-in that can be renewed, not a key.
    fn signs(c: *const Conn) bool {
        return if (c.keyer) |k| k.renews else false;
    }

    pub fn reply(c: *const Conn, gpa: Allocator, convo: *const Convo, o: Opts, sink: turn.Sink, said: *Said) !turn.Reply {
        var ar: std.heap.ArenaAllocator = .init(gpa);
        defer ar.deinit();
        const a = ar.allocator();
        said.* = .{};
        if (sink.waits) |w| w(sink.ctx, c.speaker());
        try c.passes(a, .{ .ctx = sink.ctx, .f = sink.stop }, said);
        try c.fits(a, convo, o.tools.len, sink, .{ .ctx = sink.ctx, .f = sink.stop }, said);
        const stop: wire.Stop = .{ .ctx = sink.ctx, .f = sink.stop };
        const hold: Hold = if (!c.far() or hold_off.*) .{} else if (o.held) |h| try .these(a, h.all) else c.logins(a, stop) catch |e| return if (e == error.Interrupted) stopped(gpa) else e;
        var way: wire.Way = .silent;
        var stale = false;
        var fresh_key = false;
        var busy: usize = 0; // how often it was asked again for each
        var cut: usize = 0;
        var lost: usize = 0;
        var unsafe: usize = 0;
        var gone: u64 = 0; // seconds since there was a way to it
        var part: ?pause.Part = null; // of the reply, before the provider made a pause in it
        var halts = false; // it did not go on after one
        while (true) {
            // native video and sound only in chat completions, the one format whose shape for them is known
            var t = try prep.talk(a, convo, .{ .by = c.by, .bare = o.bare.*, .hold = if (c.far() and !hold_off.*) &hold else null, .held = o.held, .eyes = c.model.eyes, .video = c.model.video and c.entry.format == .chat, .audio = c.model.audio and c.entry.format == .chat });
            if (part) |*x| t.items = try x.behind(a, t.items);
            const want: Want = .{ .model = &c.model, .entry = &c.entry, .talk = t, .tools = o.tools, .level = o.level, .began = if (c.steady()) o.began else null, .max = o.max, .whole = o.whole, .params = o.params, .seed = o.seed, .no_calls = o.no_calls, .hour = o.hour, .chat = o.chat, .search = o.search };
            const key = if (c.keyer) |k| k.f(k.ctx, a, stale, stop) catch |e| return switch (e) {
                error.Interrupted => stopped(gpa),
                error.SignIn => said.set(.key, "{s} wants you to sign in again: /providers", .{c.entry.name}),
                else => said.set(.line, "The sign-in at {s} could not be renewed ({s}). /retry asks again.", .{ c.entry.name, reason(e) }),
            } else c.key;
            const t0 = std.Io.Clock.awake.now(c.io).nanoseconds;
            var r: Run = .{ .a = a, .io = c.io, .g = .init(a, sink), .read = switch (c.entry.format) {
                .chat => .{ .chat = .{} },
                .messages => .{ .messages = .{} },
                .responses => .{ .responses = .{} },
            } };
            r.about = (convo.system.len + o.tools.len + weight(convo)) * 10 / 36;
            r.ev = .init(gpa);
            defer r.ev.deinit();
            r.g.ev = r.ev.allocator();
            r.g.ratio = &c.ratio;
            r.g.search = .{ .convo = convo, .count = o.sources, .io = c.io };
            if (part) |*x| try x.into(&r.g, &r.read.messages);
            r.g.ev = r.ev.allocator();
            r.g.raw = c.entry.format == .chat; // (as far as one can tell: some send a summary here, too)
            const sent: Sent = .{ .a = a, .want = &want };
            way = .silent;
            const res = c.wire.go(a, .{
                .url = try std.mem.concat(a, u8, &.{ c.entry.url, switch (c.entry.format) {
                    inline else => |f| Form(f).path,
                } }),
                .headers = try inChat(a, try headers(a, &c.entry, key), &c.entry, o.chat),
                .fill = .{ .ctx = &sent, .f = Sent.fill },
                .stop = stop,
                .beat_ms = if (c.entry.beats) beat_ms else 0,
                .quiet_ms = if (c.entry.beats) 300_000 else 600_000,
                .far = c.distant(),
                .way = &way,
            }, &r);
            var f: Fault = .{ .kind = .unended };
            if (res) |_| {
                if (r.h.status == 200) try r.unstreamed();
                if (r.h.status != 200) {
                    f = try fault_zig.of(a, r.h.status, r.all.items, .{ .wait_s = r.h.retry_s, .again = r.h.again });
                } else if (r.g.fault) |x| {
                    f = x;
                } else if (r.g.done and r.g.end == .pause and !halts and (if (part) |*x| x.n else 0) < pause.most) {
                    part = try .of(part, &r.g, &r.read.messages, if (c.entry.plan) 0 else c.model.cost(r.g.use), r.g.use.allowance orelse 0, t0, r.first);
                    continue;
                } else if (r.g.done) return c.whole(gpa, &r, t0, false, part) else if (!r.streamed and fault_zig.page(r.all.items) != null) f = try fault_zig.of(a, 200, r.all.items, .{});
            } else |e| switch (e) {
                error.Interrupted => return c.whole(gpa, &r, t0, true, part),
                error.BrokenOff, error.Unreachable, error.Timeout => f = r.g.fault orelse .{ .kind = if (r.g.begun()) .unended else .line, .final = e == error.Timeout and !r.g.begun() },
                error.NotSafe => {
                    // (std says the same of a line that broke in the middle of the handshake: on a Wi-Fi that happens)
                    if (unsafe == 3) return said.set(.line, "No safe connection to {s} could be made, four times in a row: its certificate, or this computer's list of them. /retry asks again.", .{table.host(c.entry.url)});
                    unsafe += 1;
                    try c.wait(a, sink, "could not be reached safely", 2 * unsafe - 1);
                    continue;
                },
                error.BadAddress => return said.set(.line, "{s} is not an address.", .{c.entry.url}),
                else => return e,
            }
            const special = if (c.passed()) ollama.trouble(&f) else null;
            if (special) |x| f.kind = x[0];
            // it said no, or gave up on the way
            if (r.g.begun()) r.g.use.out = @max(r.g.use.out, r.g.wrote()); // (it counts what it wrote at the end only, and takes money for all of it)
            if (!c.entry.plan) said.cost += c.model.cost(r.g.use);
            const begun = r.g.begun();
            if (!begun and f.status == 400 and @import("../formats/as_messages.zig").untitled(&c.entry, f.say)) continue;
            if (!begun and f.status == 400 and own_search.refused(own_search.way(&c.entry, &c.model, o.search), f.say)) continue;
            if (begun or f.kind.passes() == false) if (part) |x| { // all of it is asked for again, or nothing more is
                said.cost += x.cost;
                part = null;
                halts = f.status == 400;
                if (halts) continue;
            };
            if (!begun and f.status == 400 and (f.kind == .input or f.kind == .unknown) and o.bare.* < convo.msgs.items.len and carries(t)) { // perhaps its own thinking, after a change to what came before it
                o.bare.* = convo.msgs.items.len;
                continue;
            }
            if (!begun and f.status == 401 and c.signs() and !fresh_key) {
                fresh_key = true;
                stale = true;
                continue;
            }
            stale = false;
            // (no call of a reply that is not whole has run)
            const broken = begun or f.kind == .unended;
            const line = !broken and f.kind == .line;
            const n = if (broken) &cut else if (line) &lost else &busy;
            const s = f.wait_s orelse if (broken) @as(u64, 1) + 2 * n.* else if (line) ([_]u64{ 2, 4, 8, 15 })[@min(n.*, 3)] else ([_]u64{ 2, 5, 10, 20, 30, 30 })[@min(n.*, 5)];
            gone = if (line) gone + s + @as(u64, @intCast(@max(0, @divTrunc(std.Io.Clock.awake.now(c.io).nanoseconds - t0, std.time.ns_per_s)))) else 0;
            const most: usize = if (line and (c.distant() or special != null)) (if (gone <= patience) n.* + 1 else 0) else if (broken or line) (if (c.far()) cuts else 1) else tries - 1;
            if (f.kind.passes() and !f.final and n.* < most and s <= longest_wait and (!begun or sink.again != null)) {
                n.* += 1;
                if (begun) try sink.again.?(sink.ctx, turn.broke);
                if (f.kind == .often or f.kind == .busy) c.pauses(a, &f, key, &hold, s);
                // (who is behind the provider is named where they said it: OpenRouter only passes that on)
                const from = if ((f.kind == .often or f.kind == .busy) and f.from.len > 0 and f.from.len < 40 and !std.ascii.eqlIgnoreCase(f.from, c.speaker())) f.from else "";
                try c.waitFor(a, sink, if (from.len > 0) try std.fmt.allocPrint(a, "{f} (through {s})", .{ @import("../../terminal_chat/screen/text.zig").safe(from), c.speaker() }) else c.speaker(), switch (f.kind) {
                    .often => "wants a pause",
                    .busy => "is busy",
                    .line => switch (way) {
                        .network => "cannot be reached: there is no network",
                        .name => "is not found. Is there a network?",
                        .silent, .refused => "does not answer",
                    },
                    else => if (begun) "broke off" else "sent nothing",
                }, @max(1, s));
                continue;
            }
            return c.tell(a, said, f, way, key, begun, &hold, busy + cut + lost);
        }
    }

    /// The whole reply on the gpa.
    fn whole(c: *const Conn, gpa: Allocator, r: *Run, t0_: i96, broken: bool, part: ?pause.Part) !turn.Reply {
        const g = &r.g;
        try g.flush();
        if (!g.done) g.use.out = @max(g.use.out, g.wrote()) // (as above)
        else if (!broken and g.use.out > 0) g.teach(@constCast(&c.ratio));
        const now = std.Io.Clock.awake.now(c.io).nanoseconds;
        const t0 = if (part) |x| x.t0 else t0_;
        const first = if (part != null and part.?.first != 0) part.?.first else if (r.first == 0) now else r.first;
        const cut = broken or g.end == .length or g.end == .full or g.end == .pause;
        var s: turn.Stats = .{
            .prompt = if (g.use.all() > 0) g.use.once() else r.about,
            .reused = g.use.read - @min(g.use.again, g.use.read),
            .written = g.use.write,
            .hour = g.use.hour > 0,
            .tokens = if (g.use.out > 0) g.use.out else g.wrote(),
            .prefill_ns = @intCast(@max(0, first - t0)),
            .ttft_ns = @intCast(@max(0, first - t0)),
            .decode_ns = @intCast(@max(0, now - first)),
            .limit = c.room(),
            .max = c.model.out,
            .interrupted = broken,
            .truncated = !broken and cut,
            .context_full = g.end == .full,
            .cost = if (c.entry.plan) 0 else c.model.cost(g.use),
            .allowance = g.use.allowance orelse 0,
        };
        s.context = s.prompt + s.tokens;
        if (part) |x| {
            s.tokens += x.out;
            s.cost += x.cost;
            s.allowance += x.allowance;
        }
        const calls = if (cut) &.{} else try own(gpa, g);
        errdefer {
            for (calls) |x| for ([_][]const u8{ x.id, x.name, x.args }) |y| gpa.free(y);
            gpa.free(calls);
        }
        if (!cut) switch (r.read) {
            inline else => |*x| try x.finish(g),
        };
        const text = try gpa.dupe(u8, g.text.items);
        errdefer gpa.free(text);
        const think = try gpa.dupe(u8, g.think.items);
        errdefer gpa.free(think);
        const proof = try gpa.dupe(u8, g.proof.written());
        errdefer gpa.free(proof);
        return .{ .text = text, .reasoning = think, .stats = s, .calls = calls, .by = c.by, .proof = proof, .searched = try g.search.json(gpa) };
    }

    fn own(gpa: Allocator, g: *Got) ![]const CallOf {
        var out: std.ArrayList(CallOf) = .empty;
        errdefer {
            for (out.items) |x| for ([_][]const u8{ x.id, x.name, x.args }) |y| gpa.free(y);
            out.deinit(gpa);
        }
        for (g.parts.items, 0..) |p, i| {
            if (p.name.len == 0) continue;
            try out.ensureUnusedCapacity(gpa, 1);
            const id = if (p.id.len > 0) try gpa.dupe(u8, p.id) else try std.fmt.allocPrint(gpa, "call_{d}", .{i});
            errdefer gpa.free(id);
            const spare = std.mem.eql(u8, p.name, own_search.spare);
            if (spare) own_search.stepsIn();
            const name = try gpa.dupe(u8, if (spare) "web_search" else p.name);
            errdefer gpa.free(name);
            out.appendAssumeCapacity(.{ .id = id, .name = name, .args = try gpa.dupe(u8, if (p.args.items.len > 0) @import("../../../server/api/formats/json_deep.zig").arguments(p.args.items) else "{}") });
        }
        return out.toOwnedSlice(gpa);
    }

    /// Seconds, counted down in the live line, until the user breaks in.
    fn wait(c: *const Conn, a: Allocator, sink: turn.Sink, why: []const u8, s: u64) !void {
        return c.waitFor(a, sink, c.speaker(), why, s);
    }

    fn waitFor(c: *const Conn, a: Allocator, sink: turn.Sink, who: []const u8, why: []const u8, s: u64) !void {
        const end = wire.ms(c.io) + @as(i64, @intCast(s)) * pause_ms;
        var said: i64 = 0;
        while (wire.ms(c.io) < end) {
            if (sink.stop(sink.ctx)) return error.Interrupted;
            const left = if (said == 0) @as(i64, @intCast(s)) else @divTrunc(end - wire.ms(c.io) + pause_ms - 1, pause_ms);
            if (left != said) if (sink.tool_start) |f| try f(sink.ctx, try std.fmt.allocPrint(a, "{s} {s}{s} Trying again in {d} s", .{ who, why, if (std.mem.endsWith(u8, why, "?")) "" else ".", left }));
            said = left;
            std.Io.sleep(c.io, .fromMilliseconds(@min(50, @max(1, end - wire.ms(c.io)))), .awake) catch return error.Interrupted;
        }
        if (sink.waits) |f| f(sink.ctx, c.speaker());
    }

    /// One line in the user's own log. Nothing of the chat is in it, and no login.
    fn pauses(c: *const Conn, a: Allocator, f: *const Fault, key: []const u8, hold: *const Hold, s: u64) void {
        if (c.log.len == 0) return;
        const say = if (key.len > 0) std.mem.replaceOwned(u8, a, f.say, key, "(the key)") catch return else f.say;
        pauses_zig.add(a, c.io, c.log, .{ .by = c.by, .from = f.from, .status = f.status, .word = f.word, .say = hold.clean(a, say) catch return, .seconds = s, .asked = f.wait_s != null });
    }

    /// What the user reads of it, and what they can do.
    fn tell(c: *const Conn, a: Allocator, said: *Said, f: Fault, way: wire.Way, key: []const u8, begun: bool, hold: *const Hold, asked: usize) error{ Server, OutOfMemory } {
        const who = c.speaker();
        const what = c.model.label();
        const credit = if (c.entry.credit.len > 0) c.entry.credit else table.host(c.entry.url);
        said.begun = begun;
        // its own words, one line, and never a login in them
        var own_words = try a.dupe(u8, std.mem.trim(u8, f.say, " \r\n\t"));
        for (own_words) |*b| if (b.* < 0x20 or b.* == 0x7f) {
            b.* = ' ';
        };
        if (key.len > 0) own_words = try std.mem.replaceOwned(u8, a, own_words, key, "(the key)");
        const clean = try hold.clean(a, own_words);
        const short = @import("../../terminal_chat/screen/text.zig").completePrefix(clean[0..@min(clean.len, 300)]);
        const speaks = if (f.from.len > 0) f.from else who;
        if (f.kind == .page) {
            if (short.len > 0) said.m = Said.put(&said.own, "The page is called \"{s}\".", .{short});
        } else if (short.len > 0) {
            said.m = Said.put(&said.own, "{s} says: {s}{s}", .{ speaks, short, if (short.len < clean.len) "..." else "" });
        } else if (f.word.len > 0 and f.kind != .refused) {
            said.m = Said.put(&said.own, "{s} calls it \"{s}\".", .{ speaks, f.word });
        }
        if (c.passed() and !begun) if (ollama.trouble(&f)) |x| {
            if (x[0] == .key) said.m = 0; // (its own word is "unauthorized")
            return said.set(x[0], "{s}", .{x[1]});
        };
        switch (f.kind) {
            .refused => {
                if (short.len == 0) said.m = if (f.why.len > 0) Said.put(&said.own, "The reason {s} gives: {s}.", .{ speaks, try std.mem.replaceOwned(u8, a, f.why, "_", " ") }) else Said.put(&said.own, "{s} gives no reason.", .{speaks});
                const by = if (f.from.len > 0 and !std.mem.eql(u8, f.from, who)) try std.fmt.allocPrint(a, "{s}'s safety system (asked through {s})", .{ f.from, who }) else try std.fmt.allocPrint(a, "{s}'s safety system", .{who});
                return if (begun) said.set(.refused, "{s} stopped this answer in the middle: it is not finished.", .{by}) else said.set(.refused, "{s} stopped this before an answer.", .{by});
            },
            .key => {
                if (c.entry.plan and std.mem.indexOf(u8, f.word, "not_eligible") != null) return said.set(.key, "ChatGPT does not let this account use its plan in other programs. /providers has other ways.", .{});
                if (c.signs()) return if (f.status == 403) said.set(.key, "{s} does not allow this with your sign-in. /providers has other ways.", .{who}) else said.set(.key, "{s} wants you to sign in again: /providers", .{who});
                if (key.len == 0) return said.set(.key, "{s} wants a key: /providers sets one.", .{who});
                return if (f.status == 403) said.set(.key, "{s} does not let this key use {s}. /providers sets another key, /model picks another model.", .{ who, what }) else said.set(.key, "{s} does not take this key. /providers sets a new one.", .{who});
            },
            .credit => {
                if (c.entry.plan) return said.set(.credit, "Your ChatGPT plan, or its part for Zinc, is used up for now. /model picks another model, the plan's use is shown here: {s}", .{credit});
                return if (std.ascii.findIgnoreCase(f.word, "limit") != null or std.ascii.findIgnoreCase(f.word, "budget") != null) said.set(.credit, "A limit for spending at {s} is reached. /model picks another model, the limit is changed here: {s}", .{ who, credit }) else said.set(.credit, "There is no credit left at {s}. /model picks another model, credit is added here: {s}", .{ who, credit });
            },
            .often => return if (f.wait_s != null and f.wait_s.? > longest_wait) said.set(.often, "{s} wants a pause of {d} minutes. /model picks another model meanwhile.", .{ who, f.wait_s.? / 60 + 1 }) else said.set(.often, "{s} is asked too often. Wait a little, then /retry.", .{who}),
            .busy => return said.set(.busy, "{s} is overloaded or down{s}. /retry asks again, /model picks another model.", .{ who, try times(a, asked) }),
            .long => return said.set(.long, "This chat is longer than {s} takes. /compact makes room, /clear starts a new one.", .{what}),
            .model => return said.set(.model, "{s} has no {s}, or not for you. /model picks another one.", .{ who, what }),
            .input => return said.set(.input, "{s} does not take something in this request. /model picks another model.", .{who}),
            .line => return if (c.distant() and (way == .network or way == .name)) said.set(.line, "{s} {s}{s}. /retry goes on.", .{ who, if (way == .network) "cannot be reached: there is no network" else "is not found: either there is no network, or its address is wrong: ", if (way == .network) "" else table.host(c.entry.url) }) else said.set(.line, "{s} does not answer{s}{s}{s}", .{ who, if (c.entry.sign_in == .address) "" else " at ", if (c.entry.sign_in == .address) "" else table.host(c.entry.url), if (!c.distant()) ". Is it running?" else if (f.final) ". Is there a network? /retry asks again." else ", for five minutes now. Is there a network? /retry goes on." }),
            .unended => return if (begun) said.set(.unended, "The answer broke off in the middle{s}: it is not finished. /retry asks again.", .{try times(a, asked)}) else said.set(.unended, "{s} sent no answer{s}. /retry asks again.", .{ who, try times(a, asked) }),
            .page => {
                const change = if (c.entry.sign_in == .address) " /providers changes the address." else "";
                if (f.status >= 300 and f.status < 400) return said.set(.page, "{s} sends Zinc to another address, where it does not go with your chat and key. A network that wants you to sign in does the same. /retry asks again.{s}", .{ table.host(c.entry.url), change });
                return said.set(.page, "A web page came back instead of an answer from {s}: from a proxy, a firewall or the sign-in of this network. Open a page in your browser to see it, then /retry.{s}", .{ who, change });
            },
            .unknown => {
                if (f.status == 0) return said.set(.unknown, "{s} sent an error that Zinc does not know. /retry asks again.", .{who});
                return said.set(.unknown, "{s} sent an error that Zinc does not know ({d}). /retry asks again.", .{ who, f.status });
            },
        }
    }
};

/// ", also the third time"
fn times(a: Allocator, again: usize) ![]const u8 {
    return switch (again) {
        0 => "",
        1 => ", also the second time",
        2 => ", also the third time",
        else => |n| std.fmt.allocPrint(a, ", also after {d} tries", .{n + 1}),
    };
}

fn weight(c: *const Convo) usize {
    var n: usize = 0;
    for (c.msgs.items) |*m| n += m.sentTo(true).len;
    return n;
}

fn reason(e: anyerror) []const u8 {
    return switch (e) {
        error.Unreachable, error.BrokenOff, error.Timeout => "no answer",
        else => @errorName(e),
    };
}

/// Whether any thinking goes back with the request.
fn carries(t: prep.Talk) bool {
    for (t.items) |x| if (x == .model and x.model.proof.len > 0) return true;
    return false;
}

/// The user broke in before anything was sent.
pub fn stopped(gpa: Allocator) !turn.Reply {
    return .{ .text = try gpa.dupe(u8, ""), .reasoning = try gpa.dupe(u8, ""), .stats = .{ .interrupted = true } };
}

/// Who asks, for OpenRouter's list of apps (openrouter.ai/docs/app-attribution). The program's name
/// and page, nothing of the user's. The page is what an app is known by there: do not change it.
const app = [_]std.http.Header{
    .{ .name = "HTTP-Referer", .value = "https://github.com/bybrooklyn/Zinc" },
    .{ .name = "X-OpenRouter-Title", .value = "Zinc" },
    .{ .name = "X-OpenRouter-Categories", .value = "cli-agent" },
};

pub fn headers(a: Allocator, e: *const table.Entry, key: []const u8) ![]const std.http.Header {
    var out: std.ArrayList(std.http.Header) = .empty;
    if (e.format == .messages) {
        try out.append(a, .{ .name = "anthropic-version", .value = @import("../formats/as_messages.zig").version });
        if (@import("../formats/as_messages.zig").own(e)) try out.append(a, .{ .name = "anthropic-beta", .value = @import("../formats/as_messages.zig").betas });
        if (key.len > 0) try out.append(a, .{ .name = "x-api-key", .value = key });
    } else if (key.len > 0) try out.append(a, .{ .name = "Authorization", .value = try std.mem.concat(a, u8, &.{ "Bearer ", key }) });
    try out.append(a, .{ .name = "Accept", .value = "text/event-stream, application/json" });
    if (std.mem.startsWith(u8, e.url, "https://openrouter.ai/")) try out.appendSlice(a, &app);
    return out.items;
}

/// `h`, and for OpenCode the conversation's id.
fn inChat(a: Allocator, h: []const std.http.Header, e: *const table.Entry, chat: []const u8) ![]const std.http.Header {
    if (chat.len == 0 or !table.opencode(e.url)) return h;
    return std.mem.concat(a, std.http.Header, &.{ h, &.{.{ .name = "x-opencode-session", .value = chat }} });
}

fn Form(comptime f: table.Format) type {
    return switch (f) {
        .chat => @import("../formats/as_chat.zig"),
        .messages => @import("../formats/as_messages.zig"),
        .responses => @import("../formats/as_responses.zig"),
    };
}

/// The request, written straight into the connection.
const Sent = struct {
    a: Allocator,
    want: *const Want,

    fn fill(ctx: *const anyopaque, w: *std.Io.Writer) anyerror!void {
        const s: *const Sent = @ptrCast(@alignCast(ctx));
        switch (s.want.entry.format) {
            inline else => |f| try Form(f).send(s.a, w, s.want),
        }
    }
};

/// The answer to one request on its way through its format.
const Run = struct {
    a: Allocator,
    io: std.Io,
    g: Got,
    ev: std.heap.ArenaAllocator = undefined, // one event's
    h: wire.Head = .{},
    all: std.ArrayList(u8) = .empty, // an error's body, or the beginning of any
    streamed: bool = false, // events came
    events: wire.Events = .{},
    first: i96 = 0, // when its first word came
    about: usize = 0, // tokens of the request, roughly, for when nobody counts them
    read: union(table.Format) { chat: Form(.chat).Reader, messages: Form(.messages).Reader, responses: Form(.responses).Reader },

    pub fn head(r: *Run, h: wire.Head) !void {
        r.h = h;
    }

    pub fn data(r: *Run, bytes: []const u8) !bool {
        if (r.h.status != 200) {
            if (r.all.items.len < 1 << 20) try r.all.appendSlice(r.a, bytes);
            return false;
        }
        if (!r.streamed and r.all.items.len < 1 << 20) try r.all.appendSlice(r.a, bytes);
        return r.events.feed(r.a, bytes, r);
    }

    /// Good by its status, but no stream: an error in JSON, or the whole answer in one piece.
    fn unstreamed(r: *Run) !void {
        if (!r.streamed and !r.g.done) if (got_zig.parse(r.a, r.all.items) != null) {
            _ = try r.event(r.all.items);
        };
    }

    pub fn event(r: *Run, d: []const u8) !bool {
        r.streamed = true;
        defer _ = r.ev.reset(.retain_capacity);
        const end = switch (r.read) {
            inline else => |*x| try x.event(&r.g, d),
        };
        if (r.first == 0 and r.g.begun()) r.first = std.Io.Clock.awake.now(r.io).nanoseconds;
        return end;
    }
};

test {
    _ = @import("conn_test.zig");
    _ = @import("wire_test.zig");
    _ = @import("pool.zig");
    _ = @import("../formats/own_search_test.zig");
    _ = @import("../models/models.zig");
    _ = @import("../models/ollama.zig");
    _ = @import("../../../server/api/formats/json_deep.zig");
    _ = @import("../sign_in/keys.zig");
    _ = @import("../models/store.zig");
    _ = @import("../models/shared.zig");
    _ = @import("../sign_in/oauth.zig");
    _ = @import("../sign_in/openrouter.zig");
    _ = @import("../sign_in/chatgpt.zig");
    _ = @import("../formats/quota.zig");
}

test "a conversation's id goes to OpenCode and to nobody else" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const h = try inChat(a, &.{}, table.find("opencode-go").?, "chat-1");
    try std.testing.expect(h.len == 1 and std.mem.eql(u8, h[0].name, "x-opencode-session") and std.mem.eql(u8, h[0].value, "chat-1"));
    try std.testing.expectEqual(0, (try inChat(a, &.{}, table.find("openai").?, "chat-1")).len);
}

test "openrouter is told the app's name, nobody else is" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const has = struct {
        fn referer(h: []const std.http.Header) bool {
            for (h) |x| if (std.mem.eql(u8, x.name, "HTTP-Referer")) return true;
            return false;
        }
    };
    try t.expect(has.referer(try headers(ar.allocator(), table.find("openrouter").?, "k")));
    try t.expect(!has.referer(try headers(ar.allocator(), table.find("openai").?, "k")));
}
