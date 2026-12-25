//! The Models screen, behind /model and /providers: who can answer, grouped by where it runs.
//! A row of a model picks it, a provider's name leads to its key, "Connect another" and "When
//! Qwen gets stuck" go on in the same place and come back here (providers.zig).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Chat = @import("repl.zig").Chat;
const board = @import("board.zig");
const Row = board.Row;
const size = @import("stats.zig").size;
const lists = @import("lists.zig");
const thinks = @import("thinks.zig");
const Group = lists.Group;
const who_zig = @import("who.zig");
const Who = who_zig.Who;
const table = @import("../providers/table.zig");
const list = @import("../providers/models.zig");
const store = @import("../providers/store.zig");
const ollama = @import("../providers/ollama.zig");
const Conn = @import("../providers/conn.zig").Conn;
const Model = @import("../providers/model.zig").Model;
const providers = @import("providers.zig");

pub const Found = struct { provider: []const u8, model: Model };
const in_front = 5; // of a provider's models; the others fold away

pub fn run(c: *Chat, arg: []const u8) !void {
    const w = (if (c.eng == .remote) c.eng.remote.who else null) orelse return c.model();
    if (std.ascii.eqlIgnoreCase(arg, "zinc") or std.ascii.eqlIgnoreCase(arg, "qwen4")) return own(c, w);
    // one that was used before is known by its name, and nobody has to be asked for it
    if (arg.len > 0) for (w.s.d.used) |p| if (w.s.d.provider(p.provider) != null and fits(arg, .{ .provider = p.provider, .model = p.model })) return choose(c, w, .{ .provider = p.provider, .model = p.model });
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    if (arg.len > 0) {
        const s = c.sink();
        if (s.tool_start) |f| try f(s.ctx, "Looking up the models");
        defer c.disp.stopLive();
        lists.all(w, .{ .ctx = s.ctx, .f = s.stop }) catch return;
        for (try lists.groups(w, arena.allocator(), "")) |g| for (g.models) |m| if (fits(arg, .{ .provider = g.id, .model = m })) return choose(c, w, .{ .provider = g.id, .model = m });
    }
    if (c.disp.panel == null) return c.note("Say which: /model provider/name, or /model zinc. Known ones: {s}", .{try known(arena.allocator(), w)});
    return screen(c, w, arg, "", "");
}

/// Its whole name, with or without the provider.
fn fits(arg: []const u8, x: Found) bool {
    return is(arg, x) or std.ascii.eqlIgnoreCase(arg, x.model.id) or std.ascii.eqlIgnoreCase(arg, x.model.label());
}

fn is(name: []const u8, x: Found) bool {
    return store.named(&.{ .provider = x.provider, .model = x.model }, name);
}

fn known(a: Allocator, w: *const Who) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (w.s.d.used) |p| try out.print(a, "{s}{s}/{s}", .{ if (out.items.len > 0) ", " else "", p.provider, p.model.id });
    return if (out.items.len > 0) out.items else "none yet";
}

// ---- the screen ----

const Act = union(enum) {
    none,
    own,
    model: Found,
    provider: []const u8,
    fold: []const u8,
    connect,
    stuck,
    scout,

    /// The same row, after the list was made anew.
    fn same(x: Act, y: Act) bool {
        if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
        return switch (x) {
            .none => false,
            .own, .connect, .stuck, .scout => true,
            .provider => |id| std.mem.eql(u8, id, y.provider),
            .fold => |id| std.mem.eql(u8, id, y.fold),
            .model => |m| std.mem.eql(u8, m.provider, y.model.provider) and std.mem.eql(u8, m.model.id, y.model.model.id),
        };
    }
};

/// The sheet on screen, made anew when a provider has answered.
const Live = struct {
    s: Sheet,
    new: []const u8,
    make: *const fn (*Sheet, []const Group, []const u8) anyerror!void,

    fn look(ctx: *anyopaque, b: *board.Board) anyerror!void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (!try lists.settle(l.s.w)) return;
        const was: Act = if (b.cur < l.s.acts.items.len) l.s.acts.items[b.cur] else .none;
        var s: Sheet = .{ .a = l.s.a, .w = l.s.w };
        try l.make(&s, try lists.groups(s.w, s.a, l.new), l.new);
        l.s = s;
        var at = s.at;
        if (b.moved) for (s.acts.items, 0..) |x, i| if (x.same(was)) {
            at = i;
        };
        try b.renew(s.rows.items, at);
    }
};

