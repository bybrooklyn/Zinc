//! /model: who answers from now on. Zinc's own model stands first, then those used before,
//! then all the connected providers have; what is typed searches them.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Chat = @import("repl.zig").Chat;
const panel = @import("panel.zig");
const finder = @import("finder.zig");
const text = @import("text.zig");
const size = @import("stats.zig").size;
const who_zig = @import("who.zig");
const Who = who_zig.Who;
const table = @import("../providers/table.zig");
const list = @import("../providers/models.zig");
const store = @import("../providers/store.zig");
const Model = @import("../providers/model.zig").Model;
const wire = @import("../providers/wire.zig");

pub const Found = struct { provider: []const u8, model: Model };

pub fn run(c: *Chat, arg: []const u8) !void {
    const w = (if (c.eng == .remote) c.eng.remote.who else null) orelse return c.model();
    if (w.s.d.providers.len == 0) {
        if (w.zinc) try c.model();
        return c.note("/providers connects other models: OpenRouter, ChatGPT, Ollama and more.", .{});
    }
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (std.ascii.eqlIgnoreCase(arg, "zinc") or std.ascii.eqlIgnoreCase(arg, "qwen4")) return zincs(c, w);
    // one that was used before is known by its name, and nobody has to be asked for it
    if (arg.len > 0) for (w.s.d.used) |p| if (w.s.d.provider(p.provider) != null and fits(arg, .{ .provider = p.provider, .model = p.model })) return choose(c, w, .{ .provider = p.provider, .model = p.model });
    const all = try every(c, w, a);
    if (arg.len > 0) for (all) |x| if (fits(arg, x)) return choose(c, w, x);
    const show = c.disp.panel orelse return c.note("Say which: /model provider/name, or /model zinc. Known ones: {s}", .{try known(a, w)});
    const cs = try a.alloc(panel.Choice, all.len + 1);
    const now = w.now.load(.acquire);
    cs[0] = .{ .label = try std.fmt.allocPrint(a, "{s}{s}", .{ try pad(a, if (w.home.name.len > 0) w.home.name else "Zinc's own model", name_w), if (now == null) "on this computer, answers now" else if (w.zinc) "on this computer" else "not running; zn serve starts it" }) };
    for (all, cs[1..]) |x, *y| y.* = .{ .label = try row(a, w, x, now != null and is(now.?.by, x)) };
    const i = try finder.pick(c.gpa, show, "Who should answer? Prices are for a million tokens, in / out.", cs, arg) orelse return;
    return if (i == 0) zincs(c, w) else choose(c, w, all[i - 1]);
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

/// Zinc's own model again.
fn zincs(c: *Chat, w: *Who) !void {
    // (it may have been started meanwhile, when the chat began without it)
    if (!w.zinc and !try w.look(c.eng.remote)) return c.note("Zinc's server does not run. Start it with zn serve, then /model zinc again.", .{});
    try w.use(c.eng.remote, null);
    try c.changed();
    c.weigh();
    try c.note("{s} answers now, on this computer.", .{w.label()});
}

/// `x` answers from now on.
pub fn choose(c: *Chat, w: *Who, x: Found) !void {
    const name = try w.s.use(x.provider, x.model);
    w.forget(x.provider);
    try w.use(c.eng.remote, name);
    try c.changed();
    c.weigh();
    const e = w.s.d.provider(x.provider).?.entry();
    try c.note("{s} from {s} answers now.{s}{s}", .{
        w.label(),
        e.name,
        if (table.here(e.url)) "" else " This chat goes to it, and what it reads of the project. Logins that Zinc recognizes are taken out.",
        if (e.plan) " It uses your ChatGPT plan: https://chatgpt.com/settings/usage shows and limits that." else "",
    });
}

/// The used ones, then every model of every provider, asked once in a session.
pub fn every(c: *Chat, w: *Who, a: Allocator) ![]const Found {
    var out: std.ArrayList(Found) = .empty;
    for (w.s.d.used) |p| if (w.s.d.provider(p.provider) != null) try out.append(a, .{ .provider = p.provider, .model = p.model });
    const before = out.items.len;
    for (w.s.d.providers) |*p| {
        const l = of(c, w, p) catch |e| {
            if (e == error.Interrupted) return e;
            try c.note("{s}: {s}", .{ p.entry().name, why(e) });
            continue;
        };
        next: for (l) |m| {
            for (out.items[0..before]) |*o| if (std.mem.eql(u8, o.provider, p.id) and std.mem.eql(u8, o.model.id, m.id)) {
                o.model = m; // what is known of it may have changed
                continue :next;
            };
            try out.append(a, .{ .provider = p.id, .model = m });
        }
    }
    return out.items;
}

pub fn why(e: anyerror) []const u8 {
    return switch (e) {
        error.Refused => "it does not take the key; /providers sets a new one",
        error.SignIn => "it wants you to sign in again: /providers",
        error.Unreachable, error.Timeout, error.BrokenOff => "it does not answer",
        error.NoList, error.BadList => "it does not say which models it has",
        error.NotSafe => "no safe connection to it could be made",
        else => @errorName(e),
    };
}

/// A provider's models, from this session's memory or from itself.
pub fn of(c: *Chat, w: *Who, p: *const store.Provider) ![]const Model {
    for (w.lists.items) |x| if (std.mem.eql(u8, x.id, p.id)) return x.models;
    const e = p.entry();
    const a = w.ar.allocator();
    const s = c.sink();
    const stop: wire.Stop = .{ .ctx = s.ctx, .f = s.stop };
    return ask(c, w, &e, switch (p.key) {
        .none => "",
        .stored => w.keys.get(a, p.id) orelse "",
        .env => who_zig.envKey(&e) orelse "",
        .sign_in => try (try w.holder()).token(a, false, stop),
    });
}

/// The list itself, with what the public catalogue knows beside it; it is remembered.
pub fn ask(c: *Chat, w: *Who, e: *const table.Entry, key: []const u8) ![]const Model {
    const a = w.ar.allocator();
    const s = c.sink();
    const stop: wire.Stop = .{ .ctx = s.ctx, .f = s.stop };
    if (s.tool_start) |f| try f(s.ctx, try std.fmt.allocPrint(a, "Asking {s} for its models", .{e.name}));
    defer c.disp.stopLive();
    const in_table = table.find(e.id) != null and e.sign_in != .local and e.sign_in != .openrouter; // (OpenRouter says it all itself)
    const facts = if (in_table) list.about(a, w.io, &w.wire, try std.fmt.allocPrint(a, "{s}/cache/models.dev", .{w.data}), e.devId(), w.catalogue, stop) else null;
    const l = try list.ask(a, &w.wire, e, key, facts, stop);
    w.unlist(e.id);
    try w.lists.append(a, .{ .id = try a.dupe(u8, e.id), .models = l });
    return l;
}

const name_w = 34;

/// "Claude Opus 5.6      1M   $4 / $20   OpenRouter"
fn row(a: Allocator, w: *const Who, x: Found, now: bool) ![]const u8 {
    var b: [16]u8 = undefined;
    var p: [48]u8 = undefined;
    const m = &x.model;
    const e = w.s.d.provider(x.provider).?.entry();
    const price = if (e.plan) "your plan" else if (m.price) |y| try std.fmt.bufPrint(&p, "${d} / ${d}", .{ short(y.in), short(y.out) }) else "";
    return std.fmt.allocPrint(a, "{s}{s: >5}  {s: <14} {s}{s}{s}{s}", .{
        try pad(a, m.label(), name_w),    if (m.ctx > 0) size(&b, m.ctx) else "",
        price,                            e.name,
        if (now) ", answers now" else "",
        if (std.mem.eql(u8, m.label(), m.id)) "" else "   ", // (a search may be for the id)
        if (std.mem.eql(u8, m.label(), m.id)) "" else m.id,
    });
}

fn short(x: f64) f64 {
    return @round(x * 1000) / 1000;
}

fn pad(a: Allocator, s: []const u8, n: usize) ![]const u8 {
    var b: [200]u8 = undefined;
    const t = @import("wrap.zig").truncate(&b, s, n - 1);
    const out = try a.alloc(u8, t.len + n - @min(n, text.width(t)));
    @memset(out, ' ');
    @memcpy(out[0..t.len], t);
    return out;
}
