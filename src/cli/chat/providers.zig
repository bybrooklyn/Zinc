//! /providers: connect a provider, change its key, remove it, and say whether Zinc's own
//! model may ask others. Connecting one is the user's yes to send it their code.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Chat = @import("repl.zig").Chat;
const panel = @import("panel.zig");
const finder = @import("finder.zig");
const pick = @import("prefs.zig").pick;
const models = @import("models.zig");
const signin = @import("signin.zig");
const who_zig = @import("who.zig");
const Who = who_zig.Who;
const table = @import("../providers/table.zig");
const store = @import("../providers/store.zig");
const list = @import("../providers/models.zig");
const Model = @import("../providers/model.zig").Model;
const keys = @import("../providers/keys.zig");

pub fn run(c: *Chat, arg: []const u8) !void {
    const w = (if (c.eng == .remote) c.eng.remote.who else null) orelse return c.note("/providers works in zinc's own chat, not with --local.", .{});
    const show = c.disp.panel orelse return c.note("/providers needs a terminal it can draw in.", .{});
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const d = &w.s.d;
    if (arg.len > 0 or d.providers.len == 0) return add(c, w, a, show, arg);
    const n = @min(d.providers.len, panel.max_choices - 3);
    const cs = try a.alloc(panel.Choice, n + 3);
    for (d.providers[0..n], cs[0..n]) |*p, *x| {
        const e = p.entry();
        x.* = .{ .label = try std.fmt.allocPrint(a, "{s: <22}{s}{s}", .{ e.name, switch (p.key) {
            .none => table.host(e.url),
            .stored => "with a key",
            .env => "with the key in ",
            .sign_in => "signed in",
        }, if (p.key == .env) e.env else "" }) };
    }
    const h = w.helps();
    cs[n] = .{ .label = "Add another" };
    cs[n + 1] = .{ .label = try std.fmt.allocPrint(a, "{s: <22}{s}", .{ "Helps when stuck", if (h) |x| x.model.label() else "nobody" }) };
    cs[n + 2] = .{ .label = try std.fmt.allocPrint(a, "{s: <22}{s}", .{ "Zinc may ask others", switch (d.advice) {
        .unasked => "asks you once",
        .yes => "yes",
        .no => "no",
    } }) };
    const i = try pick(c, show, .{ .text = "Providers", .note = "/model says which model answers.", .choices = cs, .other = "" }) orelse return;
    if (i < n) return one(c, w, a, show, &d.providers[i]);
    if (i == n) return add(c, w, a, show, "");
    if (i == n + 1) {
        const all = try models.every(c, w, a);
        const l = try a.alloc(panel.Choice, all.len);
        for (all, l) |x, *y| y.* = .{ .label = try std.fmt.allocPrint(a, "{s}   {s}", .{ x.model.label(), d.provider(x.provider).?.entry().name }) };
        const k = try finder.pick(c.gpa, show, "Which model should help when Zinc's own is stuck?", l, "") orelse return;
        return help(c, w, all[k]);
    }
    const j = try pick(c, show, .{ .text = "May Zinc's own model ask other models when it is stuck, and give them subagents?", .choices = &.{ .{ .label = "Yes, whenever it helps" }, .{ .label = "No, it works alone" }, .{ .label = "Ask me, once" } }, .other = "", .at = switch (d.advice) {
        .yes => 0,
        .no => 1,
        .unasked => 2,
    } }) orelse return;
    d.advice = ([_]@TypeOf(d.advice){ .yes, .no, .unasked })[j];
    try w.s.save();
    try c.changed();
    try c.note("{s}", .{([_][]const u8{ "It may ask them from now on.", "It works alone from now on.", "It asks you the next time." })[j]});
}

fn help(c: *Chat, w: *Who, x: models.Found) !void {
    w.s.d.helper = try w.s.use(x.provider, x.model);
    try w.s.save();
    try c.changed();
    try c.note("{s} helps when Zinc's own model is stuck.{s}", .{ x.model.label(), if (w.s.d.advice == .unasked) " The first time you are asked whether it may." else "" });
}