/// `query`: typed already. `new`: the provider that was just connected, it stands first; and
/// what was said of it.
pub fn screen(c: *Chat, w: *Who, query: []const u8, new: []const u8, told: []const u8) !void {
    const show = c.disp.panel.?;
    var say: std.ArrayList(u8) = .empty; // what came of the last step: it stands over the list
    defer say.deinit(c.gpa);
    try say.appendSlice(c.gpa, told);
    var first = try c.gpa.dupe(u8, new);
    defer c.gpa.free(first);
    var typed = query;
    defer c.notes_to = null;
    while (true) {
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        try lists.begin(w);
        var l: Live = .{ .s = .{ .a = a, .w = w }, .new = first, .make = Sheet.all };
        try l.s.all(try lists.groups(w, a, first), first);
        var b: board.Board = try .init(c.gpa, "Models", l.s.rows.items, l.s.at);
        defer b.deinit();
        b.live = .{ .ctx = &l, .f = Live.look };
        b.say = std.mem.trim(u8, say.items, " ");
        if (typed.len > 0) try b.search(typed);
        typed = "";
        const i = board.show(&b, show) orelse return;
        say.clearRetainingCapacity();
        c.notes_to = &say;
        switch (l.s.acts.items[i]) {
            .none, .fold => {},
            .model => |x| if (try allowed(c, w, x)) {
                c.notes_to = null;
                if (w.s.d.provider(x.provider) == null) try w.s.connect(.{ .id = table.find(x.provider).?.id }); // one of this computer that was found
                return choose(c, w, x);
            },
            .own => if (try ready(c, w)) {
                c.notes_to = null;
                return own(c, w);
            },
            .provider => |id| try providers.one(c, w, a, show, id),
            .connect => if (try providers.another(c, w, show, &say)) |id| {
                const x = try c.gpa.dupe(u8, id);
                c.gpa.free(first);
                first = x;
            },
            .stuck => try stuck(c, w, show),
            .scout => try scouts(c, w, show),
        }
        c.notes_to = null;
    }
}

