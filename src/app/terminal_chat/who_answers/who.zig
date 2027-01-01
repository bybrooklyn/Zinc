//! Who answers in this chat: Zinc's own server, or a model of a provider the user connected
//! (src/app/other_ai_providers). One of these stands behind the chat and all the copies of its Remote,
//! so a change of model reaches the side question and the subagents, too. It also counts what
//! was spent.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const Allocator = std.mem.Allocator;
const Remote = @import("remote.zig").Remote;
const Coder = @import("../coding/coder.zig").Coder;
const turn = @import("../turn.zig");
const table = @import("../../other_ai_providers/models/table.zig");
const ollama = @import("../../other_ai_providers/models/ollama.zig");
const conn = @import("../../other_ai_providers/connection/conn.zig");
const Conn = conn.Conn;
const Model = @import("../../other_ai_providers/models/model.zig").Model;
const Keys = @import("../../other_ai_providers/sign_in/keys.zig").Keys;
const wire = @import("../../other_ai_providers/connection/wire.zig");
const store = @import("../../other_ai_providers/models/store.zig");
const chatgpt = @import("../../other_ai_providers/sign_in/chatgpt.zig");
const web_here = @import("../coding/web_here.zig");
const advice = @import("../subagents/advice.zig");
const other_pc = @import("other_pc.zig");
const Result = @import("../../../agent_tools/tool.zig").Result;

/// What a subagent's `model` calls Zinc's own.
pub const zinc = "zinc";
/// To the model that asked, when the user said no or nobody is there to say yes.
pub const not_allowed = "The user has not allowed Zinc to ask other models. ";

