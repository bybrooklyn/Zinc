//! "Web search" in /config: which engines Zinc asks, in which order (~/.zinc/search.json), and the
//! key of a paid one, which goes to the system's keyring as a provider's does. The rows of the
//! settings are in prefs.zig.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Chat = @import("../repl.zig").Chat;
const Who = @import("../who_answers/who.zig").Who;
const money = @import("../who_answers/who.zig").money;
const engines = @import("../../../agent_tools/web/engines.zig");
const web = @import("../../../agent_tools/web/web.zig");
const Kind = engines.Kind;
const Backend = engines.Backend;
const panel = @import("../screen/panel.zig");
const providers = @import("../who_answers/providers.zig");
const spend = @import("../who_answers/spend.zig");
const signin = @import("../who_answers/signin.zig");
const pick = @import("prefs.zig").pick;
const writeAtomic = @import("../../../server/api/settings/settings_api.zig").writeAtomic;

/// Tests: where everybody is asked, on this computer.
pub var home: []const u8 = "";

pub fn options(halt: @import("../../../agent_tools/undo/listing.zig").Halt) web.Options {
    var o: web.Options = .{ .halt = halt };
    if (home.len == 0) return o;
    o.allow_private = true;
    o.pace_ms = 0;
    o.search_url = home;
    o.lite_url = home;
    o.wiki_url = home;
    return o;
}

/// Those that can be added here. Prices: serper.dev, serpex.dev/pricing, December 2026.
const paid = [_]struct { kind: Kind, note: []const u8, page: []const u8 }{
    .{ .kind = .serper, .note = "What Google finds. 2,500 searches are free, then 0.1 cent each, in packs from $50.", .page = "https://serper.dev/api-keys" },
    .{ .kind = .serpex, .note = "What Google and others find. 200 searches are free, then 0.08 cents each, in packs from $40.", .page = "https://app.serpex.dev" },
};

fn file(a: Allocator, w: *const Who) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/search.json", .{w.data});
}

/// "Your SearXNG, then Serper".
pub fn short(a: Allocator, w: *const Who) ![]const u8 {
    const l = engines.read(a, w.io, try file(a, w)) catch return "search.json cannot be read";
    if (l.len == 0) return "DuckDuckGo, free";
    var out: std.ArrayList(u8) = .empty;
    for (l, 0..) |b, i| try out.print(a, "{s}{s}", .{ if (i > 0) ", then " else "", called(b.backend, i == 0) });
    return out.items;
}

fn called(k: Kind, first: bool) []const u8 {
    return if (k != .searxng) engines.name(k) else if (first) "Your SearXNG" else "your SearXNG";
}

/// What a search of Zinc's costs at most, for the choice between it and Anthropic's.
pub fn most(a: Allocator, w: *const Who) !f64 {
    var x: f64 = 0;
    for (engines.load(a, w.io, try file(a, w))) |b| x = @max(x, engines.price(b.backend));
    return x;
}

pub fn run(c: *Chat, w: *Who, show: anytype) !void {
    var at: usize = 0;
    while (true) {
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const l = engines.read(a, w.io, try file(a, w)) catch return c.note("{s} cannot be read, so Zinc does not write into it. Put it right or delete it.", .{try file(a, w)});
        const day = spend.today();
        const month = spend.month(a, w.io, w.data, day);
        var cs: std.ArrayList(panel.Choice) = .empty;
        for (l) |b| {
            const s = spend.of(month, @tagName(b.backend), day).month;
            var m: [24]u8 = undefined;
            try cs.append(a, .{ .label = engines.name(b.backend), .note = if (b.backend == .searxng) b.url else if (s > 0) try std.fmt.allocPrint(a, "{s} this month.", .{money(&m, s)}) else if (engines.price(b.backend) > 0) "It has cost nothing this month." else "" });
        }
        const own = has(l, .searxng);
        if (!own) try cs.append(a, .{ .label = "Add your own SearXNG", .note = "Free: a search engine that you run yourself, on this computer or in your network." });
        for (paid) |x| if (!has(l, x.kind)) try cs.append(a, .{ .label = try std.fmt.allocPrint(a, "Add {s}", .{engines.name(x.kind)}), .note = x.note });
        const i = try pick(c, show, .{
            .text = "Which search engines should Zinc ask?",
            .note = if (l.len > 1) "In this order: each only when the one before it has nothing. DuckDuckGo and Wikipedia come last." else "One of yours is asked first. DuckDuckGo and Wikipedia come after it, but often block programs.",
            .choices = cs.items,
            .other = "",
            .at = @min(at, cs.items.len - 1),
        }) orelse return;
        at = i;
        if (i < l.len) {
            try change(c, w, a, show, l, i);
            continue;
        }
        var n = i - l.len;
        if (!own) {
            if (n == 0) {
                try searxng(c, w, a, show, l, null);
                continue;
            }
            n -= 1;
        }
        for (paid) |x| if (!has(l, x.kind)) {
            if (n == 0) {
                try key(c, w, a, show, l, x.kind, x.page);
                break;
            }
            n -= 1;
        };
    }
}

fn has(l: []const Backend, k: Kind) bool {
    for (l) |b| if (b.backend == k) return true;
    return false;
}