/// The rows, and what each does.
const Sheet = struct {
    a: Allocator,
    w: *Who,
    rows: std.ArrayList(Row) = .empty,
    acts: std.ArrayList(Act) = .empty,
    at: usize = 0, // where the mark begins

    fn add(s: *Sheet, r: Row, x: Act) !void {
        try s.rows.append(s.a, r);
        try s.acts.append(s.a, x);
    }

    fn all(s: *Sheet, gs: []const Group, new: []const u8) anyerror!void {
        const a = s.a;
        const w = s.w;
        const now = w.now.load(.acquire);
        // this computer: Zinc's own model, and what else answers here
        try s.add(.{ .kind = .heading, .name = "On this computer" }, .none);
        const on = now == null and w.zinc;
        try s.add(.{
            .name = w.ownName(),
            .note = if (on) "answers now" else if (w.zinc) "free and private" else if (w.installed) "starts when you pick it" else "a 42 GB download",
            .long = if (on) "answers now     free and private" else if (w.zinc) "" else if (w.installed) "free and private     starts when you pick it" else "not here yet: a 42 GB download",
            .words = "zinc",
            .from = "On this computer",
        }, .own);
        s.at = 1;
        for (gs) |*g| if (g.local) {
            if (g.models.len == 0 and g.state != .asked and now != null and std.mem.eql(u8, now.?.entry.id, g.id)) s.at = s.rows.items.len;
            if (g.models.len == 0 and g.state != .asked) try s.add(.{ .name = g.name, .note = "does not answer", .from = "On this computer" }, .{ .provider = g.id });
            try s.models(g, now, false);
        };
        var connected: usize = 0;
        for (gs) |*g| if (!g.local) {
            connected += 1;
            try s.add(.{ .kind = .gap }, .none);
            const from = s.rows.items.len;
            if (g.host.len > 0) {
                try s.add(.{ .kind = .heading, .name = g.name, .note = try std.fmt.allocPrint(a, "runs at {s}, not on this computer", .{ollama.who(g.host)}) }, .none);
            } else try s.add(.{ .kind = .group, .name = g.name, .note = try state(a, g), .words = g.id }, .{ .provider = g.id });
            try s.models(g, now, true);
            if (std.mem.eql(u8, g.id, new)) s.at = @min(from + 1, s.rows.items.len - 1);
        };
        try s.add(.{ .kind = .gap }, .none);
        try s.add(.{ .kind = .group, .name = "Connect another", .note = try others(a, w, 2), .long = try others(a, w, 3), .words = "providers key sign in" }, .connect);
        // nobody answers, and Zinc's own model is a download away: the mark stands at the first that can
        if (now == null and !w.zinc and !w.installed) s.at = for (s.acts.items, 0..) |x, i| {
            if (x == .model) break i;
        } else s.rows.items.len - 1;
        if ((w.zinc or w.installed) and connected > 0) {
            try s.add(.{ .kind = .gap }, .none);
            try s.add(.{ .kind = .group, .name = "When Qwen gets stuck", .note = if (w.s.d.advice == .no) "it works alone" else if (w.helps()) |x| try std.fmt.allocPrint(a, "ask {s}, {s}", .{ x.model.label(), if (w.s.d.advice == .yes) "by itself" else "after asking you" }) else "nobody helps yet", .words = "helper advice" }, .stuck);
        }
        if (now) |x| if ((try smaller(a, gs, x)).len > 0) {
            try s.add(.{ .kind = .gap }, .none);
            try s.add(.{ .kind = .group, .name = "Subagents that only search", .note = if (w.scout()) |p| p.model.label() else x.model.label(), .words = "scout smaller cheaper" }, .scout);
        };
    }

    /// A provider's models: the newest of each family, the others folded.
    fn models(s: *Sheet, g: *const Group, now: ?*const Conn, priced: bool) !void {
        const f = try list.front(s.a, g.models, in_front, try lists.makers(s.a, s.w));
        const fold = std.hash.Crc32.hash(g.name) | 1; // (one program here can have two groups)
        const shown = try s.a.alloc(bool, g.models.len);
        @memset(shown, false);
        var unit = priced; // "in" and "out" stand once in a group
        for (f.at) |i| {
            shown[i] = true;
            try s.model(g, i, now, &unit, 0);
        }
        var n: usize = 0;
        for (g.models, shown, 0..) |*m, *x, i| if (!x.*) { // the one in use never hides
            if (now != null and is(now.?.by, .{ .provider = g.id, .model = m.* })) {
                x.* = true;
                try s.model(g, i, now, &unit, 0);
            } else n += 1;
        };
        if (n == 0) return;
        try s.add(.{ .kind = .fold, .name = try std.fmt.allocPrint(s.a, "{d} {s} model{s}", .{ n, if (f.last) "older" else "more", if (n == 1) "" else "s" }), .fold = fold }, .{ .fold = g.name });
        for (try list.latest(s.a, g.models)) |i| if (!shown[i]) try s.model(g, i, now, &unit, fold);
    }

    fn model(s: *Sheet, g: *const Group, i: usize, now: ?*const Conn, unit: *bool, fold: u32) !void {
        const a = s.a;
        const m = &g.models[i];
        const x: Found = .{ .provider = g.id, .model = m.* };
        const on = now != null and is(now.?.by, x);
        if (on) s.at = s.rows.items.len;
        const twin = for (g.models, 0..) |*y, k| {
            if (k != i and std.ascii.eqlIgnoreCase(y.label(), m.label())) break true;
        } else false;
        var b: [16]u8 = undefined;
        var r: Row = .{
            .name = m.label(),
            .note = if (on) "answers now" else if (twin) m.id else if (g.local) g.name else "",
            .fold = fold,
            .words = m.id,
            .from = g.name,
        };
        const room = if (m.most > 0) m.most else m.ctx;
        r.cols[0] = if (room > 0) try a.dupe(u8, size(&b, room)) else "";
        if (m.disk > 0) r.cols[1] = try std.fmt.allocPrint(a, "{d:.1} GB", .{@as(f64, @floatFromInt(m.disk)) / 1e9}); // (as Ollama counts)
        if (!g.plan) if (m.price) |p| {
            r.cols[1] = try dollars(a, p.in, if (unit.*) " in" else "");
            r.cols[2] = try dollars(a, p.out, if (unit.*) " out" else "");
            unit.* = false;
        };
        try s.add(r, .{ .model = x });
    }
};

