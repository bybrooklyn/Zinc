//! The Models screen, behind /model: at most six models with a number, and "More models", which has
//! all of them and leads to the providers (providers.zig).
const std = @import("std");
const Allocator = std.mem.Allocator;
const libc = @import("../../../operating_systems/pc.zig").c;
const Chat = @import("../repl.zig").Chat;
const board = @import("../screen/board.zig");
const size = @import("../screen/stats.zig").size;
const lists = @import("lists.zig");
const thinks = @import("thinks.zig");
const Group = lists.Group;
const who_zig = @import("who.zig");
const Who = who_zig.Who;
const table = @import("../../other_ai_providers/models/table.zig");
const list = @import("../../other_ai_providers/models/models.zig");
const store = @import("../../other_ai_providers/models/store.zig");
const ollama = @import("../../other_ai_providers/models/ollama.zig");
const Model = @import("../../other_ai_providers/models/model.zig").Model;
const providers = @import("providers.zig");
const other_pc = @import("other_pc.zig");
const begin = @import("begin.zig");

pub const Found = struct { provider: []const u8, model: Model };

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

const most: usize = 6; // models with a number

const Act = union(enum) {
    own,
    model: Found,
    more,
    connect,
    subs, // leads to the choice for subagents
    chats, // there: the chat's own

    fn same(x: Act, y: Act) bool {
        if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
        return x != .model or (std.mem.eql(u8, x.model.provider, y.model.provider) and std.mem.eql(u8, x.model.model.id, y.model.model.id));
    }

    fn in(x: Act, l: []const Act) ?usize {
        for (l, 0..) |y, i| if (x.same(y)) return i;
        return null;
    }

    /// As a favorite is kept.
    fn pick(x: *const Act) ?store.Pick {
        return switch (x.*) {
            .own => .{ .provider = who_zig.zinc, .model = .{ .id = "own" } },
            .model => |m| .{ .provider = m.provider, .model = m.model },
            else => null,
        };
    }
};

