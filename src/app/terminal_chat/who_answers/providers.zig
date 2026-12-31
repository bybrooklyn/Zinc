//! The list of providers, behind /providers and the last row of the Models screen (models.zig):
//! connect one, change its key, remove it.
//! Connecting one is the user's yes to send it their code. Nothing here ends in a dead end: what
//! goes wrong is said, and the step can be done again.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Chat = @import("../repl.zig").Chat;
const panel = @import("../screen/panel.zig");
const board = @import("../screen/board.zig");
const pick = @import("../slash_commands/prefs.zig").pick;
const lists = @import("lists.zig");
const models = @import("models.zig");
const signin = @import("signin.zig");
const other_pc = @import("other_pc.zig");
const spend = @import("spend.zig");
const who_zig = @import("who.zig");
const Who = who_zig.Who;
const table = @import("../../other_ai_providers/models/table.zig");
const store = @import("../../other_ai_providers/models/store.zig");
const list = @import("../../other_ai_providers/models/models.zig");
const Model = @import("../../other_ai_providers/models/model.zig").Model;
const keys = @import("../../other_ai_providers/sign_in/keys.zig");
const oauth = @import("../../other_ai_providers/sign_in/oauth.zig");
const term = @import("../screen/term.zig");

/// "/providers": the list; "/providers groq", "/providers box:8000", "/providers me@pc" (over ssh):
/// connect that one. Then its models.
pub fn run(c: *Chat, arg: []const u8) !void {
    const w = (if (c.eng == .remote) c.eng.remote.who else null) orelse return c.note("/providers works in zinc's own chat, not with --local.", .{});
    const show = c.disp.panel orelse return c.note("/providers needs a terminal it can draw in.", .{});
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var say: std.ArrayList(u8) = .empty;
    defer say.deinit(c.gpa);
    c.notes_to = &say;
    defer c.notes_to = null;
    const id = id: {
        if (arg.len == 0) break :id null;
        for (table.all) |*e| if (std.ascii.eqlIgnoreCase(arg, e.id) or std.ascii.eqlIgnoreCase(arg, e.name)) break :id try connect(c, w, a, show, e.*, false);
        if (std.mem.indexOfScalar(u8, arg, '@') != null and std.mem.indexOfScalar(u8, arg, '/') == null) break :id try other_pc.connect(c, w, a, show, arg);
        if (std.mem.indexOfAny(u8, arg, ":/") != null) if (try table.address(a, arg)) |u| break :id try own(c, w, a, show, u);
        try c.note("Zinc does not know {s}. Any address works, too.", .{arg});
        break :id null;
    } orelse try screen(c, w, show, &say) orelse return;
    c.notes_to = null;
    if (std.mem.eql(u8, id, other_pc.id)) return models.run(c, "zinc"); // (one model, and nothing to pick)
    return models.screen(c, w, "", id, say.items);
}

/// One that is connected: its key, and what it cost. Its id when it was connected anew.
fn one(c: *Chat, w: *Who, a: Allocator, show: anytype, id: []const u8) !?[]const u8 {
    const p = w.s.d.provider(id) orelse return null;
    const e = p.entry();
    const day = spend.today();
    const s = spend.of(spend.month(a, w.io, w.data, day), id, day);
    var b1: [24]u8 = undefined;
    var b2: [24]u8 = undefined;
    const cost = if (e.sign_in == .local) "" else if (e.plan) "It uses your ChatGPT plan: https://chatgpt.com/settings/usage" else if (s.month == 0) "It has cost nothing this month." else try std.fmt.allocPrint(a, "It has cost {s} today and {s} this month.", .{ who_zig.money(&b1, s.today), who_zig.money(&b2, s.month) });
    const key = switch (p.key) {
        .none => try std.fmt.allocPrint(a, "It is at {s}, without a key. ", .{table.host(e.url)}),
        .stored => "",
        .env => try std.fmt.allocPrint(a, "Its key comes from {s}. ", .{e.env}),
        .sign_in => "",
    };
    const i = try pick(c, show, .{ .text = e.name, .note = try std.mem.concat(a, u8, &.{ key, cost }), .choices = &.{
        .{ .label = switch (p.key) {
            .sign_in => "Sign in again",
            .none => "Look for its models again",
            else => "Give it another key",
        } },
        .{ .label = "Remove it", .note = if (p.key == .stored or p.key == .sign_in) "Its key goes, too." else "" },
        .{ .label = "Back" },
    }, .other = "" }) orelse return null;
    if (i == 0) return connect(c, w, a, show, e, false);
    if (i == 1) try remove(c, w, a, id, e.name);
    return null;
}

