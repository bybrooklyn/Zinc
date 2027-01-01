//! The Models screen, behind /model and /providers (one screen for both): recent models and the
//! set-up providers first, typing searches every model and provider, Ctrl+A browses the rest.
const std = @import("std");
const Allocator = std.mem.Allocator;
const libc = @import("../../../operating_systems/pc.zig").c;
const Chat = @import("../repl.zig").Chat;
const board = @import("../screen/board.zig");
const stats_line = @import("../screen/stats.zig");
const size = stats_line.size;
const remote_info = @import("remote_info.zig");
const pick = @import("../slash_commands/prefs.zig").pick;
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

/// How much of a plan a provider has used, where it says so itself (remote_info.shortUse).
pub const Use = struct { id: []const u8, line: []const u8 };

/// What /model was asked for, split at its spaces: Zinc's own model, and forced.
/// "zinc", "qwen" and "qwen4" name it; a last word "force" (or "force" alone) asks
/// to try again skipping the soft memory guards (begin.zig, launch.zig).
pub fn ownArg(arg: []const u8) struct { own: bool, force: bool } {
    var words: [2][]const u8 = .{ "", "" };
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, arg, " \t");
    while (it.next()) |x| {
        if (n == words.len) return .{ .own = false, .force = false };
        words[n] = x;
        n += 1;
    }
    const named = std.ascii.eqlIgnoreCase(words[0], "zinc") or std.ascii.eqlIgnoreCase(words[0], "qwen") or std.ascii.eqlIgnoreCase(words[0], "qwen4");
    if (n == 1) {
        if (named) return .{ .own = true, .force = false };
        if (std.ascii.eqlIgnoreCase(words[0], "force")) return .{ .own = true, .force = true };
        return .{ .own = false, .force = false };
    }
    if (n == 2 and named and std.ascii.eqlIgnoreCase(words[1], "force")) return .{ .own = true, .force = true };
    return .{ .own = false, .force = false };
}