/// A connected one.
fn one(c: *Chat, w: *Who, a: Allocator, show: anytype, p: *const store.Provider) !void {
    const e = p.entry();
    const id = try a.dupe(u8, p.id);
    const again = switch (p.key) {
        .sign_in => "Sign in again",
        .none => "Look for its models again",
        else => "Give it a new key",
    };
    const i = try pick(c, show, .{ .text = e.name, .note = e.url, .choices = &.{ .{ .label = "Pick one of its models" }, .{ .label = again }, .{ .label = "Remove it", .note = "Its key goes, too." } }, .other = "" }) orelse return;
    if (i == 0) return after(c, w, a, show, id, models.of(c, w, p) catch |x| return c.fail("{s}: {s}", .{ e.name, models.why(x) }));
    if (i == 1) return connect(c, w, a, show, e);
    const told = if (p.key == .sign_in) (try w.holder()).leave(null) else true;
    if (p.key == .stored or p.key == .sign_in) w.keys.drop(a, id);
    const answered = if (w.now.load(.acquire)) |x| std.mem.startsWith(u8, x.by, id) and x.by[id.len] == '/' else false;
    try w.s.remove(id);
    w.forget(id);
    w.unlist(id);
    if (answered) w.answers(c.eng.remote, null);
    try c.changed();
    try c.note("{s} is removed.{s}{s}", .{
        e.name,
        if (told) "" else " OpenAI could not be told: end it in ChatGPT's settings, too.",
        if (!answered) "" else if (w.zinc) " Zinc's own model answers again." else " Nobody answers now: /providers connects one, zn serve starts Zinc's own.",
    });
}

/// Which one, then how.
fn add(c: *Chat, w: *Who, a: Allocator, show: anytype, arg: []const u8) !void {
    for (table.all) |*e| if (arg.len > 0 and (std.ascii.eqlIgnoreCase(arg, e.id) or std.ascii.eqlIgnoreCase(arg, e.name))) return connect(c, w, a, show, e.*);
    if (std.mem.indexOfAny(u8, arg, ":/") != null) if (try table.address(a, arg)) |u| return own(c, w, a, show, u);
    const cs = try a.alloc(panel.Choice, table.all.len);
    for (table.all, cs) |*e, *x| x.* = .{ .label = try std.fmt.allocPrint(a, "{s: <20}{s}", .{ e.name, e.note }) };
    const i = try finder.pick(c.gpa, show, "Which provider? Connecting one lets Zinc send it your code.", cs, arg) orelse return;
    try connect(c, w, a, show, table.all[i]);
}

/// A word that is typed in the panel; null: the user left, or typed nothing.
fn typed(c: *Chat, a: Allocator, show: anytype, ask: []const u8, note: []const u8, other: []const u8, secret: bool) !?[]u8 {
    const q = [_]panel.Question{.{ .text = ask, .note = note, .choices = &.{}, .other = other, .secret = secret }};
    var p: panel.Panel = .init(c.gpa, "", &q);
    p.own = true;
    defer p.deinit();
    show.f(show.ctx, &p);
    if (p.state != .done or p.words(0).len == 0) return null;
    return try a.dupe(u8, p.words(0));
}

fn askKey(c: *Chat, a: Allocator, show: anytype, ask: []const u8, note: []const u8) !?[]const u8 {
    const s = try typed(c, a, show, ask, note, "the key; it does not show", true) orelse return null;
    if (keys.tidy(s)) |k| return k;
    try c.fail("that is not a key", .{});
    return null;
}