/// The rows of the screen and what each does, made anew when a provider has answered or a favorite was made.
const Live = struct {
    c: *Chat,
    w: *Who,
    a: Allocator,
    new: []const u8 = "", // was just connected: its models stand first
    helps: bool = false, // who helps Zinc's own model is asked, not who answers
    subs: bool = false, // or who does the subagents' work
    gs: []const Group = &.{},
    rows: std.ArrayList(board.Row) = .empty,
    acts: std.ArrayList(Act) = .empty,
    at: usize = 0, // where the mark begins
    tmp: std.heap.ArenaAllocator, // for what is said of the marked row, as long as it is drawn

    fn on(l: *Live, b: *board.Board) void {
        b.live = .{ .ctx = l, .f = look };
        b.more = .{ .ctx = l, .below = below, .side = side, .tab = tab, .page = if (l.helps or l.subs) null else page };
    }

    fn look(ctx: *anyopaque, b: *board.Board) anyerror!void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (try lists.settle(l.w)) try l.fill(b, b.moved);
    }

    fn page(ctx: *anyopaque, b: *board.Board) anyerror!void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        try l.fill(b, false);
    }

    /// `stays`: the mark stays with what it stands at, wherever that is now.
    fn fill(l: *Live, b: *board.Board, stays: bool) !void {
        const was: ?Act = if (stays and b.cur < l.acts.items.len) l.acts.items[b.cur] else null;
        l.gs = try lists.groups(l.w, l.a, l.new);
        l.rows = .empty;
        l.acts = .empty;
        l.at = 0;
        if (b.short) try l.few() else try l.all();
        var n: usize = 0;
        for (l.acts.items) |x| n += @intFromBool(x == .model or x == .own);
        b.numbers = if (b.short) n else 0;
        b.hint = try std.fmt.allocPrint(l.a, "type a name, {d} in all", .{n});
        try b.renew(l.rows.items, if (was) |x| x.in(l.acts.items) orelse l.at else l.at);
    }

    /// The favorites, who answers now (marked, and always there), those used last, then the newest of
    /// what is connected, and a place for Zinc's own.
    fn few(l: *Live) !void {
        const w = l.w;
        const now: ?Act = if (w.now.load(.acquire)) |x| .{ .model = .{ .provider = x.entry.id, .model = x.model } } else if (w.zinc or w.installed) .own else null;
        var out: std.ArrayList(Act) = .empty;
        for ([_][]const store.Pick{ w.s.d.favorites, w.s.d.used }, 0..) |ps, i| {
            for (ps) |*p| {
                const x = l.known(p) orelse continue;
                if (out.items.len < most and x.in(out.items) == null) try out.append(l.a, x);
            }
            if (i == 0) if (now) |x| if (x.in(out.items) == null) {
                if (out.items.len == most) out.items.len -= 1;
                try out.append(l.a, x);
            };
        }
        const own_ = @as(Act, .own).in(out.items) != null;
        var room = (most - @intFromBool(!own_)) -| out.items.len;
        var left: usize = 0; // providers that have not had their turn: each gets one at least
        for (l.gs) |*g| left += @intFromBool(g.models.len > 0);
        for (l.gs) |*g| if (g.models.len > 0) {
            left -= 1;
            var share = @min(room, @max(1, room -| left));
            for (try list.front(l.a, g.models, most, try lists.makers(l.a, w))) |i| {
                const x: Act = .{ .model = .{ .provider = g.id, .model = g.models[i] } };
                if (share == 0) break;
                if (x.in(out.items) != null) continue;
                try out.append(l.a, x);
                share -= 1;
                room -= 1;
            }
        };
        if (!own_ and out.items.len < most) try out.append(l.a, .own);
        for (out.items) |x| try l.put(x);
        // (nobody can answer yet, but one that is a download away)
        l.at = if (now) |x| x.in(out.items).? else if (out.items[0] == .own) out.items.len else 0;
        try l.put(if (l.whole(out.items)) .connect else .more);
        try l.put(.subs);
    }

    /// All there is has a number: "More models" would show nothing new.
    fn whole(l: *const Live, few_: []const Act) bool {
        for (l.gs) |*g| {
            if (g.state == .asked or g.state == .late) return false;
            for (g.models) |m| if ((Act{ .model = .{ .provider = g.id, .model = m } }).in(few_) == null) return false;
        }
        return @as(Act, .own).in(few_) != null;
    }

    fn all(l: *Live) !void {
        if (l.subs) try l.put(.chats);
        for (l.gs) |*g| if (!l.helps or !g.local) for (try list.latest(l.a, g.models)) |i| try l.put(.{ .model = .{ .provider = g.id, .model = g.models[i] } });
        if (l.subs) {
            if ((l.w.zinc or l.w.installed) and l.w.now.load(.acquire) != null) try l.put(.own);
            l.at = (try l.subagents()).in(l.acts.items) orelse 0;
            return;
        }
        if (!l.helps) {
            try l.put(.own);
            return l.put(.connect);
        }
        if (l.w.helps()) |p| l.at = (Act{ .model = .{ .provider = p.provider, .model = p.model } }).in(l.acts.items) orelse 0;
    }

    /// Who does the subagents' work now.
    fn subagents(l: *const Live) !Act {
        const w = l.w;
        return switch (try w.subagents()) {
            .other => |x| .{ .model = .{ .provider = x.entry.id, .model = x.model } },
            .own => .own,
            // (set, and it does not run just now)
            .same => if (w.now.load(.acquire) != null and std.mem.eql(u8, w.s.d.subs orelse "", who_zig.zinc)) .own else .chats,
        };
    }

    /// What was picked once, as its provider has it now; null: it is not there any more.
    fn known(l: *const Live, p: *const store.Pick) ?Act {
        if (std.mem.eql(u8, p.provider, who_zig.zinc)) return .own;
        var gone = false;
        for (l.gs) |*g| if (std.mem.eql(u8, g.id, p.provider)) {
            gone = gone or g.state == .answered;
            for (g.models) |m| if (std.mem.eql(u8, m.id, p.model.id)) return .{ .model = .{ .provider = g.id, .model = m } };
        };
        return if (gone or entryOf(l.w, p.provider) == null) null else .{ .model = .{ .provider = p.provider, .model = p.model } };
    }

    fn put(l: *Live, x: Act) !void {
        const w = l.w;
        try l.acts.append(l.a, x);
        try l.rows.append(l.a, switch (x) {
            .own => .{ .name = w.ownName(), .note = if (w.zinc or w.installed) other_pc.place(w) else "this computer, 42 GB to load first", .words = "zinc" },
            .model => |*m| .{ .name = l.called(m), .note = try l.where(m), .words = m.model.id },
            .more => .{ .name = "More models", .next = true },
            .connect => .{ .name = "Another provider", .note = try providers.others(l.a, w, 3), .words = try providers.others(l.a, w, 99) },
            .subs => .{ .name = "Subagents", .note = switch (try l.subagents()) {
                .model => |*m| m.model.label(),
                .own => w.ownName(),
                else => "the same as the chat",
            } },
            .chats => .{ .name = "The same as the chat", .note = w.label() },
        });
    }

    /// Its name, or its id where another one of that provider has the same name.
    fn called(l: *const Live, x: *const Found) []const u8 {
        for (l.gs) |*g| if (std.mem.eql(u8, g.id, x.provider)) for (g.models) |*m| {
            if (!std.mem.eql(u8, m.id, x.model.id) and std.ascii.eqlIgnoreCase(m.label(), x.model.label()) and m.host.len == x.model.host.len) return x.model.id;
        };
        return x.model.label();
    }

    /// Where it runs, and why it would not answer.
    fn where(l: *Live, x: *const Found) ![]const u8 {
        const e = entryOf(l.w, x.provider) orelse return "";
        const h = ollama.passed(&e, &x.model);
        const s = if (h.len > 0) ollama.cloud(h) else if (e.sign_in == .local) "this computer" else e.name;
        for (l.gs) |*g| if (g.state == .failed and std.mem.eql(u8, g.id, x.provider)) return std.fmt.allocPrint(l.a, "{s}, {s}", .{ s, short(g.wrong) });
        return s;
    }

    /// The name that a model's thinking is kept under, and what it can do.
    fn mind(l: *Live, a: Allocator, x: *const Act) !?struct { by: []const u8, of: thinks.Of } {
        switch (x.*) {
            .own => return .{ .by = who_zig.zinc, .of = null },
            .model => |*m| {
                const e = try a.create(table.Entry);
                e.* = entryOf(l.w, m.provider) orelse return null;
                return .{ .by = try std.fmt.allocPrint(a, "{s}/{s}", .{ m.provider, m.model.id }), .of = .{ .e = e, .m = &m.model } };
            },
            else => return null,
        }
    }

    /// How hard the marked one can think, and its context and price.
    fn below(ctx: *anyopaque, b: *board.Board, i: usize, W: usize) anyerror![]const []const board.Word {
        const l: *Live = @ptrCast(@alignCast(ctx));
        _ = l.tmp.reset(.retain_capacity);
        const a = l.tmp.allocator();
        const x = &l.acts.items[i];
        const end = if (b.short) "esc closes" else "esc back";
        b.leave = end;
        if (x.* == .subs) return a.dupe([]const board.Word, &.{&.{.{ .s = "Which model does their work. For one time say it in a message: \"use haiku for that\"." }}});
        const m = try l.mind(a, x) orelse return &.{};
        var out: std.ArrayList([]const board.Word) = .empty;
        const s = try thinks.steps(a, m.of);
        const p = x.pick().?;
        const loved = l.w.s.d.favorite(try std.fmt.allocPrint(a, "{s}/{s}", .{ p.provider, p.model.id }));
        b.leave = try std.fmt.allocPrint(a, "{s}tab {s}   {s}", .{ if (s.len > 0) "←→ thinking   " else "", if (loved) "unfavorite" else "favorite", end });
        if (s.len > 0) {
            const at = thinks.at(m.of, s, thinks.now(l.w, &l.c.convo, m.by));
            var ws: std.ArrayList(board.Word) = .empty;
            try ws.append(a, .{ .s = "Thinking " });
            for (s, 0..) |y, j| {
                try ws.append(a, .{ .s = "  " });
                try ws.append(a, .{ .s = thinks.shown(try a.alloc(u8, 24), m.of, y), .bold = at == j });
            }
            try out.append(a, ws.items);
        }
        var rows: [4][]const u8 = undefined;
        const said = try l.costs(a, x);
        if (said.len > 0) for (rows[0..@min(rows.len, @import("../screen/wrap.zig").tail(said, W -| 2, &rows))]) |r| try out.append(a, try a.dupe(board.Word, &.{.{ .s = r }}));
        return out.items;
    }

    /// "1M tokens of context, $4 in and $20 out for a million", as much of it as is known.
    fn costs(l: *Live, a: Allocator, x: *const Act) ![]const u8 {
        var b: [16]u8 = undefined;
        if (x.* == .own) return if (l.w.home.n_ctx > 0) std.fmt.allocPrint(a, "{s} tokens of context, free", .{size(&b, l.w.home.n_ctx)}) else "free";
        const m = &x.model.model;
        if (m.ctx > 0 and m.ctx < m.most and m.ctx < ollama.enough) return ollama.little(try a.alloc(u8, 320), m.label(), m.ctx);
        var s: std.ArrayList(u8) = .empty;
        // (Ollama says how much a model really gets only once it is loaded)
        if (@max(m.ctx, m.most) > 0) try s.print(a, "{s}{s} tokens of context", .{ if (m.ctx > 0) "" else "up to ", size(&b, if (m.ctx > 0) m.ctx else m.most) });
        const e = entryOf(l.w, x.model.provider) orelse return s.items;
        if (e.plan or m.price != null) try s.appendSlice(a, if (s.items.len > 0) ", " else "");
        if (e.plan) try s.print(a, "on your {s} plan", .{e.name}) else if (m.price) |p| {
            if (p.in + p.out == 0) try s.appendSlice(a, "free") else try s.print(a, "{s} in and {s} out for a million", .{ try dollars(a, p.in), try dollars(a, p.out) });
            if (m.over) |o| try s.print(a, ", more over {s}", .{size(&b, o.at)});
        }
        return s.items;
    }

    fn side(ctx: *anyopaque, _: *board.Board, i: usize, up: bool) anyerror!void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        var ar: std.heap.ArenaAllocator = .init(l.c.gpa);
        defer ar.deinit();
        const m = try l.mind(ar.allocator(), &l.acts.items[i]) orelse return;
        try thinks.turn(l.w, &l.c.convo, m.by, m.of, up);
    }

    /// A favorite, or none any more. The mark goes with it, so that a second Tab takes it back.
    fn tab(ctx: *anyopaque, b: *board.Board, i: usize) anyerror!void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        const p = l.acts.items[i].pick() orelse return;
        if (l.acts.items[i] == .model) try met(l.w, p.provider);
        _ = try l.w.s.favor(p.provider, p.model);
        try l.fill(b, true);
    }
};