pub fn run(c: *Chat, arg: []const u8) !void {
    const w = (if (c.eng == .remote) c.eng.remote.who else null) orelse return c.model();
    const asked = ownArg(arg);
    if (asked.own) return own(c, w, asked.force);
    // one that was used before is known by its name, and nobody has to be asked for it
    if (arg.len > 0) for (w.s.d.used) |p| if (w.s.d.provider(p.provider) != null and fits(arg, .{ .provider = p.provider, .model = p.model })) {
        _ = try choose(c, w, .{ .provider = p.provider, .model = p.model });
        return;
    };
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    if (arg.len > 0) {
        const s = c.sink();
        if (s.tool_start) |f| try f(s.ctx, "Looking up the models");
        defer c.disp.stopLive();
        lists.all(w, .{ .ctx = s.ctx, .f = s.stop }) catch return;
        for (try lists.groups(w, arena.allocator(), "")) |g| for (g.models) |m| if (fits(arg, .{ .provider = g.id, .model = m })) {
            _ = try choose(c, w, .{ .provider = g.id, .model = m });
            return;
        };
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
    provider: []const u8, // a provider that stands in the list
    notsetup, // the providers that are not set up: enter browses them

    fn same(x: Act, y: Act) bool {
        if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
        return switch (x) {
            .model => std.mem.eql(u8, x.model.provider, y.model.provider) and std.mem.eql(u8, x.model.model.id, y.model.model.id),
            .provider => |a| std.mem.eql(u8, a, y.provider),
            else => true,
        };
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
    use: []const Use = &.{}, // plan use, asked once when the screen opens
    rows: std.ArrayList(board.Row) = .empty,
    acts: std.ArrayList(Act) = .empty,
    rowof: std.ArrayList(usize) = .empty, // the row each act stands on (headings have none)
    at: usize = 0, // where the mark begins (a row)
    again: ?Act = null, // the mark goes back here on the next fill, once
    providers_only: bool = false, // the not-set-up providers, instead of the models
    tab_act: ?Act = null, // Tab asked for this row's details
    filled: bool = false,
    filled_short: bool = true,
    filled_prov: bool = false,
    tmp: std.heap.ArenaAllocator, // for what is said of the marked row, as long as it is drawn

    fn on(l: *Live, b: *board.Board) void {
        b.live = .{ .ctx = l, .f = look };
        b.more = .{ .ctx = l, .below = below, .side = side, .tab = onTab, .ctrl_a = if (l.helps or l.subs) null else addProvider, .page = if (l.helps or l.subs) null else page };
    }

    fn look(ctx: *anyopaque, b: *board.Board) anyerror!void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        const news = try lists.settle(l.w);
        if (l.helps or l.subs) {
            if (news) try l.fill(b, b.moved);
            return;
        }
        // (refilled when the screen's shape changed: the short summary, the long search, the providers)
        if (news or !l.filled or l.filled_short != b.short or l.filled_prov != l.providers_only) try l.fill(b, true);
    }

    fn page(ctx: *anyopaque, b: *board.Board) anyerror!void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        try l.fill(b, false);
    }

    /// `stays`: the mark stays with what it stands at, wherever that is now.
    fn fill(l: *Live, b: *board.Board, stays: bool) !void {
        const was: ?Act = if (l.again) |x| x else if (stays) l.actAt(b.cur) else null;
        l.again = null;
        l.gs = try lists.groups(l.w, l.a, l.new);
        l.rows = .empty;
        l.acts = .empty;
        l.rowof = .empty;
        l.at = 0;
        if (l.helps or l.subs) {
            try l.all();
        } else if (b.short) {
            l.providers_only = false;
            try l.summary();
        } else if (l.providers_only) {
            try l.browseRows();
        } else {
            try l.searchRows();
        }
        l.filled = true;
        l.filled_short = b.short;
        l.filled_prov = l.providers_only;
        var n: usize = 0;
        for (l.acts.items) |x| n += @intFromBool(x == .model or x == .own);
        b.numbers = 0;
        b.hint = if (b.short and !l.helps and !l.subs) "type to search" else try std.fmt.allocPrint(l.a, "type a name, {d} in all", .{n});
        if (!l.helps and !l.subs) b.title = if (l.providers_only and !b.short) "Add a provider" else "Models";
        const cur: usize = if (was) |x| l.rowOf(x) else l.at;
        try b.renew(l.rows.items, cur);
    }

    fn actAt(l: *const Live, row: usize) ?Act {
        for (l.rowof.items, 0..) |r, i| if (r == row) return l.acts.items[i];
        return null;
    }

    fn rowOf(l: *const Live, x: Act) usize {
        return if (x.in(l.acts.items)) |i| l.rowof.items[i] else l.at;
    }

    fn nowAct(l: *const Live) ?Act {
        const w = l.w;
        if (w.now.load(.acquire)) |x| return .{ .model = .{ .provider = x.entry.id, .model = x.model } };
        return if (w.zinc or w.installed or other_pc.on(w)) .own else null;
    }

    fn groupOf(l: *const Live, id: []const u8) ?*const Group {
        for (l.gs) |*g| if (std.mem.eql(u8, g.id, id)) return g;
        return null;
    }

    fn usageOf(l: *const Live, id: []const u8) []const u8 {
        for (l.use) |u| if (std.mem.eql(u8, u.id, id)) return u.line;
        return "";
    }

    /// Ctrl+A: the providers that are not set up, or back to the models.
    fn addProvider(ctx: *anyopaque, b: *board.Board) anyerror!void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (l.providers_only and !b.short) {
            l.providers_only = false;
            b.short = true;
        } else {
            l.providers_only = true;
            b.short = false;
        }
        b.query.clearRetainingCapacity();
        b.say = "";
        b.top = 0;
        b.tall = 0;
        b.wide = 0;
        b.moved = false;
        try l.fill(b, false);
    }

    /// The first screen: recent models, the providers that are set up, and one row for the rest.
    /// Typing (the board flips to the long list) searches every model of every set-up provider,
    /// and every provider that is not.
    fn summary(l: *Live) !void {
        const w = l.w;
        const now = l.nowAct();
        var out: std.ArrayList(Act) = .empty;
        for ([_][]const store.Pick{ w.s.d.favorites, w.s.d.used }, 0..) |ps, i| {
            if (i == 1) if (now) |x| if (x.in(out.items) == null) {
                if (out.items.len == most) out.items.len -= 1;
                try out.append(l.a, x);
            };
            for (ps) |*p| {
                const x = l.known(p) orelse continue;
                if (out.items.len < most and x.in(out.items) == null) try out.append(l.a, x);
            }
        }
        if ((@as(Act, .own)).in(out.items) == null and out.items.len < most) try out.append(l.a, .own);
        try l.head("RECENT");
        for (out.items) |x| {
            const row = l.rows.items.len;
            try l.putModel(x);
            if (now) |n| if (x.same(n)) {
                l.at = row;
            };
        }
        if (now == null and out.items.len > 0) l.at = 1; // (the first recent: the last used, or Zinc's own)
        var ids: std.ArrayList([]const u8) = .empty;
        for (l.gs) |*g| {
            var seen = false;
            for (ids.items) |id| seen = seen or std.mem.eql(u8, id, g.id);
            if (!seen) try ids.append(l.a, g.id);
        }
        var has_ssh = false;
        for (ids.items) |id| has_ssh = has_ssh or std.mem.eql(u8, id, other_pc.id);
        if (ids.items.len > 0 or other_pc.on(w)) {
            try l.head("YOUR PROVIDERS");
            for (ids.items) |id| try l.putProviderRow(id);
            if (other_pc.on(w) and !has_ssh) try l.putSshRow();
        }
        var n: usize = 0;
        for (table.all) |*e| if (w.s.d.provider(e.id) == null and e.sign_in != .address and e.sign_in != .ssh) {
            n += 1;
        };
        if (n > 0) {
            try l.head(try std.fmt.allocPrint(l.a, "NOT SET UP ({d})", .{n}));
            try l.putRow(.notsetup, .{ .name = try providers.others(l.a, w, 3), .note = "[enter to browse]", .words = "not set up add a provider" });
        }
        try l.put(.subs);
    }

    /// Every model of every set-up provider, Zinc's own, and the providers that are not set up:
    /// what typing searches.
    fn searchRows(l: *Live) !void {
        var marked = false;
        for (l.gs) |*g| for (try list.latest(l.a, g.models)) |i| {
            const x: Act = .{ .model = .{ .provider = g.id, .model = g.models[i] } };
            const row = l.rows.items.len;
            try l.putModel(x);
            if (!marked and l.new.len > 0 and std.mem.eql(u8, g.id, l.new)) {
                l.at = row;
                marked = true;
            }
        };
        const own_row = l.rows.items.len;
        try l.putModel(.own);
        if (!marked) {
            l.at = own_row;
            if (l.nowAct()) |x| if (x.in(l.acts.items)) |i| {
                l.at = l.rowof.items[i];
            };
        }
        for (table.all) |*e| {
            if (l.w.s.d.provider(e.id) != null) continue;
            if (e.sign_in == .ssh and other_pc.on(l.w)) continue;
            if (l.groupOf(e.id) != null) continue;
            try l.putUnset(e);
        }
    }

    /// The providers that are not set up (and the odd one that is not in the table's count:
    /// another address, another computer).
    fn browseRows(l: *Live) !void {
        for (table.all) |*e| {
            if (l.w.s.d.provider(e.id) != null) continue;
            if (e.sign_in == .ssh and other_pc.on(l.w)) continue;
            if (l.groupOf(e.id) != null) continue;
            try l.putUnset(e);
        }
    }

    fn head(l: *Live, name: []const u8) !void {
        try l.rows.append(l.a, .{ .name = name, .head = true });
    }

    fn putRow(l: *Live, x: Act, row: board.Row) !void {
        try l.acts.append(l.a, x);
        try l.rows.append(l.a, row);
        try l.rowof.append(l.a, l.rows.items.len - 1);
    }

    /// A model's row: where it runs, what it costs, how long it reads, and how it stands.
    fn putModel(l: *Live, x: Act) !void {
        const a = l.a;
        switch (x) {
            .own => {
                var b: [16]u8 = undefined;
                const ctx = if (l.w.home.n_ctx > 0) try a.dupe(u8, size(&b, l.w.home.n_ctx)) else "";
                try l.putRow(x, .{ .name = l.w.ownName(), .note = try colsNote(a, other_pc.place(l.w), "free", ctx, try l.ownState()), .words = try std.fmt.allocPrint(a, "zinc {s}", .{l.w.ownName()}) });
            },
            .model => |*m| {
                const e = entryOf(l.w, m.provider);
                try l.putRow(x, .{ .name = l.called(m), .note = try colsNote(a, l.placeOf(m), try priceOf(a, m, e), try ctxOf(a, &m.model), try l.stateOf(m)), .words = try std.fmt.allocPrint(a, "{s} {s} {s}", .{ m.model.id, m.provider, if (e) |v| v.name else "" }) });
            },
            else => unreachable,
        }
    }

    fn placeOf(l: *Live, x: *const Found) []const u8 {
        const e = entryOf(l.w, x.provider) orelse return "";
        const h = ollama.passed(&e, &x.model);
        return if (h.len > 0) ollama.cloud(h) else if (e.sign_in == .local) "this computer" else e.name;
    }

    fn priceOf(a: Allocator, m: *const Found, e: ?table.Entry) ![]const u8 {
        if (e) |v| if (v.plan) return "plan";
        const p = m.model.price orelse return "";
        if (p.in + p.out == 0) return "free";
        return std.fmt.allocPrint(a, "{s}/{s}", .{ try dollars(a, p.in), try dollars(a, p.out) });
    }

    fn ctxOf(a: Allocator, m: *const Model) ![]const u8 {
        const n = @max(m.ctx, m.most);
        if (n == 0) return "";
        var b: [16]u8 = undefined;
        return a.dupe(u8, size(&b, n));
    }

    fn stateOf(l: *Live, m: *const Found) ![]const u8 {
        const a = l.a;
        var s: []const u8 = "ready";
        if (l.groupOf(m.provider)) |g| if (g.state == .failed) {
            s = short(g.wrong);
        };
        if (l.w.now.load(.acquire)) |n| if (std.mem.eql(u8, n.entry.id, m.provider) and std.mem.eql(u8, n.model.id, m.model.id)) {
            s = "answering now";
        };
        const u = l.usageOf(m.provider);
        return if (u.len > 0 and std.mem.eql(u8, s, "ready")) std.fmt.allocPrint(a, "{s} · {s}", .{ s, u }) else a.dupe(u8, s);
    }

    fn ownState(l: *Live) ![]const u8 {
        const w = l.w;
        const s: []const u8 = if (w.now.load(.acquire) == null and w.zinc) "answering now" else if (w.zinc) "ready" else if (other_pc.on(w)) "not connected" else if (w.installed) "not running" else "not on this PC";
        return l.a.dupe(u8, s);
    }

    /// A set-up provider's row: how many models it has, and how it stands.
    fn putProviderRow(l: *Live, id: []const u8) !void {
        const a = l.a;
        const e = entryOf(l.w, id) orelse return;
        var count: usize = 0;
        var failed: ?anyerror = null;
        var late = false;
        var asked_: bool = false;
        for (l.gs) |*g| if (std.mem.eql(u8, g.id, id)) {
            count += g.models.len;
            if (g.state == .failed and failed == null) failed = g.wrong;
            late = late or g.state == .late;
            asked_ = asked_ or g.state == .asked;
        };
        var state: []const u8 = if (failed) |err| short(err) else if (late) "no answer yet" else if (asked_) "asking" else "ready";
        if (l.w.s.d.provider(id) == null) { // (found here, not connected)
            const had = try l.hadOf(&e);
            if (had.len > 0) state = had;
        }
        if (failed == null and !late and !asked_) {
            const u = l.usageOf(id);
            if (u.len > 0) state = try std.fmt.allocPrint(a, "{s} · {s}", .{ state, u });
            if (l.groupOf(id)) |g| if (g.spent.today > 0) {
                var mb: [24]u8 = undefined;
                state = try std.fmt.allocPrint(a, "{s} · {s} today", .{ state, who_zig.money(&mb, g.spent.today) });
            };
        }
        if (failed != null) state = try std.fmt.allocPrint(a, "{s} [enter to fix]", .{state});
        try l.putRow(.{ .provider = id }, .{ .name = e.name, .note = try colsNote(a, try std.fmt.allocPrint(a, "{d} model{s}", .{ count, if (count == 1) "" else "s" }), "", "", state), .words = try std.fmt.allocPrint(a, "{s} {s}", .{ id, e.name }) });
    }

    fn putSshRow(l: *Live) !void {
        const a = l.a;
        const e = table.find(other_pc.id).?.*;
        try l.putRow(.{ .provider = e.id }, .{ .name = e.name, .note = try colsNote(a, "1 model", "", "", try std.fmt.allocPrint(a, "ready · {s}", .{other_pc.which(l.w)})), .words = try std.fmt.allocPrint(a, "ssh qwen4 zinc computer mac {s}", .{other_pc.which(l.w)}) });
    }

    /// A provider that is not set up: Enter asks for its key, here in the screen.
    fn putUnset(l: *Live, e: *const table.Entry) !void {
        const had = try l.hadOf(e);
        const state = if (had.len > 0) had else if (e.sign_in == .local) "not running here" else "";
        try l.putRow(.{ .provider = e.id }, .{ .name = e.name, .note = if (state.len == 0) "" else try colsNote(l.a, "", "", "", state), .words = try std.fmt.allocPrint(l.a, "{s} {s} {s} {s}", .{ e.id, e.name, e.note, e.env }) });
    }

    /// "key found in GROQ_API_KEY", "running on this computer"; "": neither. Nothing is sent for it.
    fn hadOf(l: *const Live, e: *const table.Entry) ![]const u8 {
        if ((e.sign_in == .key or e.sign_in == .openrouter) and l.w.found_keys and who_zig.envKey(e) != null) return std.fmt.allocPrint(l.a, "key found in {s}", .{e.env});
        const near = std.mem.eql(u8, e.id, "ollama") or std.mem.eql(u8, e.id, "lmstudio");
        return if (near and lists.answers(l.w, e.id)) "running on this computer" else "";
    }

    fn all(l: *Live) !void {
        if (l.subs) try l.put(.chats);
        for (l.gs) |*g| if (!l.helps or !g.local) for (try list.latest(l.a, g.models)) |i| try l.put(.{ .model = .{ .provider = g.id, .model = g.models[i] } });
        if (l.subs) {
            if ((l.w.zinc or l.w.installed) and l.w.now.load(.acquire) != null) try l.put(.own);
            l.at = l.rowOf(try l.subagents());
            return;
        }
        if (!l.helps) {
            try l.put(.own);
            return l.put(.connect);
        }
        if (l.w.helps()) |p| l.at = l.rowOf(.{ .model = .{ .provider = p.provider, .model = p.model } });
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
        try l.putRow(x, switch (x) {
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
            .provider, .notsetup => unreachable,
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

    /// How hard the marked one can think, and its context and price; of a provider, how it stands.
    fn below(ctx: *anyopaque, b: *board.Board, i: usize, W: usize) anyerror![]const []const board.Word {
        const l: *Live = @ptrCast(@alignCast(ctx));
        _ = l.tmp.reset(.retain_capacity);
        const a = l.tmp.allocator();
        const ai = l.actAt(i) orelse return &.{};
        const x = &ai;
        const end = if (b.short) "esc closes" else "esc back";
        b.leave = end;
        if (x.* == .subs) return a.dupe([]const board.Word, &.{&.{.{ .s = "Which model does their work. For one time say it in a message: \"use haiku for that\"." }}});
        switch (x.*) {
            .provider => |id| return l.belowProvider(a, b, id, end),
            .notsetup => {
                b.enter = "enter browses them";
                b.leave = try std.fmt.allocPrint(a, "ctrl-a add a provider   {s}", .{end});
                return a.dupe([]const board.Word, &.{&.{.{ .s = "Not set up: Enter or Ctrl+A browses them. Choosing one asks for its key here." }}});
            },
            .own, .model => {},
            else => return &.{},
        }
        b.enter = "enter switches";
        const m = try l.mind(a, x) orelse return &.{};
        var out: std.ArrayList([]const board.Word) = .empty;
        const s = try thinks.steps(a, m.of);
        const p = x.pick().?;
        const loved = l.w.s.d.favorite(try std.fmt.allocPrint(a, "{s}/{s}", .{ p.provider, p.model.id }));
        const tab_word = if (l.helps or l.subs) (if (loved) "tab unfavorite" else "tab favorite") else "tab details   ctrl-a add a provider";
        b.leave = try std.fmt.allocPrint(a, "{s}{s}   {s}", .{ if (s.len > 0) "←→ thinking   " else "", tab_word, end });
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

    /// What there is to say of a provider: how it stands, what it cost, where its key is.
    fn belowProvider(l: *Live, a: Allocator, b: *board.Board, id: []const u8, end: []const u8) anyerror![]const []const board.Word {
        const e = entryOf(l.w, id) orelse return &.{};
        const set_up = l.w.s.d.provider(id) != null or (e.sign_in == .ssh and l.w.s.d.ssh.len > 0);
        b.enter = if (set_up) "enter changes it" else "enter connects it";
        b.leave = try std.fmt.allocPrint(a, "tab details   {s}", .{end});
        var out: std.ArrayList([]const board.Word) = .empty;
        if (e.sign_in == .ssh) {
            if (!set_up) try out.append(a, &.{.{ .s = "Zinc goes on working here, on these files. What the model reads goes there, through ssh." }});
            return out.items;
        }
        if (set_up) {
            try out.append(a, try a.dupe(board.Word, &.{.{ .s = try std.fmt.allocPrint(a, "{s}: {s}.", .{ e.name, try l.providerState(id) }) }}));
            if (l.groupOf(id)) |g| if (g.spent.month > 0) {
                var b1: [24]u8 = undefined;
                var b2: [24]u8 = undefined;
                try out.append(a, try a.dupe(board.Word, &.{.{ .s = try std.fmt.allocPrint(a, "It has cost {s} today and {s} this month.", .{ who_zig.money(&b1, g.spent.today), who_zig.money(&b2, g.spent.month) }) }}));
            };
            if (l.w.s.d.provider(id)) |p| switch (p.key) {
                .none => if (e.sign_in != .local) try out.append(a, try a.dupe(board.Word, &.{.{ .s = try std.fmt.allocPrint(a, "It is at {s}, without a key.", .{table.host(e.url)}) }})) else if (e.sign_in == .local) try out.append(a, &.{.{ .s = "A server on this computer: nothing leaves it." }}),
                .env => try out.append(a, try a.dupe(board.Word, &.{.{ .s = try std.fmt.allocPrint(a, "Its key comes from {s}.", .{e.env}) }})),
                .stored, .sign_in => {},
            };
            return out.items;
        }
        const had = try l.hadOf(&e);
        if (had.len > 0) try out.append(a, try a.dupe(board.Word, &.{.{ .s = had }})) else if (e.note.len > 0) try out.append(a, try a.dupe(board.Word, &.{.{ .s = e.note }}));
        if (e.sign_in != .local) try out.append(a, &.{.{ .s = "Connecting it lets Zinc send it this chat and the code it reads." }});
        return out.items;
    }

    /// How a provider stands, for its row and the line under it: ready, not answering, key not taken.
    fn providerState(l: *Live, id: []const u8) ![]const u8 {
        const a = l.a;
        var failed: ?anyerror = null;
        var late = false;
        var asked_: bool = false;
        for (l.gs) |*g| if (std.mem.eql(u8, g.id, id)) {
            if (g.state == .failed and failed == null) failed = g.wrong;
            late = late or g.state == .late;
            asked_ = asked_ or g.state == .asked;
        };
        var state: []const u8 = if (failed) |err| short(err) else if (late) "no answer yet" else if (asked_) "asking" else "ready";
        if (failed == null and !late and !asked_) {
            const u = l.usageOf(id);
            if (u.len > 0) state = try std.fmt.allocPrint(a, "{s} · {s}", .{ state, u });
            if (l.groupOf(id)) |g| if (g.spent.today > 0) {
                var mb: [24]u8 = undefined;
                state = try std.fmt.allocPrint(a, "{s} · {s} today", .{ state, who_zig.money(&mb, g.spent.today) });
            };
        }
        return state;
    }

    fn side(ctx: *anyopaque, _: *board.Board, i: usize, up: bool) anyerror!void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        const ai = l.actAt(i) orelse return;
        var ar: std.heap.ArenaAllocator = .init(l.c.gpa);
        defer ar.deinit();
        const m = try l.mind(ar.allocator(), &ai) orelse return;
        try thinks.turn(l.w, &l.c.convo, m.by, m.of, up);
    }

    /// Tab: on the Models screen it asks for the marked row's details (the board closes, and
    /// screen() opens them); in the choice of a helper or for subagents it is a favorite, as before.
    fn onTab(ctx: *anyopaque, b: *board.Board, i: usize) anyerror!void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (l.helps or l.subs) return favTab(ctx, b, i);
        const ai = l.actAt(i) orelse return;
        l.tab_act = ai;
        b.tabbed = true;
    }

    /// A favorite, or none any more. The mark goes with it, so that a second Tab takes it back.
    fn favTab(ctx: *anyopaque, b: *board.Board, i: usize) anyerror!void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        const ai = l.actAt(i) orelse return;
        const p = ai.pick() orelse return;
        if (ai == .model) try met(l.w, p.provider);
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

/// Tab on a row: what stands behind it. A favorite for a model; for a provider, its key and going
/// (providers.one), or setting it up. Returns a provider just connected, as Enter would.
fn details(c: *Chat, w: *Who, show: anytype, l: *Live, x: Act) !?[]const u8 {
    const a = l.a;
    switch (x) {
        .own, .model => {
            const p = x.pick().?;
            const loved = w.s.d.favorite(try std.fmt.allocPrint(a, "{s}/{s}", .{ p.provider, p.model.id }));
            const costs = try l.costs(a, &x);
            const state = if (x == .own) try l.ownState() else try l.stateOf(&x.model);
            const place = if (x == .own) other_pc.place(w) else l.placeOf(&x.model);
            var note: std.ArrayList(u8) = .empty;
            for ([_][]const u8{ place, costs, state }) |s| if (s.len > 0) try note.print(a, "{s}{s}", .{ if (note.items.len > 0) " " else "", s });
            const label = if (x == .own) w.ownName() else l.called(&x.model);
            const i = try pick(c, show, .{ .text = label, .note = note.items, .choices = &.{
                .{ .label = if (loved) "Unfavorite" else "Favorite", .note = "It stands at the top of the Models screen." },
                .{ .label = "Back" },
            }, .other = "" }) orelse return null;
            if (i != 0) return null;
            if (x == .model) try met(w, p.provider);
            const now = try w.s.favor(p.provider, p.model);
            try c.note("{s} is {s}a favorite.", .{ label, if (now) "" else "no longer " });
            return null;
        },
        .provider => |id| {
            const e = entryOf(w, id) orelse return null;
            if (w.s.d.provider(id) != null and e.sign_in != .ssh) return providers.one(c, w, a, show, id);
            const had = try l.hadOf(&e);
            var note: std.ArrayList(u8) = .empty;
            try note.appendSlice(a, e.note);
            if (had.len > 0) try note.print(a, "{s}{s}. Enter takes it without asking.", .{ if (note.items.len > 0) " " else "", had });
            const i = try pick(c, show, .{ .text = e.name, .note = note.items, .choices = &.{
                .{ .label = if (e.sign_in == .ssh) "Use it" else "Set it up" },
                .{ .label = "Back" },
            }, .other = "" }) orelse return null;
            if (i != 0) return null;
            return providers.connect(c, w, a, show, e, true);
        },
        else => return null,
    }
}

/// `query`: typed already. `new`: the provider that was just connected; and what was said of it.
/// Both /model and /providers open this screen.
pub fn screen(c: *Chat, w: *Who, query: []const u8, new: []const u8, came: []const u8) !void {
    const show = c.disp.panel.?;
    var say: std.ArrayList(u8) = .empty; // what came of the last step: it stands over the list
    defer say.deinit(c.gpa);
    try say.appendSlice(c.gpa, came);
    var first = try c.gpa.dupe(u8, new);
    defer c.gpa.free(first);
    var typed = query;
    var owned_typed: ?[]u8 = null;
    defer if (owned_typed) |o| c.gpa.free(o);
    var start_short = query.len == 0 and new.len == 0; // (a provider just connected: straight to its models)
    var start_prov = false;
    var again: ?Act = null;
    const was = c.convo.think;
    defer c.notes_to = null;
    // plan use, where a provider reports it: asked once here, as /usage asks it there
    var use_ar = std.heap.ArenaAllocator.init(c.gpa);
    defer use_ar.deinit();
    var uses: std.ArrayList(Use) = .empty;
    const want_use = for (w.s.d.providers) |*p| {
        if (std.mem.eql(u8, p.id, "opencode-go") or std.mem.eql(u8, p.id, "chatgpt")) break true;
    } else false;
    if (want_use) {
        const s = c.sink();
        if (s.tool_start) |f| try f(s.ctx, "Looking up use");
        defer c.disp.stopLive();
        for (w.s.d.providers) |*p| if (std.mem.eql(u8, p.id, "opencode-go") or std.mem.eql(u8, p.id, "chatgpt")) {
            const line = remote_info.shortUse(w, use_ar.allocator(), p.id);
            if (line.len > 0) try uses.append(use_ar.allocator(), .{ .id = try use_ar.allocator().dupe(u8, p.id), .line = line });
        };
    }
    while (true) {
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        try lists.begin(w);
        var l: Live = .{ .c = c, .w = w, .a = a, .new = first, .use = uses.items, .again = again, .providers_only = start_prov, .tmp = .init(c.gpa) };
        defer l.tmp.deinit();
        var b: board.Board = .{ .gpa = c.gpa, .title = "Models", .short = start_short, .say = std.mem.trim(u8, say.items, " ") };
        defer b.deinit();
        l.on(&b);
        try l.fill(&b, false);
        if (typed.len > 0) try b.search(typed);
        if (owned_typed) |o| {
            c.gpa.free(o);
            owned_typed = null;
        }
        typed = "";
        const keep_q = try c.gpa.dupe(u8, b.query.items);
        defer c.gpa.free(keep_q);
        const was_short = b.short;
        const was_prov = l.providers_only;
        again = null;
        start_short = true;
        start_prov = false;
        const got = board.show(&b, show);
        if (got == null and l.tab_act == null) return thinksNow(c, was);
        say.clearRetainingCapacity();
        c.notes_to = &say;
        var stay_again: ?Act = if (got) |r| l.actAt(r) else l.tab_act;
        var stay_short = was_short;
        var stay_prov = was_prov;
        var stay_typed: []const u8 = keep_q;
        if (l.tab_act) |x| {
            if (try details(c, w, show, &l, x)) |id| {
                if (std.mem.eql(u8, id, other_pc.id)) {
                    c.notes_to = null;
                    return own(c, w, false);
                }
                const nx = try c.gpa.dupe(u8, id);
                c.gpa.free(first);
                first = nx;
                stay_again = null;
                stay_short = false;
                stay_prov = false;
                stay_typed = "";
            }
        } else switch (stay_again.?) {
            .model => |f| if (try allowed(c, w, f)) {
                try met(w, f.provider);
                c.notes_to = null;
                if (try choose(c, w, f)) return;
            },
            .own => {
                const stands_ = try ready(c, w, false);
                if (stands_ or begin.now.load(.acquire) != null) {
                    c.notes_to = null;
                    return if (stands_) answersNow(c, w) else begin.say(c, w);
                }
            },
            .provider => |id| if (entryOf(w, id)) |en| {
                const set_up = w.s.d.provider(id) != null or (en.sign_in == .ssh and w.s.d.ssh.len > 0);
                if (set_up and en.sign_in != .ssh) {
                    if (try providers.one(c, w, a, show, id)) |nid| {
                        const nx = try c.gpa.dupe(u8, nid);
                        c.gpa.free(first);
                        first = nx;
                    }
                } else if (try providers.connect(c, w, a, show, en, true)) |nid| {
                    if (std.mem.eql(u8, nid, other_pc.id)) {
                        c.notes_to = null;
                        return own(c, w, false);
                    }
                    const nx = try c.gpa.dupe(u8, nid);
                    c.gpa.free(first);
                    first = nx;
                    stay_again = null;
                    stay_short = false;
                    stay_prov = false;
                    stay_typed = "";
                }
            },
            .notsetup, .connect => {
                stay_again = null;
                stay_short = false;
                stay_prov = true;
                stay_typed = "";
            },
            .subs => try subagents(c, w, show),
            .more, .chats => {},
        }
        again = stay_again;
        start_short = stay_short;
        start_prov = stay_prov;
        const kept = try c.gpa.dupe(u8, stay_typed);
        if (owned_typed) |old| c.gpa.free(old);
        owned_typed = kept;
        typed = kept;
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
    const got = board.show(&b, show) orelse return null;
    const ai = l.actAt(got) orelse return null;
    const x = ai.model;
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
    const got = board.show(&b, show) orelse return;
    const ai = l.actAt(got) orelse return;
    const x = ai;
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

/// The columns after a name: where, price in/out, context, and how it stands, each padded so
/// the columns line up down the screen. A part longer than its column pushes the rest right.
pub fn colsNote(a: Allocator, p1: []const u8, p2: []const u8, p3: []const u8, p4: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try field(a, &out, p1, 14);
    try out.append(a, ' ');
    try field(a, &out, p2, 10);
    try out.append(a, ' ');
    try field(a, &out, p3, 6);
    try out.append(a, ' ');
    try out.appendSlice(a, p4);
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
    return out.items;
}

fn field(a: Allocator, out: *std.ArrayList(u8), s: []const u8, width: usize) !void {
    try out.appendSlice(a, s);
    var w = @import("../screen/text.zig").width(s);
    while (w < width) : (w += 1) try out.append(a, ' ');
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
fn own(c: *Chat, w: *Who, force: bool) !void {
    if (try ready(c, w, force)) return answersNow(c, w);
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
fn ready(c: *Chat, w: *Who, force: bool) !bool {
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
    if (try begin.pick(c, w, ar.allocator(), force)) |no| try c.note("{s}{s}", .{ no, if (force) "" else " /model qwen force tries again, skipping the memory check." });
    return false;
}

/// Whether somebody still listens where Zinc's server was.
fn stands(port: u16) bool {
    const hc = @import("../../commands/server/hclient.zig");
    const fd = hc.connect(port, 3) orelse return false;
    _ = libc.close(fd);
    return true;
}

/// What it costs, in dollars, for `m` to read a chat of `tokens` anew: nothing when the
/// destination is free (a plan, this computer) or its price is not known.
pub fn switchFee(m: *const Model, e: *const table.Entry, tokens: usize, hour: bool) f64 {
    if (e.plan or e.sign_in == .local) return 0;
    if (m.price == null) return 0;
    return m.anew(tokens, hour and e.format == .messages);
}

/// A long chat: writing it anew on the next model is a fee worth a question.
pub fn wantCompact(tokens: usize, fee: f64) bool {
    return tokens >= 32_768 and fee >= 0.05;
}

/// In a long chat, compacting on the model that has it (its cache there) is cheaper than writing
/// the whole chat into the next model's cache. False: the switch is not made.
fn offerCompact(c: *Chat, w: *Who, x: Found) !bool {
    const show = c.disp.panel orelse return true;
    const old = w.now.load(.acquire);
    if (old) |n| if (std.mem.eql(u8, n.entry.id, x.provider) and std.mem.eql(u8, n.model.id, x.model.id)) return true;
    if (old == null and !w.zinc) return true; // (nobody there to compact on)
    const tokens = c.eng.last().context;
    const e = entryOf(w, x.provider) orelse return true;
    const fee = switchFee(&x.model, &e, tokens, c.eng.remote.hour);
    if (!wantCompact(tokens, fee)) return true;
    var ar = std.heap.ArenaAllocator.init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var fb: [24]u8 = undefined;
    var tb: [16]u8 = undefined;
    const fee_s = who_zig.money(&fb, fee);
    const old_label = if (old) |n| n.model.label() else w.ownName();
    const i = try pick(c, show, .{
        .text = try std.fmt.allocPrint(a, "This chat is long ({s} tokens). Compact it on {s} first?", .{ stats_line.count(&tb, tokens), old_label }),
        .note = try std.fmt.allocPrint(a, "Compacting there reads its cache. {s} then reads only the summary, not {s} to write this chat there. /undo brings it back.", .{ x.model.label(), fee_s }),
        .choices = &.{
            .{ .label = "Compact first, then switch" },
            .{ .label = "Just switch", .note = try std.fmt.allocPrint(a, "About {s} to write it there.", .{fee_s}) },
        },
        .other = "",
    }) orelse return false;
    if (i == 0) @import("../saved_chats/shorten.zig").run(c, "", null, true) catch |err| if (err != error.ReplyFailed) return err;
    return true;
}

/// `x` answers from now on. False: it does not (not allowed, or the compacting was not wanted).
pub fn choose(c: *Chat, w: *Who, x: Found) !bool {
    if (!try allowed(c, w, x)) return false;
    if (!try offerCompact(c, w, x)) return false;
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
    return true;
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

test {
    _ = @import("models_test.zig");
}

test "models screen: the columns line up, and a long chat is compacted only when writing it is dear" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const x = try colsNote(a, "this computer", "free", "128K", "ready");
    const y = try colsNote(a, "Anthropic", "$3/$15", "1M", "ready · $12 left");
    const z = try colsNote(a, "14 models", "", "", "ready · 38% used");
    try t.expectEqual(std.mem.indexOf(u8, x, "ready").?, std.mem.indexOf(u8, y, "ready").?);
    try t.expectEqual(std.mem.indexOf(u8, x, "ready").?, std.mem.indexOf(u8, z, "ready").?);
    try t.expectEqual(std.mem.indexOf(u8, x, "free").?, std.mem.indexOf(u8, y, "$3/$15").?);
    try t.expectEqual(std.mem.indexOf(u8, x, "128K").?, std.mem.indexOf(u8, y, "1M").?);
    const m: Model = .{ .id = "x", .price = .{ .in = 5, .out = 25 } };
    const free: Model = .{ .id = "y", .price = .{} };
    const far: table.Entry = .{ .id = "p", .name = "P", .url = "https://p.example/v1" };
    var plan = far;
    plan.plan = true;
    var local = far;
    local.sign_in = .local;
    try t.expectApproxEqAbs(@as(f64, 0.5), switchFee(&m, &far, 100_000, false), 1e-9);
    try t.expectEqual(@as(f64, 0), switchFee(&m, &plan, 100_000, false));
    try t.expectEqual(@as(f64, 0), switchFee(&m, &local, 100_000, false));
    try t.expectEqual(@as(f64, 0), switchFee(&free, &far, 100_000, false));
    try t.expect(!wantCompact(32_767, 99));
    try t.expect(!wantCompact(32_768, 0.049));
    try t.expect(wantCompact(32_768, 0.05));
    try t.expect(!wantCompact(0, 99));
}
