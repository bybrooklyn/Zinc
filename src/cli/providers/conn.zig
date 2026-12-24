//! One provider's model, ready to answer: a reply in Zinc's own terms (turn.zig) from any of
//! the three formats. Waits and asks again where that helps, and says in plain words what is
//! wrong where it does not. The key never leaves this file but in the request's header.
const std = @import("std");
const turn = @import("../chat/turn.zig");
const Convo = @import("../chat/convo.zig").Convo;
const CallOf = @import("../chat/convo.zig").Call;
const table = @import("table.zig");
const wire = @import("wire.zig");
const prep = @import("prep.zig");
const Hold = @import("hold.zig").Hold;
const got_zig = @import("got.zig");
const Got = got_zig.Got;
const Fault = got_zig.Fault;
const Want = @import("want.zig").Want;
const Model = @import("model.zig").Model;
const SampleParams = @import("../../tok/sampler.zig").SampleParams;
const Level = @import("../../tok/think_level.zig").Level;
const Allocator = std.mem.Allocator;

/// Gives the key for each request, and a new one when that was refused (`stale`).
pub const Keyer = struct {
    renews: bool = true, // false: it is only looked up when it is first needed
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, a: Allocator, stale: bool, stop: ?wire.Stop) anyerror![]const u8,
};

pub const Opts = struct {
    tools: []const u8 = "",
    level: Level = .auto,
    max: usize = 0,
    params: SampleParams = .{},
    seed: ?u64 = null,
    no_calls: bool = false,
    chat: []const u8 = "",
    /// how many messages go without their thinking from now on: it was refused with it once
    bare: *usize,
};

/// What went wrong, for the user.
pub const Said = struct {
    buf: [700]u8 = undefined,
    n: usize = 0,

    pub fn text(s: *const Said) []const u8 {
        return s.buf[0..s.n];
    }

    pub fn set(s: *Said, comptime fmt: []const u8, args: anytype) error{Server} {
        var w: std.Io.Writer = .fixed(&s.buf);
        w.print(fmt, args) catch {};
        s.n = @import("../chat/text.zig").completePrefix(w.buffered()).len;
        return error.Server;
    }
};