/// The provider with what is the user's own of it, connected or only found.
fn entryOf(w: *const Who, id: []const u8) ?table.Entry {
    return if (w.s.d.provider(id)) |p| p.entry() else if (table.find(id)) |e| e.* else null;
}

/// One of this computer that was only found is connected once something of it is wanted.
fn met(w: *Who, id: []const u8) !void {
    if (w.s.d.provider(id) != null) return;
    try w.s.connect(.{ .id = (table.find(id) orelse return).id });
    for (w.asked.items) |y| if (y.taken and std.mem.eql(u8, y.e.id, id)) if (y.got) |m| try lists.keep(w, id, m) else |_| {};
}

/// `query`: typed already. `new`: the provider that was just connected; and what was said of it.
pub fn screen(c: *Chat, w: *Who, query: []const u8, new: []const u8, came: []const u8) !void {
    const show = c.disp.panel.?;
    var say: std.ArrayList(u8) = .empty; // what came of the last step: it stands over the list
    defer say.deinit(c.gpa);
    try say.appendSlice(c.gpa, came);
    var first = try c.gpa.dupe(u8, new);
    defer c.gpa.free(first);
    var typed = query;
    var few = query.len + new.len == 0;
    const was = c.convo.think;
    defer c.notes_to = null;
    while (true) {
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        try lists.begin(w);
        var l: Live = .{ .c = c, .w = w, .a = arena.allocator(), .new = first, .tmp = .init(c.gpa) };
        defer l.tmp.deinit();
        var b: board.Board = .{ .gpa = c.gpa, .title = "Models", .short = few, .say = std.mem.trim(u8, say.items, " ") };
        defer b.deinit();
        l.on(&b);
        try l.fill(&b, false);
        if (typed.len > 0) try b.search(typed);
        typed = "";
        const i = board.show(&b, show) orelse return thinksNow(c, was);
        few = b.short;
        say.clearRetainingCapacity();
        c.notes_to = &say;
        switch (l.acts.items[i]) {
            .model => |x| if (try allowed(c, w, x)) {
                c.notes_to = null;
                try met(w, x.provider);
                return choose(c, w, x);
            },
            .own => {
                const stands_ = try ready(c, w);
                if (stands_ or begin.now.load(.acquire) != null) {
                    c.notes_to = null;
                    return if (stands_) answersNow(c, w) else begin.say(c, w);
                }
            },
            .connect => if (try providers.screen(c, w, show, &say)) |id| {
                if (std.mem.eql(u8, id, other_pc.id)) {
                    c.notes_to = null;
                    return own(c, w);
                }
                const x = try c.gpa.dupe(u8, id);
                c.gpa.free(first);
                first = x;
                few = false;
            },
            .subs => try subagents(c, w, show),
            .more, .chats => {},
        }
        c.notes_to = null;
    }
}