/// "$4 in", "$0.10"
fn dollars(a: Allocator, d: f64, unit: []const u8) ![]const u8 {
    if (d == 0) return std.fmt.allocPrint(a, "free{s}", .{unit});
    if (@abs(d - @round(d)) < 1e-6) return std.fmt.allocPrint(a, "${d}{s}", .{ @round(d), unit });
    const cents = @abs(d * 100 - @round(d * 100)) < 0.05; // "$0.14", "$0.035"
    return if (cents) std.fmt.allocPrint(a, "${d:.2}{s}", .{ d, unit }) else std.fmt.allocPrint(a, "${d:.3}{s}", .{ d, unit });
}

/// "key works   $1.21 today"
fn state(a: Allocator, g: *const Group) ![]const u8 {
    const s = switch (g.state) {
        .asked => "asking",
        .late => "no answer yet",
        .failed => short(g.wrong),
        .answered => if (g.plan) "your plan" else switch (g.key) {
            .none => "connected",
            .sign_in => "signed in",
            else => "key works",
        },
    };
    var b: [24]u8 = undefined;
    if (g.spent.today > 0) return std.fmt.allocPrint(a, "{s}   {s} today", .{ s, who_zig.money(&b, g.spent.today) });
    if (g.spent.month > 0) return std.fmt.allocPrint(a, "{s}   {s} this month", .{ s, who_zig.money(&b, g.spent.month) });
    return s;
}

pub fn short(e: anyerror) []const u8 {
    return switch (e) {
        error.Refused => "key not taken",
        error.SignIn => "wants a new sign-in",
        error.NoList, error.BadList => "does not say what it has",
        else => "does not answer",
    };
}

/// "OpenRouter, ChatGPT, Ollama and 35 more"
fn others(a: Allocator, w: *const Who, some: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    for (table.all) |*e| if (w.s.d.provider(e.id) == null and e.sign_in != .address) {
        n += 1;
        if (n <= some) try out.print(a, "{s}{s}", .{ if (n > 1) ", " else "", e.name });
    };
    if (n > some) try out.print(a, " and {d} more", .{n - some});
    return out.items;
}

// ---- when Zinc's own model gets stuck ----

const how = [_]struct { @FieldType(store.Data, "advice"), []const u8 }{
    .{ .no, "It works alone" },
    .{ .unasked, "It asks another model, after asking you once" },
    .{ .yes, "It asks another model by itself" },
};

/// How it gets help, and from whom.
fn help(s: *Sheet, gs: []const Group, _: []const u8) anyerror!void {
    const d = &s.w.s.d;
    for (how, 0..) |x, i| {
        if (d.advice == x[0]) s.at = i;
        try s.add(.{ .name = x[1], .note = if (d.advice == x[0]) "now" else "" }, .none);
    }
    if (d.advice == .no) return;
    const at = s.at;
    const h = s.w.helps();
    for (gs) |*g| if (!g.local and g.models.len > 0) {
        try s.add(.{ .kind = .gap }, .none);
        try s.add(.{ .kind = .heading, .name = g.name }, .none);
        const from = s.rows.items.len;
        try s.models(g, null, true);
        for (s.rows.items[from..], s.acts.items[from..]) |*r, x| if (x == .model and h != null and std.mem.eql(u8, h.?.provider, g.id) and std.mem.eql(u8, h.?.model.id, x.model.model.id)) {
            r.note = "helps now";
            r.fold = 0;
        };
    };
    s.at = at;
}

fn stuck(c: *Chat, w: *Who, show: anytype) !void {
    var cur: ?usize = null;
    while (true) {
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var l: Live = .{ .s = .{ .a = a, .w = w }, .new = "", .make = help };
        try help(&l.s, try lists.groups(w, a, ""), "");
        var b: board.Board = try .init(c.gpa, "When Qwen gets stuck", l.s.rows.items, cur orelse l.s.at);
        defer b.deinit();
        b.live = .{ .ctx = &l, .f = Live.look };
        b.leave = "esc goes back";
        b.about = "The other model gets the problem and the pieces of code Qwen picks, or a part of the work. Logins that Zinc recognizes are taken out.";
        const i = board.show(&b, show) orelse return;
        cur = i;
        if (i < how.len) w.s.d.advice = how[i][0] else switch (l.s.acts.items[i]) {
            .model => |x| if (try allowed(c, w, x)) {
                w.s.d.helper = try w.s.use(x.provider, x.model);
            },
            else => {},
        }
        try w.s.save();
        try c.changed();
    }
}