pub var pause_ms: i64 = 1000; // a second of waiting; tests shorten it
const tries = 6;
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

    /// Whether what is asked leaves this computer.
    pub fn far(c: *const Conn) bool {
        return !table.here(c.entry.url);
    }

    /// It has a sign-in that can be renewed, not a key.
    fn signs(c: *const Conn) bool {
        return if (c.keyer) |k| k.renews else false;
    }

    pub fn reply(c: *const Conn, gpa: Allocator, convo: *const Convo, o: Opts, sink: turn.Sink, said: *Said) !turn.Reply {
        var ar: std.heap.ArenaAllocator = .init(gpa);
        defer ar.deinit();
        const a = ar.allocator();
        said.n = 0;
        const hold: Hold = if (c.far() and c.root.len > 0) .of(a, c.io, c.root) else .{};
        const stop: wire.Stop = .{ .ctx = sink.ctx, .f = sink.stop };
        var stale = false;
        var fresh_key = false;
        var empty = false;
        var n: usize = 0;
        while (true) : (n += 1) {
            const t = try prep.talk(a, convo, .{ .by = c.by, .bare = o.bare.*, .hold = if (c.far()) &hold else null, .eyes = c.model.eyes });
            const want: Want = .{ .model = &c.model, .entry = &c.entry, .talk = t, .tools = o.tools, .level = o.level, .max = o.max, .params = o.params, .seed = o.seed, .no_calls = o.no_calls, .chat = o.chat };
            const key = if (c.keyer) |k| k.f(k.ctx, a, stale, stop) catch |e| return switch (e) {
                error.Interrupted => stopped(gpa),
                error.SignIn => said.set("{s} wants you to sign in again: /providers", .{c.entry.name}),
                else => said.set("the sign-in at {s} could not be renewed ({s}); /retry asks again", .{ c.entry.name, reason(e) }),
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
            const sent: Sent = .{ .a = a, .want = &want };
            const res = c.wire.go(a, .{
                .url = try std.mem.concat(a, u8, &.{ c.entry.url, switch (c.entry.format) {
                    inline else => |f| Form(f).path,
                } }),
                .headers = try headers(a, &c.entry, key),
                .fill = .{ .ctx = &sent, .f = Sent.fill },
                .stop = stop,
            }, &r);
            if (res) |_| {
                empty = r.h.status == 200 and !r.g.done and r.g.fault == null and !r.g.begun();
                if (empty) r.g.fault = .{ .status = 502, .say = "it sent an empty answer" };
                if (r.h.status == 200 and r.g.fault == null) {
                    if (!r.g.done) return said.set("the reply was cut off in the middle; /retry asks again", .{});
                    return c.whole(gpa, &r, t0, false);
                }
            } else |e| switch (e) {
                error.Interrupted => return c.whole(gpa, &r, t0, true),
                error.BrokenOff, error.Unreachable, error.Timeout => {
                    if (r.g.begun()) return said.set("the reply was cut off in the middle; /retry asks again", .{});
                    if (n < 2 and e != error.Timeout and c.far()) {
                        try c.wait(a, sink, "does not answer", 2 + 3 * n);
                        continue;
                    }
                    return said.set("{s} does not answer{s}{s}{s}", .{ c.entry.name, if (c.entry.sign_in == .address) "" else " at ", if (c.entry.sign_in == .address) "" else table.host(c.entry.url), if (c.far()) ". Is there a network?" else ". Is it running?" });
                },
                error.NotSafe => return said.set("no safe connection to {s} could be made (its certificate, or this computer's list of them)", .{table.host(c.entry.url)}),
                error.BadAddress => return said.set("{s} is not an address", .{c.entry.url}),
                else => return e,
            }
            // it said no, or gave up on the way
            var f = r.g.fault orelse got_zig.faultOf(a, r.h.status, r.all.items);
            if (f.status == 0) f.status = if (r.h.status == 200) statusOf(f) else r.h.status;
            const begun = r.g.begun();
            if (!begun) {
                if (f.status == 400 and o.bare.* < convo.msgs.items.len and carries(t) and !long(f)) { // perhaps its own thinking, after a change to what came before it
                    o.bare.* = convo.msgs.items.len;
                    continue;
                }
                if (f.status == 401 and c.signs() and !fresh_key) {
                    fresh_key = true;
                    stale = true;
                    continue;
                }
                stale = false;
                const s = r.h.retry_s orelse ([_]u64{ 2, 5, 10, 20, 30, 30 })[@min(n, 5)];
                if (n + 1 < @as(usize, if (empty) 3 else tries) and worthWaiting(f) and s <= longest_wait) {
                    try c.wait(a, sink, if (f.status == 429) "wants a pause" else "is busy", @max(1, s));
                    continue;
                }
            }
            return c.tell(a, said, f, key, begun, r.h.retry_s);
        }
    }

    /// The whole reply on the gpa.
    fn whole(c: *const Conn, gpa: Allocator, r: *Run, t0: i96, broken: bool) !turn.Reply {
        const g = &r.g;
        try g.flush();
        const now = std.Io.Clock.awake.now(c.io).nanoseconds;
        const first = if (r.first == 0) now else r.first;
        const cut = broken or g.end == .length or g.end == .full;
        if (g.end == .refused and g.text.items.len == 0) try g.say(try std.fmt.allocPrint(g.a, "{s} declined to answer this.", .{c.model.label()}));
        try g.flush();
        var s: turn.Stats = .{
            .prompt = if (g.use.all() > 0) g.use.all() else r.about,
            .reused = g.use.read,
            .tokens = if (g.use.out > 0) g.use.out else (g.text.items.len + g.think.items.len) / 4,
            .prefill_ns = @intCast(@max(0, first - t0)),
            .ttft_ns = @intCast(@max(0, first - t0)),
            .decode_ns = @intCast(@max(0, now - first)),
            .limit = c.model.ctx,
            .max = c.model.out,
            .interrupted = broken,
            .truncated = !broken and cut,
            .context_full = g.end == .full,
            .cost = if (c.entry.plan) 0 else c.model.cost(g.use),
        };
        s.context = s.prompt + s.tokens;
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
        return .{ .text = text, .reasoning = think, .stats = s, .calls = calls, .by = c.by, .proof = try gpa.dupe(u8, g.proof.written()) };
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
            const name = try gpa.dupe(u8, p.name);
            errdefer gpa.free(name);
            out.appendAssumeCapacity(.{ .id = id, .name = name, .args = try gpa.dupe(u8, if (p.args.items.len > 0) @import("../../sys/json_deep.zig").arguments(p.args.items) else "{}") });
        }
        return out.toOwnedSlice(gpa);
    }

    /// Seconds, told in the live line, until the user breaks in.
    fn wait(c: *const Conn, a: Allocator, sink: turn.Sink, why: []const u8, s: u64) !void {
        if (sink.tool_start) |f| try f(sink.ctx, try std.fmt.allocPrint(a, "{s} {s}. Trying again in {d} s", .{ c.entry.name, why, s }));
        const end = wire.ms(c.io) + @as(i64, @intCast(s)) * pause_ms;
        while (wire.ms(c.io) < end) {
            if (sink.stop(sink.ctx)) return error.Interrupted;
            std.Io.sleep(c.io, .fromMilliseconds(@min(50, @max(1, end - wire.ms(c.io)))), .awake) catch return error.Interrupted;
        }
    }

    fn tell(c: *const Conn, a: Allocator, said: *Said, f: Fault, key: []const u8, begun: bool, retry_s: ?u64) error{ Server, OutOfMemory } {
        const who = c.entry.name;
        // its own words, one line, and never the key in them
        var own_words = try a.dupe(u8, std.mem.trim(u8, f.say, " \r\n\t"));
        for (own_words) |*b| if (b.* < 0x20) {
            b.* = ' ';
        };
        if (key.len > 0) own_words = try std.mem.replaceOwned(u8, a, own_words, key, "(the key)");
        const more = if (own_words.len == 0) "" else try std.fmt.allocPrint(a, " It says: {s}", .{@import("../chat/text.zig").completePrefix(own_words[0..@min(own_words.len, 300)])});
        const credit = if (c.entry.credit.len > 0) c.entry.credit else table.host(c.entry.url);
        if (begun) return said.set("{s} gave up in the middle of the reply; /retry asks again.{s}", .{ who, more });
        if (c.entry.plan and std.mem.indexOf(u8, f.kind, "usage_limit") != null) return said.set("Your ChatGPT plan, or its part for Zinc, is used up for now. See and change it at {s}, or pick another model with /model.", .{credit});
        if (c.entry.plan and std.mem.indexOf(u8, f.kind, "not_eligible") != null) return said.set("ChatGPT does not let this account use its plan in other programs. /providers has other ways.{s}", .{more});
        if (long(f)) return said.set("This conversation is longer than {s} takes. /compact makes room, /clear starts a new one.", .{c.model.label()});
        if (f.status == 402 or spent(f)) return said.set("The credit at {s} is used up: {s}{s}", .{ who, credit, more });
        return switch (f.status) {
            401 => if (c.signs()) said.set("{s} wants you to sign in again: /providers.{s}", .{ who, more }) else if (key.len == 0) said.set("{s} wants a key: /providers sets one.", .{who}) else said.set("{s} does not take this key. /providers sets a new one.{s}", .{ who, more }),
            403 => said.set("{s} does not allow this.{s}", .{ who, more }),
            404 => said.set("{s} has no {s} (any more). /model picks another one.{s}", .{ who, c.model.label(), more }),
            429 => if (retry_s != null and retry_s.? > longest_wait) said.set("{s} wants a pause of {d} minutes. /model picks another one meanwhile.{s}", .{ who, retry_s.? / 60 + 1, more }) else said.set("{s} is asked too often. Wait a little, then /retry.{s}", .{ who, more }),
            413 => said.set("This is more than {s} takes in one request. /compact makes room.{s}", .{ who, more }),
            500...599 => said.set("{s} has trouble at the moment. /retry asks again.{s}", .{ who, more }),
            else => said.set("{s} refused the request ({d}).{s}", .{ who, f.status, more }),
        };
    }
};