/// One that is there already.
fn change(c: *Chat, w: *Who, a: Allocator, show: anytype, l: []const Backend, i: usize) !void {
    const b = l[i];
    const page = for (paid) |x| {
        if (x.kind == b.backend) break x.page;
    } else "";
    const j = try pick(c, show, .{ .text = engines.name(b.backend), .choices = &.{
        .{ .label = if (b.backend == .searxng) "Change its address" else "Give it another key" },
        .{ .label = "Remove it", .note = if (b.backend != .searxng and b.key.len == 0) "Its key goes, too." else "" },
        .{ .label = "Back" },
    }, .other = "" }) orelse return;
    if (j == 0) return if (b.backend == .searxng) searxng(c, w, a, show, l, i) else key(c, w, a, show, l, b.backend, page);
    if (j != 1) return;
    const rest = try std.mem.concat(a, Backend, &.{ l[0..i], l[i + 1 ..] });
    try save(w, a, rest);
    if (engines.wantsKey(b.backend)) w.keys.drop(a, engines.keyId(b.backend));
    try c.note("{s} is removed. Zinc searches with {s} now.", .{ engines.name(b.backend), try inWords(a, rest) });
}

fn inWords(a: Allocator, l: []const Backend) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (l) |b| try out.print(a, "{s}, then ", .{called(b.backend, false)});
    try out.appendSlice(a, "DuckDuckGo");
    return out.items;
}

fn save(w: *const Who, a: Allocator, l: []const Backend) !void {
    return writeAtomic(a, w.io, try file(a, w), try engines.write(a, l));
}

/// The key of a paid one: it is tried with one search, and never shown, stored in the file or
/// written into the chat.
fn key(c: *Chat, w: *Who, a: Allocator, show: anytype, l: []const Backend, k: Kind, page: []const u8) !void {
    const name = engines.name(k);
    const where = if (page.len > 0) try std.fmt.allocPrint(a, "It is made here: {s}. Zinc tries it with one search.", .{page}) else "Zinc tries it with one search.";
    var wrong: []const u8 = "";
    while (true) {
        const s = try providers.askKey(c, a, show, try std.fmt.allocPrint(a, "Paste your {s} key", .{name}), where, "", &wrong) orelse return;
        const url = for (l) |b| {
            if (b.backend == k) break b.url;
        } else "";
        if (try attempt(c, w, a, &.{ .backend = k, .url = if (url.len > 0) url else home }, s)) |no| {
            if (no.len == 0) return;
            wrong = no;
            continue;
        }
        const place = w.keys.put(a, engines.keyId(k), s) catch |x| return c.note("The key could not be kept in {s} ({s}).", .{ w.keys.file, @errorName(x) });
        var out: std.ArrayList(Backend) = .empty;
        for (l) |b| try out.append(a, if (b.backend == k) .{ .backend = k, .url = b.url } else b); // (one in the file would go before it)
        if (!has(l, k)) try out.append(a, .{ .backend = k });
        try save(w, a, out.items);
        w.trouble_told.store(false, .release);
        return c.note("{s} is set up. Its key is in {s}{s}. Zinc searches with {s} now.", .{ name, if (place == .keyring) "your system's keyring" else w.keys.file, if (place == .keyring) "" else ", which only you can read", try inWords(a, out.items) });
    }
}

/// The address of the user's own. `i`: where it stands already; a new one goes before all that cost money.
fn searxng(c: *Chat, w: *Who, a: Allocator, show: anytype, l: []const Backend, i: ?usize) !void {
    var note: []const u8 = "For example http://localhost:8888. In its settings.yml, search, formats needs json.";
    while (true) {
        const s = try providers.typed(c, a, show, "Where is your SearXNG?", note, "its address", false) orelse return;
        const url = std.mem.trimEnd(u8, if (std.mem.indexOf(u8, s, "://") == null) try std.mem.concat(a, u8, &.{ "http://", s }) else s, "/ ");
        const b: Backend = .{ .backend = .searxng, .url = url };
        if (try attempt(c, w, a, &b, "")) |no| {
            if (no.len == 0) return;
            note = no;
            continue;
        }
        var out: std.ArrayList(Backend) = .empty;
        try out.appendSlice(a, l);
        if (i) |x| out.items[x] = b else {
            const at = for (l, 0..) |x, n| {
                if (engines.wantsKey(x.backend)) break n;
            } else l.len;
            try out.insert(a, at, b);
        }
        try save(w, a, out.items);
        return c.note("Zinc searches with {s} now.", .{try inWords(a, out.items)});
    }
}

/// One search. Null: it works; else what is wrong, in words ("": the user broke in).
fn attempt(c: *Chat, w: *Who, a: Allocator, b: *const Backend, k: []const u8) !?[]const u8 {
    const stop = signin.stopOf(c);
    const got = engines.ask(a, w.io, b, k, options(.{ .ctx = stop.ctx, .f = stop.f }), "zig programming language", null) catch |e| {
        const name = engines.name(b.backend);
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => "",
            error.Unauthorized => if (k.len == 0) "It wants a login, which Zinc has no way to give." else try std.fmt.allocPrint(a, "{s} does not take that key. Copy all of it, and nothing else.", .{name}),
            error.NoCredit => try std.fmt.allocPrint(a, "{s} takes that key, but there is no credit left on it.", .{name}),
            error.Forbidden => "It answers, but not to programs: in its settings.yml, search, formats needs json.",
            error.EnginesBlocked => null, // (it is there; the engines behind it have a bad hour)
            error.SyntaxError => try std.fmt.allocPrint(a, "What answers at {s} is no SearXNG.", .{b.url}),
            else => try std.fmt.allocPrint(a, "{s} does not answer{s}{s} ({s}).", .{ name, if (b.backend == .searxng) " at " else "", b.url, @errorName(e) }),
        };
    };
    if (got.dollars > 0) w.searched(@tagName(b.backend), got.dollars, "");
    return null;
}

test {
    _ = @import("search_set_test.zig");
}