/// Which of the models that are not on this computer, by its name in the store; null: the user went back.
pub fn helper(c: *Chat, w: *Who, show: anytype) !?[]const u8 {
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    try lists.begin(w);
    var l: Live = .{ .c = c, .w = w, .a = arena.allocator(), .helps = true, .tmp = .init(c.gpa) };
    defer l.tmp.deinit();
    var b: board.Board = .{ .gpa = c.gpa, .title = "Who helps Qwen?" };
    defer b.deinit();
    l.on(&b);
    try l.fill(&b, false);
    const x = l.acts.items[board.show(&b, show) orelse return null].model;
    return if (try allowed(c, w, x)) try w.s.use(x.provider, x.model) else null;
}

/// Which model does the work of subagents, from now on. One is set for the chats with a provider's
/// model, whichever that is, and one for those with Zinc's own: these cost nothing, and nothing of them
/// leaves this computer over a choice that was made for the others.
fn subagents(c: *Chat, w: *Who, show: anytype) !void {
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    var l: Live = .{ .c = c, .w = w, .a = arena.allocator(), .subs = true, .tmp = .init(c.gpa) };
    defer l.tmp.deinit();
    const far = w.now.load(.acquire) != null;
    var b: board.Board = .{ .gpa = c.gpa, .title = "Which model for subagents?", .say = try std.fmt.allocPrint(l.a, "Each starts with nothing and reads anew: a smaller model costs less, and may find less. This holds while {s} has the chat.", .{if (far) "a provider's model" else w.ownName()}) };
    defer b.deinit();
    l.on(&b);
    try l.fill(&b, false);
    const x = l.acts.items[board.show(&b, show) orelse return];
    const set: ?[]const u8 = switch (x) {
        .model => |m| if (try allowed(c, w, m)) named: {
            try met(w, m.provider);
            try w.s.know(m.provider, m.model);
            break :named try std.fmt.allocPrint(w.s.a, "{s}/{s}", .{ m.provider, m.model.id });
        } else return,
        .own => if (far) who_zig.zinc else null,
        else => null,
    };
    if (far) w.s.d.subs = set else w.s.d.subs_own = set;
    try w.s.save();
    try c.note("Subagents use {s} from now on.", .{if (set == null) "the same as the chat" else if (x == .own) w.ownName() else x.model.model.label()});
}