fn remove(c: *Chat, w: *Who, a: Allocator, id_: []const u8, name: []const u8) !void {
    const id = try a.dupe(u8, id_);
    const kind = w.s.d.provider(id).?.key;
    const told = if (kind == .sign_in) (try w.holder()).leave(null) else true;
    if (kind == .stored or kind == .sign_in) w.keys.drop(a, id);
    const answered = if (w.now.load(.acquire)) |x| std.mem.startsWith(u8, x.by, id) and x.by[id.len] == '/' else false;
    try w.s.remove(id);
    w.forget(id);
    w.unlist(id);
    if (answered) w.answers(c.eng.remote, null);
    try c.changed();
    try c.note("{s} is removed.{s}{s}", .{
        name,
        if (told) "" else " OpenAI could not be told: end it in ChatGPT's settings, too.",
        if (!answered) "" else if (w.zinc) " Zinc's own model answers again." else " Nobody answers now: /model picks one.",
    });
}

/// The list: what is connected, then what can be.
const Live = struct {
    w: *Who,
    a: Allocator,
    rows: std.ArrayList(board.Row) = .empty,
    of: std.ArrayList(table.Entry) = .empty,

    fn look(ctx: *anyopaque, b: *board.Board) anyerror!void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (!try lists.settle(l.w)) return;
        const was = if (b.moved and b.cur < l.of.items.len) l.of.items[b.cur].id else ""; // (the marked one stays marked)
        try l.fill(b, b.cur);
        for (l.of.items, 0..) |e, i| if (std.mem.eql(u8, e.id, was)) {
            b.cur = i;
        };
    }

    fn fill(l: *Live, b: *board.Board, cur: usize) !void {
        l.rows = .empty;
        l.of = .empty;
        const gs = try lists.groups(l.w, l.a, "");
        for (l.w.s.d.providers) |*p| {
            const e = p.entry();
            const g = for (gs) |*g| {
                if (std.mem.eql(u8, g.id, p.id)) break g;
            } else continue;
            const is = switch (g.state) {
                .failed => models.short(g.wrong),
                .late => "no answer yet",
                else => "connected",
            };
            var m: [24]u8 = undefined;
            try l.put(e, if (g.spent.today > 0) try std.fmt.allocPrint(l.a, "{s}, {s} today", .{ is, who_zig.money(&m, g.spent.today) }) else is);
        }
        const pc = l.w.s.d.ssh.len > 0;
        if (pc) try l.put(table.find(other_pc.id).?.*, try std.fmt.allocPrint(l.a, "connected, {s}", .{other_pc.which(l.w)}));
        // what this computer has already stands first
        for ([_]bool{ true, false }) |first| for (table.all) |*e| if (l.w.s.d.provider(e.id) == null and !(pc and e.sign_in == .ssh)) {
            const got = try l.had(e);
            if ((got.len > 0) == first) try l.put(e.*, if (first) got else e.note);
        };
        b.hint = try std.fmt.allocPrint(l.a, "type a name, {d} in all", .{l.rows.items.len});
        try b.renew(l.rows.items, cur);
    }

    /// "key found in GROQ_API_KEY", "running on this computer"; "": neither. Nothing is sent for it.
    fn had(l: *Live, e: *const table.Entry) ![]const u8 {
        if ((e.sign_in == .key or e.sign_in == .openrouter) and l.w.found_keys and who_zig.envKey(e) != null) return std.fmt.allocPrint(l.a, "key found in {s}", .{e.env});
        const near = std.mem.eql(u8, e.id, "ollama") or std.mem.eql(u8, e.id, "lmstudio");
        return if (near and lists.answers(l.w, e.id)) "running on this computer" else "";
    }

    fn put(l: *Live, e: table.Entry, note: []const u8) !void {
        try l.rows.append(l.a, .{ .name = e.name, .note = note, .words = if (e.sign_in == .ssh) "ssh qwen4 zinc computer mac" else e.id });
        try l.of.append(l.a, e);
    }

    fn below(ctx: *anyopaque, b: *board.Board, i: usize, _: usize) anyerror![]const []const board.Word {
        const l: *Live = @ptrCast(@alignCast(ctx));
        const e = &l.of.items[i];
        const on = l.w.s.d.provider(e.id) != null or (e.sign_in == .ssh and l.w.s.d.ssh.len > 0);
        b.enter = if (on) "enter changes it" else "enter connects it";
        if (e.sign_in == .ssh) return if (on) &.{} else &.{&.{.{ .s = "Zinc goes on working here, on these files. What the model reads goes there, through ssh." }}};
        return if (on or e.sign_in == .local) &.{} else &.{&.{.{ .s = "Connecting it lets Zinc send it this chat and the code it reads." }}};
    }
};