/// What a fault inside a stream would have been as an answer of its own.
fn statusOf(f: Fault) u16 {
    if (any(f, &.{ "rate_limit", "usage_limit", "quota" })) return 429;
    if (any(f, &.{"authentication"})) return 401;
    return if (any(f, &.{ "invalid", "context_length", "too long", "unsupported" })) 400 else 503;
}

fn weight(c: *const Convo) usize {
    var n: usize = 0;
    for (c.msgs.items) |*m| n += m.sent().len;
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

fn any(f: Fault, words: []const []const u8) bool {
    for (words) |w| if (std.ascii.findIgnoreCase(f.kind, w) != null or std.ascii.findIgnoreCase(f.say, w) != null) return true;
    return false;
}

fn spent(f: Fault) bool {
    return any(f, &.{ "insufficient_quota", "billing", "insufficient balance", "insufficient credit", "out of credit", "credit balance", "spend cap", "spend limit" });
}

fn long(f: Fault) bool {
    if (f.status != 400 and f.status != 413 and f.status != 0) return false;
    return any(f, &.{ "context_length", "context length", "maximum context", "context window", "prompt is too long", "exceeds the context", "too many tokens" });
}

fn worthWaiting(f: Fault) bool {
    if (spent(f) or any(f, &.{ "usage_limit", "not_eligible" })) return false;
    return switch (f.status) {
        408, 409, 425, 429, 500, 502, 503, 504, 520...530 => true,
        else => false,
    };
}

fn stopped(gpa: Allocator) !turn.Reply {
    return .{ .text = try gpa.dupe(u8, ""), .reasoning = try gpa.dupe(u8, ""), .stats = .{ .interrupted = true } };
}

pub fn headers(a: Allocator, e: *const table.Entry, key: []const u8) ![]const std.http.Header {
    var out: std.ArrayList(std.http.Header) = .empty;
    if (e.format == .messages) {
        try out.append(a, .{ .name = "anthropic-version", .value = @import("as_messages.zig").version });
        if (@import("as_messages.zig").own(e)) try out.append(a, .{ .name = "anthropic-beta", .value = @import("as_messages.zig").titles });
        if (key.len > 0) try out.append(a, .{ .name = "x-api-key", .value = key });
    } else if (key.len > 0) try out.append(a, .{ .name = "Authorization", .value = try std.mem.concat(a, u8, &.{ "Bearer ", key }) });
    try out.append(a, .{ .name = "Accept", .value = "text/event-stream, application/json" });
    return out.items;
}

fn Form(comptime f: table.Format) type {
    return switch (f) {
        .chat => @import("as_chat.zig"),
        .messages => @import("as_messages.zig"),
        .responses => @import("as_responses.zig"),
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
    all: std.ArrayList(u8) = .empty, // an error's body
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
        return r.events.feed(r.a, bytes, r);
    }

    pub fn event(r: *Run, d: []const u8) !bool {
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
    _ = @import("models.zig");
    _ = @import("../../sys/json_deep.zig");
    _ = @import("keys.zig");
    _ = @import("store.zig");
    _ = @import("oauth.zig");
    _ = @import("openrouter.zig");
    _ = @import("chatgpt.zig");
}