/// The screen closes, and who answers thinks harder or less hard than before.
fn thinksNow(c: *Chat, was: @TypeOf(c.convo.think)) !void {
    if (std.meta.eql(was, c.convo.think) or try c.rethought(was)) return;
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    try c.note("{s}.", .{try @import("../slash_commands/setting.zig").thinking(ar.allocator(), c.eng.remote.far(), c.convo.think)});
}

pub fn short(e: anyerror) []const u8 {
    return switch (e) {
        error.Refused => "key not taken",
        error.SignIn => "wants a new sign-in",
        error.NoList, error.BadList => "does not say what it has",
        else => "does not answer",
    };
}

/// "$4", "$0.10", "$0.035"
pub fn dollars(a: Allocator, d: f64) ![]const u8 {
    if (@abs(d - @round(d)) < 1e-6) return std.fmt.allocPrint(a, "${d}", .{@round(d)});
    return if (@abs(d * 100 - @round(d * 100)) < 0.05) std.fmt.allocPrint(a, "${d:.2}", .{d}) else std.fmt.allocPrint(a, "${d:.3}", .{d});
}

// ---- who answers ----

/// Zinc's own model again, now or as soon as it stands (begin.zig).
fn own(c: *Chat, w: *Who) !void {
    if (try ready(c, w)) return answersNow(c, w);
    if (begin.now.load(.acquire) != null) try begin.say(c, w);
}