/// All providers. The one that was connected now; null: the user went back.
pub fn screen(c: *Chat, w: *Who, show: anytype, say: *std.ArrayList(u8)) !?[]const u8 {
    var cur: usize = 0;
    while (true) {
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        try lists.begin(w);
        var l: Live = .{ .w = w, .a = a };
        var b: board.Board = .{ .gpa = c.gpa, .title = "Providers", .say = std.mem.trim(u8, say.items, " "), .leave = "esc back" };
        defer b.deinit();
        b.live = .{ .ctx = &l, .f = Live.look };
        b.more = .{ .ctx = &l, .below = Live.below };
        try l.fill(&b, cur);
        const got = board.show(&b, show);
        say.clearRetainingCapacity();
        cur = got orelse return null;
        const e = l.of.items[cur];
        if (try if (w.s.d.provider(e.id) != null) one(c, w, a, show, e.id) else connect(c, w, a, show, e, true)) |id| return try w.ar.allocator().dupe(u8, id);
    }
}

/// "OpenRouter, ChatGPT, Ollama and 35 more": what is not connected.
pub fn others(a: Allocator, w: *const Who, some: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    for (table.all) |*e| if (w.s.d.provider(e.id) == null and e.sign_in != .address and e.sign_in != .ssh) {
        n += 1;
        if (n <= some) try out.print(a, "{s}{s}", .{ if (n > 1) ", " else "", e.name });
    };
    if (n > some) try out.print(a, " and {d} more", .{n - some});
    return out.items;
}

/// A word that is typed in the panel; null: the user left, or typed nothing.
pub fn typed(c: *Chat, a: Allocator, show: anytype, ask: []const u8, note: []const u8, other: []const u8, secret: bool) !?[]u8 {
    const q = [_]panel.Question{.{ .text = ask, .note = note, .choices = &.{}, .other = other, .secret = secret }};
    var p: panel.Panel = .init(c.gpa, "", &q);
    p.own = true;
    defer p.deinit();
    show.f(show.ctx, &p);
    if (p.state != .done or p.words(0).len == 0) return null;
    return try a.dupe(u8, p.words(0));
}

/// A key that is pasted; what was wrong with the last one stands over the line. `url`: the key
/// page of a provider in the built-in list, which Enter on the empty line opens; "": none.
pub fn askKey(c: *Chat, a: Allocator, show: anytype, ask: []const u8, page: []const u8, url: []const u8, wrong: *[]const u8) !?[]const u8 {
    var note = page;
    while (true) {
        const q = [_]panel.Question{.{ .text = ask, .note = if (wrong.len > 0) wrong.* else note, .choices = &.{}, .other = "the key; it does not show", .secret = true, .blank = url.len > 0 }};
        var p: panel.Panel = .init(c.gpa, "", &q);
        p.own = true;
        defer p.deinit();
        show.f(show.ctx, &p);
        if (p.state != .done) return null;
        if (p.words(0).len == 0) {
            if (url.len == 0) return null;
            wrong.* = "";
            note = if (!term.far() and oauth.browse(c.io, url)) "Opened the key page in your browser. Copy the key and paste it here." else try std.fmt.allocPrint(a, "No browser could be opened from here. The key is made at {s}", .{url});
            continue;
        }
        if (keys.tidy(try a.dupe(u8, p.words(0)))) |k| return k;
        wrong.* = "That is not a key. Copy all of it, and nothing else.";
    }
}