pub const Who = struct {
    ar: std.heap.ArenaAllocator, // for as long as the chat: a reply may still use what was dropped
    pen: ?*@import("../../../operating_systems/pen.zig").Pen = null, // the chat's (Store.pen): it writes what was spent
    io: std.Io,
    data: []const u8, // ~/.zinc
    root: []const u8 = "", // the project
    s: store.Store = undefined,
    keys: Keys = undefined,
    wire: wire.Wire,
    plan: ?*chatgpt.Holder = null,
    made: std.ArrayList(Made) = .empty,
    mu: std.Io.Mutex = .init,
    now: std.atomic.Value(?*const Conn) = .init(null), // null: Zinc's own server
    zinc: bool = false, // there is one
    fixed: bool = false, // --use: the chat that goes on now does not bring its own model
    installed: bool = false, // its model is on this computer: it can be started (chat.zig)
    local: bool = false, // the same, whatever computer has it now (other_pc.zig)
    tunnel: ?*@import("../../remote_ssh/tunnel.zig").Tunnel = null, // the way to the one that has it
    why: []const u8 = "", // what is wrong with that way; or why Zinc's own model did not start here (chat.zig)
    small: bool = false, // this computer has little memory for it
    near: bool = true, // look for other model servers on this computer (tests do not)
    found_keys: bool = true, // mark providers whose key is in the environment (tests do not)
    begin: ?[]const u8 = null, // the model a chat starts with, when it is not Zinc's (chat.zig)
    steps_in: bool = false, // it was not chosen: Zinc's own is not on this computer
    home: struct { n_ctx: usize = 0, card_ctx: usize = 0, vision: bool = false, slots: usize = 0, name: []const u8 = "" } = .{},
    all: Tally = .{},
    nanos: std.atomic.Value(u64) = .init(0), // billionths of a dollar, in this session
    plan_nanos: std.atomic.Value(u64) = .init(0), // dollars of a plan used in this chat, as the provider said (OpenCode Go)
    base: []const u8 = "", // the terminal's own tools, before anything is added
    run_helper: ?[]const u8 = null, // --helper: whom this run may ask, without a question; not saved
    helper_left: usize = std.math.maxInt(usize), // --helper-calls
    web: web_here.Web,
    trouble_buf: [80]u8 = undefined,
    trouble_n: std.atomic.Value(usize) = .init(0),
    trouble_told: std.atomic.Value(bool) = .init(false),
    kept: std.ArrayList(*std.heap.ArenaAllocator) = .empty, // where the lists lie
    lists: std.ArrayList(List) = .empty, // each provider's models, as asked in this session
    catalogue: []const u8 = @import("../../other_ai_providers/models/models.zig").catalogue, // (the tests have their own)
    openrouter: []const u8 = @import("../../other_ai_providers/sign_in/openrouter.zig").site,

    asked: std.ArrayList(*@import("lists.zig").Asked) = .empty, // providers that are asked for theirs now
    closing: std.atomic.Value(bool) = .init(false),
    cached: @import("../saved_chats/cached.zig").Cached = .{},
    general: ?@import("../../../engine/text_generation/thinking/think_level.zig").Level = null, // how hard the chat thinks, while a model with a setting of its own has it (thinks.zig)

    const List = struct { id: []const u8, models: []const Model };
    /// A key that is looked up with the first request: the keyring may take its time, or ask
    /// for a password, and the start of a chat waits for neither.
    const Late = struct {
        w: *Who,
        id: []const u8,
        key: ?[]const u8 = null,
        mu: std.Io.Mutex = .init,

        fn give(ctx: *anyopaque, _: Allocator, _: bool, stop: ?wire.Stop) anyerror![]const u8 {
            const l: *Late = @ptrCast(@alignCast(ctx));
            while (!l.mu.tryLock()) { // (it is being looked up while the user writes, and may wait for them)
                if (stop) |s| if (s.now()) return error.Interrupted;
                l.w.io.sleep(.fromMilliseconds(10), .awake) catch return error.Interrupted;
            }
            defer l.mu.unlock(l.w.io);
            if (l.key) |k| return k;
            var keys = l.w.keys;
            keys.stop = stop;
            const k = keys.get(l.w.ar.allocator(), l.id);
            if (k == null) if (stop) |s| if (s.now()) return error.Interrupted; // (it was not looked up to the end)
            l.key = k orelse "";
            return l.key.?;
        }
    };

    const Made = struct { name: []const u8, c: *const Conn };

    pub fn init(w: *Who, gpa: Allocator, io: std.Io, data: []const u8) !void {
        w.* = .{ .ar = .init(gpa), .io = io, .data = "", .wire = .init(gpa, io), .web = .{ .pages = .{ .gpa = gpa } } };
        const a = w.ar.allocator();
        w.data = try a.dupe(u8, data);
        w.keys = try .of(a, io, data);
        w.s = .load(a, io, try std.fmt.allocPrint(a, "{s}/providers.json", .{data}));
    }

    /// What Zinc's own model is called, also where it does not run.
    pub fn ownName(w: *const Who) []const u8 {
        return if (w.home.name.len > 0) w.home.name else "Qwen4 35B";
    }

    pub fn listed(w: *const Who, id: []const u8) ?[]const Model {
        for (w.lists.items) |x| if (std.mem.eql(u8, x.id, id)) return x.models;
        return null;
    }

    /// Memory for as long as the chat, for one thread.
    pub fn keepArena(w: *Who) !*std.heap.ArenaAllocator {
        const x = try w.ar.allocator().create(std.heap.ArenaAllocator);
        x.* = .init(w.ar.child_allocator);
        try w.kept.append(w.ar.allocator(), x);
        return x;
    }

    pub fn deinit(w: *Who) void {
        other_pc.close(w);
        if (!@import("lists.zig").end(w)) return; // (one still waits for somebody: the program ends all the same)
        for (w.kept.items) |x| x.deinit();
        w.web.pages.deinit();
        w.wire.deinit();
        w.ar.deinit();
    }

    // ---- models ----

    /// The model "provider/model", ready to answer; null: it is not among those chosen before.
    pub fn conn(w: *Who, name: []const u8) !?*const Conn {
        w.mu.lockUncancelable(w.io);
        defer w.mu.unlock(w.io);
        for (w.made.items) |m| if (std.mem.eql(u8, m.name, name)) return m.c;
        const p = w.s.d.pick(name) orelse return null;
        const from = w.s.d.provider(p.provider).?;
        const a = w.ar.allocator();
        const c = try a.create(Conn);
        c.* = .{ .io = w.io, .wire = &w.wire, .entry = try @import("../../other_ai_providers/models/table.zig").speaking(a, from.entry(), p.model.speaks), .model = p.model, .by = try a.dupe(u8, name), .root = w.root, .log = try std.fmt.allocPrint(a, "{s}/pauses.log", .{w.data}), .allowed = from.passes, .ratio = .of(p.model.id) };
        switch (from.key) {
            .none => {},
            .stored => {
                const l = try a.create(Late);
                l.* = .{ .w = w, .id = try a.dupe(u8, from.id) };
                c.keyer = .{ .renews = false, .ctx = l, .f = Late.give };
            },
            .env => c.key = envKey(&c.entry) orelse "",
            .sign_in => c.keyer = (try w.holder()).keyer(),
        }
        try w.made.append(a, .{ .name = c.by, .c = c });
        return c;
    }

    /// The ChatGPT session's keeper.
    pub fn holder(w: *Who) !*chatgpt.Holder {
        if (w.plan) |h| return h;
        const a = w.ar.allocator();
        const h = try a.create(chatgpt.Holder);
        h.* = .{ .a = a, .io = w.io, .wire = &w.wire, .keys = w.keys, .lock_file = try std.fmt.allocPrint(a, "{s}/chatgpt.lock", .{w.data}) };
        w.plan = h;
        return h;
    }

    /// Its key or its address changed: what stands ready for it is made anew.
    pub fn forget(w: *Who, provider: []const u8) void {
        var n: usize = 0;
        for (w.made.items) |m| if (!(std.mem.startsWith(u8, m.name, provider) and m.name.len > provider.len and m.name[provider.len] == '/')) {
            w.made.items[n] = m;
            n += 1;
        };
        w.made.items.len = n;
        if (w.plan) |h| if (std.mem.eql(u8, provider, h.id)) {
            h.now = null;
        };
    }

    pub fn unlist(w: *Who, provider: []const u8) void {
        for (w.lists.items, 0..) |x, i| if (std.mem.eql(u8, x.id, provider)) {
            _ = w.lists.swapRemove(i);
            return;
        };
    }

    /// Whether Zinc's server answers by now; then `r` can use it.
    pub fn look(w: *Who, r: *Remote) !bool {
        const running = @import("../../commands/server/running.zig");
        const a = w.ar.allocator();
        if (other_pc.on(w)) return other_pc.look(w, r);
        const t = running.target(w.io, a, std.fs.path.dirname(w.data) orelse return false);
        if (running.probe(a, t.port) == null) return false;
        @import("../permissions/here.zig").at(w.io, t.port);
        const x = Remote.init(r.gpa, a, t.port, t.key) catch return false;
        r.port = x.port;
        r.key = x.key;
        r.model_path = x.model_path;
        other_pc.suit(w, r);
        if (r.params.given == 0) r.params = x.params;
        w.found(&x, try @import("../../commands/chat/chat.zig").modelLabel(a, t.port, x.model_path));
        return true;
    }

    /// Zinc's server is there, of this size.
    pub fn found(w: *Who, r: *const Remote, name: []const u8) void {
        w.zinc = true;
        w.home = .{ .n_ctx = r.n_ctx, .card_ctx = r.card_ctx, .vision = r.vision, .slots = r.slots, .name = name };
    }

    /// `name` answers from now on (null: Zinc's own model); it is remembered for the next start.
    pub fn use(w: *Who, r: *Remote, name: ?[]const u8) !void {
        const c: ?*const Conn = if (name) |n| try w.conn(n) orelse return error.NoModel else null;
        w.s.d.main = if (c) |x| x.by else null;
        try w.s.save();
        w.answers(r, c);
    }

    pub fn answers(w: *Who, r: *Remote, c: ?*const Conn) void {
        r.settle(0, null); // (Zinc's server may be reading ahead)
        w.now.store(c, .release);
        r.moved = true;
        w.fit(r, c);
    }

    /// The sizes of `c` in `r`; null: those of Zinc's server.
    pub fn fit(w: *const Who, r: *Remote, c: ?*const Conn) void {
        r.bare = 0;
        r.n_ctx = if (c) |x| x.room() else w.home.n_ctx;
        r.card_ctx = if (c == null) w.home.card_ctx else 0;
        r.vision = if (c) |x| x.model.eyes else w.home.vision;
        r.slots = if (c == null) w.home.slots else 5; // (as many at once as anyone allows)
    }

    /// The name on screen of whoever answers.
    pub fn label(w: *const Who) []const u8 {
        return if (w.now.load(.acquire)) |c| c.model.label() else w.home.name;
    }

    /// Who helps Zinc's own model: the one the user chose for it, else the last one used that is
    /// not on this computer.
    pub fn helps(w: *const Who) ?*const store.Pick {
        const d = &w.s.d;
        if (w.run_helper) |n| return d.pick(n);
        if (d.pick(d.helper)) |p| return p;
        for (d.used) |*p| if (d.provider(p.provider)) |x| {
            const e = x.entry();
            if (!ollama.away(&e, &p.model) or (ollama.passed(&e, &p.model).len > 0 and !x.passes)) continue; // (a yes is needed for the second)
            for ([_]?[]const u8{ d.subs, d.subs_own }) |n| {
                if (n != null and store.named(p, n.?)) break; // (it was picked for something else)
            } else return p;
        };
        return null;
    }

    /// The model that the user set for subagents (/model), while this one answers. What is set for the
    /// chats with a provider's model does not hold for those with Zinc's own: they cost nothing and
    /// leave this computer only when the user says so there.
    pub fn subagents(w: *Who) !@import("../subagents/sub_model.zig").As {
        const now = w.now.load(.acquire);
        const n = (if (now == null) w.s.d.subs_own else w.s.d.subs) orelse return .same;
        if (std.mem.eql(u8, n, zinc)) return if (now != null and w.zinc) .own else .same;
        const c = try w.conn(n) orelse return .same;
        return if (c == now) .same else .{ .other = c };
    }

    /// The same, ready to answer; null: nobody, or it answers in the chat itself.
    pub fn helper(w: *Who) ?*const Conn {
        const p = w.helps() orelse return null;
        var b: [300]u8 = undefined;
        const c = (w.conn(std.fmt.bufPrint(&b, "{s}/{s}", .{ p.provider, p.model.id }) catch return null) catch return null) orelse return null;
        return if (w.now.load(.acquire) == c) null else c;
    }

    /// Who can step in where Zinc's own model cannot run.
    pub fn fallback(w: *const Who) ?[]const u8 {
        const d = &w.s.d;
        if (w.helps()) |p| return std.fmt.allocPrint(w.s.a, "{s}/{s}", .{ p.provider, p.model.id }) catch null;
        for (d.used) |*p| if (d.provider(p.provider) != null) return std.fmt.allocPrint(w.s.a, "{s}/{s}", .{ p.provider, p.model.id }) catch null;
        return null;
    }

    // ---- money ----

    /// The tokens of every reply of this program, its subagents' too: -p says them at its end.
    pub const Tally = struct {
        n: [5]std.atomic.Value(u64) = @splat(.init(0)),

        pub fn add(t: *Tally, s: @import("../turn.zig").Stats) void {
            for (&t.n, [_]u64{ s.prompt, s.reused, s.written, s.tokens, 1 }) |*x, v| _ = x.fetchAdd(v, .monotonic);
        }

        pub fn sum(t: *const Tally) @import("../headless.zig").Total {
            var v: [5]u64 = undefined;
            for (&t.n, &v) |*x, *y| y.* = x.load(.monotonic);
            return .{ .prompt_tokens = v[0], .cached_tokens = v[1], .cache_write_tokens = v[2], .completion_tokens = v[3], .replies = v[4] };
        }
    };

    /// `by`: "anthropic/claude-x".
    pub fn paid(w: *Who, by: []const u8, chat: []const u8, dollars: f64) void {
        if (!(dollars > 0 and dollars < 1e6)) return;
        _ = w.nanos.fetchAdd(@intFromFloat(dollars * 1e9), .monotonic);
        const spend = @import("spend.zig");
        spend.add(w.ar.child_allocator, w.io, w.pen, w.data, by, chat, dollars, spend.today()) catch {}; // (only a sum less on the Models screen)
    }

    /// A web search at `by` ("serper") cost `dollars`, or could not be paid for (`wrong`).
    pub fn searched(w: *Who, by: []const u8, dollars: f64, wrong: []const u8) void {
        var b: [40]u8 = undefined;
        if (std.fmt.bufPrint(&b, "{s}/search", .{by})) |x| w.paid(x, "", dollars) else |_| {}
        if (wrong.len == 0 or w.trouble_told.swap(true, .acq_rel)) return;
        const n = @min(wrong.len, w.trouble_buf.len);
        @memcpy(w.trouble_buf[0..n], wrong[0..n]);
        w.trouble_n.store(n, .release);
    }

    /// What the user has to put right for their web search, said once; "": nothing.
    pub fn trouble(w: *Who) []const u8 {
        return w.trouble_buf[0..w.trouble_n.swap(0, .acq_rel)];
    }

    /// Dollars of a provider's plan this chat has used, where it says so itself.
    pub fn planAdd(w: *Who, dollars: f64) void {
        if (!(dollars > 0 and dollars < 1e6)) return;
        _ = w.plan_nanos.fetchAdd(@intFromFloat(dollars * 1e9), .monotonic);
    }

    pub fn planSpent(w: *const Who) f64 {
        return @as(f64, @floatFromInt(w.plan_nanos.load(.monotonic))) / 1e9;
    }

    /// A stored chat's plan dollars, as owes is for what it cost.
    pub fn planOwes(w: *Who, dollars: f64) void {
        w.plan_nanos.store(if (dollars > 0 and dollars < 1e6) @intFromFloat(dollars * 1e9) else 0, .monotonic);
    }

    /// What this chat has cost: another chat begins at nothing, a stored one at what it had.
    pub fn owes(w: *Who, dollars: f64) void {
        w.cached.clear();
        w.nanos.store(if (dollars > 0 and dollars < 1e6) @intFromFloat(dollars * 1e9) else 0, .monotonic);
        w.plan_nanos.store(0, .monotonic);
    }

    pub fn spent(w: *const Who) f64 {
        return @as(f64, @floatFromInt(w.nanos.load(.monotonic))) / 1e9;
    }

    /// "$0.42"; "" when nothing costs anything here.
    pub fn bill(w: *const Who, buf: []u8) []const u8 {
        return w.price(buf, w.spent());
    }

    pub fn price(w: *const Who, buf: []u8, d: f64) []const u8 {
        const priced = if (w.now.load(.acquire)) |c| c.model.price != null and !c.entry.plan and c.far() else false;
        if (d == 0 and !priced) return "";
        return money(buf, d);
    }

    /// What the next message costs, when the provider has forgotten the chat (cached.zig).
    pub fn forgotten(w: *const Who, buf: []u8, tokens: usize, cols: usize) []const u8 {
        const c = w.now.load(.acquire) orelse return "";
        return w.cached.notice(buf, c, tokens, wall(w.io), cols);
    }

    /// ms, also those a laptop has slept.
    pub fn wall(io: std.Io) i64 {
        return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
    }

    // ---- tools ----

    /// The tools that go along: `base`, and what other models need or bring. `far`: it is for a
    /// provider's model, which has none of the Zinc server's.
    pub fn tools(w: *Who, a: Allocator, far: bool) ![]const u8 {
        if (w.base.len < 2) return w.base;
        const h = w.helper();
        const asks = h != null and (w.s.d.advice != .no or w.run_helper != null);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, w.base[0 .. w.base.len - 1]);
        if (far) try out.print(a, ",{s}", .{try web_here.json(a)});
        if (asks) try out.print(a, ",{s}", .{try advice.json(a, h.?.model.label())});
        try out.append(a, ']');
        return out.items;
    }

    /// A tool of these; null: it is somebody else's.
    pub fn tool(w: *Who, k: *Coder, a: Allocator, name: []const u8, o: std.json.ObjectMap, sink: turn.Sink) !?Result {
        if (std.mem.eql(u8, name, advice.name)) return try advice.run(w, k, a, o, sink);
        return w.web.tool(w, k, a, name, o, sink);
    }

    /// Whether other models may be asked: the user says so once, and /model changes it.
    pub fn may(w: *Who, a: Allocator, who_: []const u8, sink: turn.Sink) !bool {
        if (w.run_helper != null) return true;
        if (w.s.d.advice != .unasked) return w.s.d.advice == .yes;
        const f = sink.questions orelse return false; // nobody is here: it stays unasked
        const Q = @import("../screen/panel.zig").Question;
        const yes = "Yes, whenever it helps";
        const qs = [_]Q{.{
            .text = try std.fmt.allocPrint(a, "May Zinc ask {s} for help when it is stuck?", .{who_}),
            .note = "You are asked this once. /model changes it.",
            .choices = &.{ .{ .label = yes, .note = "It sends the problem and the pieces of code it picks. Logins that Zinc recognizes are taken out." }, .{ .label = "No, it works alone" } },
            .other = "",
        }};
        const got = try f(sink.ctx, a, &qs) orelse return false;
        w.s.d.advice = if (std.mem.eql(u8, got[0], yes)) .yes else .no;
        w.s.save() catch {};
        return w.s.d.advice == .yes;
    }
};