fn connect(c: *Chat, w: *Who, a: Allocator, show: anytype, e: table.Entry) !void {
    switch (e.sign_in) {
        .address => {
            if (e.url.len > 0) return own(c, w, a, show, e.url);
            const s = try typed(c, a, show, "Where is it?", "A server that speaks like OpenAI or Anthropic.", "http://localhost:8000/v1", false) orelse return;
            return own(c, w, a, show, try table.address(a, s) orelse return c.fail("{s} is not an address Zinc can use", .{s}));
        },
        .local => {
            const l = models.ask(c, w, &e, "") catch |x| {
                if (x == error.Interrupted) return;
                try c.note("{s} does not answer at {s}. Start it, or give its address.", .{ e.name, table.host(e.url) });
                const s = try typed(c, a, show, try std.fmt.allocPrint(a, "Where is {s}?", .{e.name}), "", e.url, false) orelse return;
                return own(c, w, a, show, try table.address(a, s) orelse return c.fail("{s} is not an address Zinc can use", .{s}));
            };
            if (std.mem.eql(u8, e.id, "ollama")) try c.note("Ollama cuts a chat at its own context size. For work in a project start it with OLLAMA_CONTEXT_LENGTH=65536 or more.", .{});
            try w.s.connect(.{ .id = e.id });
            return after(c, w, a, show, e.id, l);
        },
        .chatgpt => {
            const s = try signin.plan(c, w, a, show) orelse return;
            const l = models.ask(c, w, &e, s) catch |x| return c.fail("{s}: {s}", .{ e.name, models.why(x) });
            try w.s.connect(.{ .id = e.id, .key = .sign_in });
            try c.note("You're using your ChatGPT plan. What Zinc asks counts there; see and limit it at https://chatgpt.com/settings/usage.", .{});
            return after(c, w, a, show, e.id, l);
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
    const i = if (n == 1) 0 else try pick(c, show, .{ .text = try std.fmt.allocPrint(a, "How should Zinc connect to {s}?", .{e.name}), .choices = cs[0..n], .other = "" }) orelse return;
    const key = switch (ways[i]) {
        .env => env.?,
        .browser => try signin.openRouter(c, w, a, show) orelse return,
        .paste => try askKey(c, a, show, try std.fmt.allocPrint(a, "Paste your {s} key", .{e.name}), e.keys) orelse return,
    };
    list.check(a, &w.wire, &e, key, signin.stopOf(c)) catch |x| if (x == error.Refused) return c.fail("{s} does not take this key", .{e.name});
    const l = models.ask(c, w, &e, key) catch |x| return c.fail("{s}: {s}", .{ e.name, if (x == error.Refused) "it does not take this key" else models.why(x) });
    if (ways[i] == .env) try w.s.connect(.{ .id = e.id, .key = .env }) else {
        const at = w.keys.put(a, e.id, key) catch |x| return c.fail("the key could not be kept in {s} ({s})", .{ w.keys.file, @errorName(x) });
        try w.s.connect(.{ .id = e.id, .key = .stored });
        try c.note("{s} is connected. Its key is in {s}{s}.", .{ e.name, if (at == .keyring) "your system's keyring" else w.keys.file, if (at == .keyring) "" else ", which only you can read" });
    }
    w.forget(e.id);
    try after(c, w, a, show, e.id, l);
}

/// An address of the user's own: what it has, and whether it wants a key, it says itself.
fn own(c: *Chat, w: *Who, a: Allocator, show: anytype, url: []const u8) !void {
    const keep = w.ar.allocator();
    var e: table.Entry = .{ .id = try store.idOf(keep, url), .name = try keep.dupe(u8, table.host(url)), .url = try keep.dupe(u8, url), .sign_in = .address };
    if (std.mem.indexOf(u8, url, "anthropic") != null) e.format = .messages;
    var key: []const u8 = "";
    var more = std.mem.indexOf(u8, url, "/v1") == null; // "localhost:8000" is mostly meant as "localhost:8000/v1"
    const l = while (true) break models.ask(c, w, &e, key) catch |x| switch (x) {
        error.Interrupted => return,
        error.Refused => {
            if (key.len > 0) try c.fail("{s} does not take this key", .{e.name});
            key = try askKey(c, a, show, try std.fmt.allocPrint(a, "{s} wants a key", .{e.name}), "") orelse return;
            continue;
        },
        error.NoList, error.BadList => {
            e.url = if (more) try std.mem.concat(keep, u8, &.{ url, "/v1" }) else try keep.dupe(u8, url);
            if (more) {
                more = false;
                continue;
            }
            const m = try typed(c, a, show, "What is the model's name?", "This server does not say which it has.", "its name, as the server knows it", false) orelse return;
            break try keep.dupe(Model, &.{.{ .id = try keep.dupe(u8, m) }});
        },
        else => return c.fail("{s}: {s}", .{ e.name, models.why(x) }),
    } else unreachable;
    if (l.len == 0) return c.fail("{s} has no model to talk to", .{e.name});
    if (key.len > 0) _ = w.keys.put(a, e.id, key) catch |x| return c.fail("the key could not be kept in {s} ({s})", .{ w.keys.file, @errorName(x) });
    try w.s.connect(.{ .id = e.id, .name = e.name, .url = e.url, .format = e.format, .key = if (key.len > 0) .stored else .none });
    w.forget(e.id);
    if (!table.here(e.url) and std.mem.startsWith(u8, e.url, "http://")) try c.note("The way to {s} is not encrypted: whoever is between can read along. In your own network that may be fine.", .{e.name});
    try after(c, w, a, show, e.id, l);
}

/// Connected: which model, and what for.
fn after(c: *Chat, w: *Who, a: Allocator, show: anytype, id: []const u8, l: []const Model) !void {
    if (l.len == 0) return c.note("It is connected, but has no model that can work with tools.", .{});
    const cs = try a.alloc(panel.Choice, l.len);
    for (l, cs) |*m, *x| x.* = .{ .label = if (std.mem.eql(u8, m.label(), m.id)) m.id else try std.fmt.allocPrint(a, "{s}   {s}", .{ m.label(), m.id }) };
    const k = if (l.len == 1) 0 else try finder.pick(c.gpa, show, "Which model do you want from it?", cs, "") orelse return c.note("It is connected. /model picks one of its models when you want it.", .{});
    const x: models.Found = .{ .provider = id, .model = l[k] };
    if (!w.zinc) return models.choose(c, w, x);
    const i = try pick(c, show, .{ .text = try std.fmt.allocPrint(a, "What should {s} do?", .{l[k].label()}), .choices = &.{
        .{ .label = "Help when Zinc's own model is stuck", .note = "Zinc's own model answers, and may ask it for advice or give it a subagent." },
        .{ .label = "Answer from now on", .note = "/model changes that at any time." },
    }, .other = "" }) orelse return;
    return if (i == 0) help(c, w, x) else models.choose(c, w, x);
}

test {
    _ = @import("providers_test.zig");
}