// ---- subagents that only search ----

/// What the provider that answers now has for them: the newest of each family of the same maker,
/// at a quarter of the price or less.
fn smaller(a: Allocator, gs: []const Group, c: *const Conn) ![]const Found {
    const g = for (gs) |*g| {
        if (std.mem.eql(u8, g.id, c.entry.id)) break g;
    } else return &.{};
    const p = c.model.price orelse return &.{};
    if (g.plan) return &.{};
    var l: std.ArrayList(Model) = .empty;
    for (g.models) |m| if (m.price) |q| {
        if (q.in * 4 <= p.in and q.out * 4 <= p.out and std.mem.eql(u8, list.maker(m.id), list.maker(c.model.id))) try l.append(a, m);
    };
    var out: std.ArrayList(Found) = .empty;
    for ((try list.front(a, l.items, 3, &.{})).at) |i| try out.append(a, .{ .provider = g.id, .model = l.items[i] });
    return out.items;
}

/// The chat's own model first, then the smaller ones, with their prices.
fn searchers(s: *Sheet, gs: []const Group, _: []const u8) anyerror!void {
    const now = s.w.now.load(.acquire) orelse return;
    const picked = s.w.scout();
    var g: Group = .{ .id = now.entry.id, .name = now.entry.name, .local = false };
    var l: std.ArrayList(Model) = .empty;
    try l.append(s.a, now.model);
    for (try smaller(s.a, gs, now)) |x| try l.append(s.a, x.model);
    g.models = l.items;
    for (g.models, 0..) |*m, i| {
        var unit = true;
        try s.model(&g, i, null, &unit, 0);
        const on = if (picked) |p| std.mem.eql(u8, p.model.id, m.id) else i == 0;
        if (on) s.at = i;
        const r = &s.rows.items[i]; // (the prices are what it is about: they stand in a narrow window, too)
        r.note = try std.fmt.allocPrint(s.a, "{s}, {s}{s}", .{ r.cols[1], r.cols[2], if (on) "   now" else "" });
        r.cols = @splat("");
    }
}

fn scouts(c: *Chat, w: *Who, show: anytype) !void {
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const now = w.now.load(.acquire) orelse return;
    var l: Live = .{ .s = .{ .a = a, .w = w }, .new = "", .make = searchers };
    try searchers(&l.s, try lists.groups(w, a, ""), "");
    var b: board.Board = try .init(c.gpa, "Subagents that only search", l.s.rows.items, l.s.at);
    defer b.deinit();
    b.live = .{ .ctx = &l, .f = Live.look };
    b.leave = "esc goes back";
    b.searches = false;
    b.about = try std.fmt.allocPrint(a, "A smaller model costs less and may find less. {s} still decides what it gets.", .{now.model.label()});
    const i = board.show(&b, show) orelse return;
    const x = switch (l.s.acts.items[i]) {
        .model => |x| x,
        else => return,
    };
    w.s.d.scout = if (i == 0) null else try w.s.use(x.provider, x.model);
    try w.s.save();
    try c.changed();
    // (a model that has written in this chat keeps the tools it was told of, or its cache would be lost)
    const later = for (c.convo.msgs.items) |*m| {
        if (std.mem.eql(u8, m.by, now.by)) break true;
    } else false;
    try c.note("Subagents that only search go to {s} {s}.", .{ x.model.label(), if (later) "from the next chat on" else "now" });
}

// ---- who answers ----

/// Zinc's own model again.
fn own(c: *Chat, w: *Who) !void {
    if (!try ready(c, w)) return;
    try w.use(c.eng.remote, null);
    thinks.follow(w, &c.convo);
    try c.changed();
    c.beyond = 0; // (another model's own rules)
    c.disp.rate = 0; // nor its speed
    c.weigh();
    try c.note("{s} answers now, on this computer.", .{w.label()});
}