/// Connect `e`; its id when it is. Null: the user left, or it was said what went wrong.
/// `quick`: a key that is in the environment is taken without asking (its row said so).
pub fn connect(c: *Chat, w: *Who, a: Allocator, show: anytype, e: table.Entry, quick: bool) !?[]const u8 {
    switch (e.sign_in) {
        .ssh => return other_pc.connect(c, w, a, show, ""),
        .address => {
            if (e.url.len > 0) return own(c, w, a, show, e.url);
            const s = try typed(c, a, show, "Where is it?", "A server that speaks like OpenAI or Anthropic. One on this computer counts as near: if it passes chats on, as LiteLLM does, Zinc cannot see that.", "http://localhost:8000/v1", false) orelse return null;
            return at(c, w, a, show, s);
        },
        .local => {
            const l = models.ask(c, w, &e, "") catch |x| {
                if (x == error.Interrupted) return null;
                const s = try typed(c, a, show, try std.fmt.allocPrint(a, "Where is {s}?", .{e.name}), try std.fmt.allocPrint(a, "It does not answer at {s}. Start it and try again, or give its address.", .{table.host(e.url)}), e.url, false) orelse return null;
                return at(c, w, a, show, s);
            };
            if (l.len == 0) return nothing(c, e.name);
            try w.s.connect(.{ .id = e.id, .passes = if (w.s.d.provider(e.id)) |p| p.passes else false });
            return e.id;
        },
        .chatgpt => {
            const s = try signin.plan(c, w, a, show) orelse return null;
            _ = models.ask(c, w, &e, s) catch |x| return no(c, e.name, x);
            try w.s.connect(.{ .id = e.id, .key = .sign_in });
            w.forget(e.id);
            try c.note("You're using your ChatGPT plan. What Zinc asks counts there; see and limit it at https://chatgpt.com/settings/usage.", .{});
            return e.id;
        },
        .key, .openrouter => {},
    }
    // a key: made in the browser, from the environment, or pasted
    const Way = enum { browser, env, paste };
    var cs: [3]panel.Choice = undefined;
    var ways: [3]Way = undefined;
    var n: usize = 0;
    const env = who_zig.envKey(&e);
    if (e.sign_in == .openrouter) {
        cs[n] = .{ .label = "Sign in with the browser", .note = "OpenRouter makes a key for Zinc, which you can take back there." };
        ways[n] = .browser;
        n += 1;
    }
    if (env != null) {
        cs[n] = .{ .label = try std.fmt.allocPrint(a, "Use the key in {s}", .{e.env}), .note = "It stays there; Zinc reads it when it starts." };
        ways[n] = .env;
        n += 1;
    }
    cs[n] = .{ .label = "Paste a key", .note = e.keys };
    ways[n] = .paste;
    n += 1;
    const url = if (table.find(e.id)) |x| x.keys else ""; // (the built-in list's alone)
    var wrong: []const u8 = "";
    var at_env = if (quick) std.mem.indexOfScalar(Way, ways[0..n], .env) else null;
    while (true) {
        const i = if (at_env) |x| x else if (n == 1) 0 else try pick(c, show, .{ .text = try std.fmt.allocPrint(a, "How should Zinc connect to {s}?", .{e.name}), .note = wrong, .choices = cs[0..n], .other = "" }) orelse return null;
        const key = switch (ways[i]) {
            .env => env.?,
            .browser => try signin.openRouter(c, w, a, show) orelse return null,
            .paste => try askKey(c, a, show, try std.fmt.allocPrint(a, "Paste your {s} key", .{e.name}), try std.fmt.allocPrint(a, "{s}: {s}", .{ if (url.len > 0) "Enter on the empty line opens the key page" else "It is made here", if (url.len > 0) url else e.keys }), url, &wrong) orelse if (n == 1) return null else {
                wrong = "";
                continue;
            },
        };
        at_env = null; // (one try; what is wrong with it is asked about)
        // it is tried at once
        const l = l: {
            list.check(a, &w.wire, &e, key, signin.stopOf(c)) catch |x| if (x == error.Refused) break :l error.Refused;
            break :l models.ask(c, w, &e, key);
        } catch |x| {
            if (x != error.Refused) return no(c, e.name, x);
            wrong = try std.fmt.allocPrint(a, "{s} does not take that key. A new one is made here: {s}", .{ e.name, e.keys });
            continue;
        };
        if (l.len == 0) return nothing(c, e.name);
        if (ways[i] == .env) {
            try w.s.connect(.{ .id = e.id, .key = .env });
            try c.note("{s} is connected.", .{e.name});
        } else {
            const place = w.keys.put(a, e.id, key) catch |x| {
                try c.note("The key could not be kept in {s} ({s}).", .{ w.keys.file, @errorName(x) });
                return null;
            };
            try w.s.connect(.{ .id = e.id, .key = .stored });
            try c.note("{s} is connected. Its key is in {s}{s}.", .{ e.name, if (place == .keyring) "your system's keyring" else w.keys.file, if (place == .keyring) "" else ", which only you can read" });
        }
        w.forget(e.id);
        return e.id;
    }
}