pub fn answersNow(c: *Chat, w: *Who) !void {
    try w.use(c.eng.remote, null);
    thinks.follow(w, &c.convo);
    try c.changed();
    c.beyond = 0; // (another model's own rules)
    c.disp.rate = 0; // nor its speed
    c.weigh();
    try c.note("{s} answers now, on {s}.", .{ w.label(), other_pc.place(w) });
}

/// Zinc's server runs. False: it is being started behind the chat, or it was said why not.
fn ready(c: *Chat, w: *Who) !bool {
    if (other_pc.on(w)) return other_pc.ready(c, w);
    // (it may have been started meanwhile, when the chat began without it; or have gone while another model answered)
    const had = w.zinc;
    if (had) w.zinc = stands(c.eng.remote.port);
    if (w.zinc or try w.look(c.eng.remote)) return true;
    if (!w.installed and had) {
        try c.note("{s} does not run any more. zn serve starts it, then pick it again.", .{w.ownName()});
        return false;
    }
    if (!w.installed) {
        try c.note("{s} is not on this computer yet. To get it leave zinc and run zn setup, a 42 GB download.{s}", .{ w.ownName(), if (w.small) " This computer has little memory for it: it would run, but slowly." else "" });
        return false;
    }
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    if (try begin.pick(c, w, ar.allocator())) |no| try c.note("{s}", .{no});
    return false;
}

/// Whether somebody still listens where Zinc's server was.
fn stands(port: u16) bool {
    const hc = @import("../../commands/server/hclient.zig");
    const fd = hc.connect(port, 3) orelse return false;
    _ = libc.close(fd);
    return true;
}

/// `x` answers from now on.
pub fn choose(c: *Chat, w: *Who, x: Found) !void {
    if (!try allowed(c, w, x)) return;
    const name = try w.s.use(x.provider, x.model);
    w.forget(x.provider);
    try w.use(c.eng.remote, name);
    begin.turned(c);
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
    const i = try @import("../slash_commands/prefs.zig").pick(c, show, .{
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