pub fn envKey(e: *const table.Entry) ?[]const u8 {
    if (e.env.len == 0 or e.env.len > 60) return null;
    var b: [64]u8 = undefined;
    const v = std.mem.span(libc.getenv(std.fmt.bufPrintSentinel(&b, "{s}", .{e.env}, 0) catch return null) orelse return null);
    return @import("../../other_ai_providers/sign_in/keys.zig").tidy(v);
}

/// What the start of a chat has to say about who answers, beyond the name in its first line, in `a`; "": nothing.
pub fn banner(a: Allocator, r: *const Remote) ![]const u8 {
    const w = r.who orelse return "";
    const c = r.far() orelse return if (r.port == 0 and other_pc.on(w)) other_pc.trouble(a, w) else if (r.port == 0 and w.installed and w.why.len > 0) std.mem.concat(a, u8, &.{ w.why, " /model qwen force tries again, or connects another model." }) else a.dupe(u8, if (r.port == 0) "Nobody answers yet: /model connects one." else "");
    const plan = if (c.entry.plan) "It uses your ChatGPT plan: https://chatgpt.com/settings/usage" else "";
    if (!w.steps_in or w.installed) return a.dupe(u8, plan); // (why its own model does not answer is said by chat.zig then)
    return std.fmt.allocPrint(a, "Zinc's own model is not on this computer (zn setup brings it), so {s} answers.{s}{s}", .{ c.model.label(), if (plan.len > 0) " " else "", plan });
}

/// Dollars as people write them, small sums with as many digits as it takes to see something.
pub fn money(buf: []u8, d: f64) []const u8 {
    if (d > 0 and d < 0.00005) return "under $0.0001";
    return (if (d > 0 and d < 0.001) std.fmt.bufPrint(buf, "${d:.4}", .{d}) else if (d > 0 and d < 0.1) std.fmt.bufPrint(buf, "${d:.3}", .{d}) else std.fmt.bufPrint(buf, "${d:.2}", .{d})) catch "";
}

test {
    _ = @import("who_test.zig");
    _ = other_pc;
    _ = @import("../saved_chats/keep_test.zig");
    _ = @import("ollama_test.zig");
    _ = @import("thinks_test.zig");
}