fn no(c: *Chat, name: []const u8, e: anyerror) !?[]const u8 {
    if (e != error.Interrupted) try c.note("{s} is not connected: {s}.", .{ name, models.why(e) });
    return null;
}

fn nothing(c: *Chat, name: []const u8) !?[]const u8 {
    try c.note("{s} is not connected: it has no model that can work with tools.", .{name});
    return null;
}

fn at(c: *Chat, w: *Who, a: Allocator, show: anytype, s: []const u8) !?[]const u8 {
    const u = try table.address(a, s) orelse {
        try c.note("{s} is not an address Zinc can use.", .{s});
        return null;
    };
    return own(c, w, a, show, u);
}

/// An address of the user's own: what it has, and whether it wants a key, it says itself.
fn own(c: *Chat, w: *Who, a: Allocator, show: anytype, url: []const u8) !?[]const u8 {
    const keep = w.ar.allocator();
    var e: table.Entry = .{ .id = try store.idOf(keep, url), .name = try keep.dupe(u8, table.host(url)), .url = try keep.dupe(u8, url), .sign_in = .address };
    if (std.mem.indexOf(u8, url, "anthropic") != null) e.format = .messages;
    var key: []const u8 = "";
    var wrong: []const u8 = "";
    var more = std.mem.indexOf(u8, url, "/v1") == null; // "localhost:8000" is mostly meant as "localhost:8000/v1"
    const l = while (true) break models.ask(c, w, &e, key) catch |x| switch (x) {
        error.Refused => {
            if (key.len > 0) wrong = "It does not take that key.";
            key = try askKey(c, a, show, try std.fmt.allocPrint(a, "{s} wants a key", .{e.name}), "", "", &wrong) orelse return null;
            continue;
        },
        error.NoList, error.BadList => {
            e.url = if (more) try std.mem.concat(keep, u8, &.{ url, "/v1" }) else try keep.dupe(u8, url);
            if (more) {
                more = false;
                continue;
            }
            const m = try typed(c, a, show, "What is the model's name?", "This server does not say which it has.", "its name, as the server knows it", false) orelse return null;
            const mine = try keep.dupe(Model, &.{.{ .id = try keep.dupe(u8, m) }});
            try w.lists.append(keep, .{ .id = e.id, .models = mine });
            break mine;
        },
        else => return no(c, e.name, x),
    } else unreachable;
    if (l.len == 0) return nothing(c, e.name);
    if (key.len > 0) _ = w.keys.put(a, e.id, key) catch |x| {
        try c.note("The key could not be kept in {s} ({s}).", .{ w.keys.file, @errorName(x) });
        return null;
    };
    try w.s.connect(.{ .id = e.id, .name = e.name, .url = e.url, .format = e.format, .key = if (key.len > 0) .stored else .none });
    w.forget(e.id);
    try c.note("{s} is connected.", .{e.name});
    if (!table.here(e.url) and std.mem.startsWith(u8, e.url, "http://")) try c.note("The way to it is not encrypted: whoever is between can read along. In your own network that may be fine.", .{});
    return e.id;
}

test {
    _ = @import("providers_test.zig");
}