/// Zinc's server runs, started now if need be. False: it was said why not.
fn ready(c: *Chat, w: *Who) !bool {
    // (it may have been started meanwhile, when the chat began without it)
    if (w.zinc or try w.look(c.eng.remote)) return true;
    if (!w.installed) {
        try c.note("{s} is not on this computer yet. To get it leave zinc and run zn setup, a 42 GB download.{s}", .{ w.ownName(), if (w.small) " This computer has little memory for it: it would run, but slowly." else "" });
        return false;
    }
    switch (try @import("own_start.zig").run(c, w)) {
        .up => if (try w.look(c.eng.remote)) return true,
        .left => {
            try c.note("{s} goes on starting. Pick it again in a moment.", .{w.ownName()});
            return false;
        },
        .failed => {},
    }
    try c.note("{s} did not start. zn doctor says what is wrong.", .{w.ownName()});
    return false;
}

/// `x` answers from now on.
pub fn choose(c: *Chat, w: *Who, x: Found) !void {
    if (!try allowed(c, w, x)) return;
    const name = try w.s.use(x.provider, x.model);
    w.forget(x.provider);
    try w.use(c.eng.remote, name);
    thinks.follow(w, &c.convo);
    try c.changed();
    c.beyond = 0; // (another model's own rules)
    c.disp.rate = 0; // nor its speed
    const e = w.s.d.provider(x.provider).?.entry();
    var b: [320]u8 = undefined;
    const little = if (w.now.load(.acquire)) |n| short: {
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        defer ar.deinit();
        const s = c.sink();
        defer c.disp.stopLive();
        try n.measure(ar.allocator(), s, .{ .ctx = s.ctx, .f = s.stop });
        w.fit(c.eng.remote, n);
        break :short n.little(&b);
    } else "";
    c.weigh();
    try c.note("{s} from {s} answers now.{s}{s}{s}{s}", .{
        w.label(),
        e.name,
        if (!ollama.away(&e, &x.model)) "" else " This chat goes to it, and what it reads of the project. Logins that Zinc recognizes are taken out.",
        if (e.plan) " It uses your ChatGPT plan: https://chatgpt.com/settings/usage shows and limits that." else "",
        if (little.len > 0) " " else "",
        little,
    });
}

/// A program on this computer passes some models on (ollama.zig). Using one is like connecting a
/// provider: the user is asked before it gets this chat, once.
fn allowed(c: *Chat, w: *Who, x: Found) !bool {
    var p = if (w.s.d.provider(x.provider)) |p| p.* else store.Provider{ .id = x.provider };
    const e = p.entry();
    const host = ollama.passed(&e, &x.model);
    if (host.len == 0 or p.passes) return true;
    const at = ollama.who(host);
    var b: [300]u8 = undefined;
    const show = c.disp.panel orelse {
        try c.note("{s} runs at {s}, not on this computer. Pick it in /model first, there you are asked whether it may have your chats.", .{ x.model.label(), at });
        return false;
    };
    const i = try @import("prefs.zig").pick(c, show, .{
        .text = std.fmt.bufPrint(&b, "{s} runs at {s}, not on this computer. Use it?", .{ x.model.label(), at }) catch "It does not run on this computer. Use it?",
        .note = "Zinc sends it this chat and the code it reads. You are asked this once.",
        .choices = &.{ .{ .label = "Yes, use it", .note = "Logins that Zinc recognizes are taken out." }, .{ .label = "No" } },
        .other = "",
    }) orelse return false;
    if (i != 0) return false;
    p.passes = true;
    try w.s.connect(p);
    w.forget(x.provider);
    return true;
}

/// The list of one that is being connected; it is remembered.
pub fn ask(c: *Chat, w: *Who, e: *const table.Entry, key: []const u8) ![]const Model {
    const a = w.ar.allocator();
    const s = c.sink();
    if (s.tool_start) |f| try f(s.ctx, try std.fmt.allocPrint(a, "Asking {s} for its models", .{e.name}));
    defer c.disp.stopLive();
    const l = try lists.fetch(w, a, e, key, 20_000, .{ .ctx = s.ctx, .f = s.stop });
    try lists.keep(w, e.id, l);
    return l;
}

pub fn why(e: anyerror) []const u8 {
    return switch (e) {
        error.Refused => "it does not take the key",
        error.SignIn => "it wants you to sign in again",
        error.Unreachable, error.Timeout, error.BrokenOff => "it does not answer",
        error.NoList, error.BadList => "it does not say which models it has",
        error.NotSafe => "no safe connection to it could be made",
        else => @errorName(e),
    };
}
