//! The engine chain against loopback fakes: refusals, bot pages, resting hosts, Wikipedia last,
//! the owner's backends first, and a paid one only when a free one has nothing.
const std = @import("std");
const testing = std.testing;
const chain = @import("chain.zig");
const engines = @import("engines.zig");
const pacer = @import("pacer.zig");
const web = @import("web.zig");
const fake = @import("fake_server.zig");

const hits_json = "{\"results\":[{\"url\":\"https://a.example/x\",\"title\":\"From an instance\",\"content\":\"text\"}]}";
const wiki_json = "[\"q\",[\"Zig (programming language)\"],[\"\"],[\"https://en.wikipedia.org/wiki/Zig_(programming_language)\"]]";
const ddg_page = "<div class=\"result\"><a rel=\"nofollow\" class=\"result__a\" href=\"https://d.example/\">From DDG</a><a class=\"result__snippet\" href=\"x\">s</a></div>";

const empty_json = "{\"results\":[]}";
const blocked_json = "{\"results\":[],\"unresponsive_engines\":[[\"google cse\",\"Suspended: CAPTCHA\"],[\"duckduckgo\",\"access denied\"]]}";
// as serper.dev and serpex.dev/docs/api/search show them
const serper_json = "{\"searchParameters\":{\"q\":\"zig\",\"type\":\"search\"},\"organic\":[{\"title\":\"From Serper\",\"link\":\"https://ziglang.org/\",\"snippet\":\"text\",\"position\":1}],\"credits\":1}";
const serpex_json = "{\"id\":\"3f6c\",\"query\":\"zig\",\"engines\":[\"auto\"],\"results\":[{\"title\":\"From Serpex\",\"url\":\"https://ziglang.org/\",\"snippet\":\"text\",\"position\":1,\"engine\":\"auto\"}],\"metadata\":{\"number_of_results\":1,\"credits_used\":5,\"status\":\"success\"}}";
const replies = [_]fake.Reply{
    .{ .path = "/ddg/", .status = "202 Accepted", .body = "<div class=\"anomaly-modal\">bots</div>" },
    .{ .path = "/ddg-ok/", .body = ddg_page },
    .{ .path = "/lite/", .body = "<!doctype html><html><head><title>Making sure you&#39;re not a bot!</title></head></html>" },
    .{ .path = "/sx-empty/search", .ctype = "application/json", .body = empty_json },
    .{ .path = "/sx-junk/search", .ctype = "application/json", .body = "<!doctype html><p>oops" },
    .{ .path = "/own/search", .ctype = "application/json", .body = hits_json },
    .{ .path = "/blocked/search", .ctype = "application/json", .body = blocked_json },
    .{ .path = "/serper", .ctype = "application/json", .body = serper_json },
    .{ .path = "/serpex", .ctype = "application/json", .body = serpex_json },
    .{ .path = "/no-credit", .status = "400 Bad Request", .ctype = "application/json", .body = "{\"message\":\"Not enough credits\",\"statusCode\":400}" },
    .{ .path = "/w/", .ctype = "application/json", .body = wiki_json },
};

const Fx = struct {
    s: fake.Server = .{ .sock = -1, .port = 0, .replies = &replies },
    p: pacer.Pacer = .{},

    fn url(f: *Fx, a: std.mem.Allocator, path: []const u8) ![]const u8 {
        var b: [128]u8 = undefined;
        return a.dupe(u8, f.s.url(&b, path));
    }

    fn opts(f: *Fx, a: std.mem.Allocator, ddg_path: []const u8) !web.Options {
        return .{ .allow_private = true, .timeout_ms = 3000, .pacer = &f.p, .pace_ms = 0, .search_url = try f.url(a, ddg_path), .lite_url = try f.url(a, "/lite/?q="), .wiki_url = try f.url(a, "/w/?search=") };
    }
};

fn has(s: []const u8, x: []const u8) bool {
    return std.mem.indexOf(u8, s, x) != null;
}

test "chain: DuckDuckGo refuses, lite serves a bot page: Wikipedia, and both rest" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fx = .{};
    try f.s.start();
    defer f.s.stop();
    const o = try f.opts(a, "/ddg/?q=");
    const r = try chain.search(a, testing.io, .{}, o, "zig", null);
    try testing.expectEqual(@as(u16, 200), r.status);
    try testing.expectEqualStrings("https://en.wikipedia.org/wiki/Zig_(programming_language)", r.hits[0].url);
    try testing.expect(has(r.note, "DuckDuckGo refused (rests 30 s)") and has(r.note, "these are from Wikipedia"));
    // again: DuckDuckGo rests, so it is skipped without a request
    const r2 = try chain.search(a, testing.io, .{}, o, "zig", null);
    try testing.expectEqualStrings("Wikipedia", r2.engine);
    try testing.expect(has(r2.note, "DuckDuckGo resting; DuckDuckGo lite resting; these are from Wikipedia"));
    // everything refusing: no hits, 503, the reasons
    var o3 = o;
    o3.wiki_url = try f.url(a, "/ddg/?q=");
    const r3 = try chain.search(a, testing.io, .{}, o3, "other", null);
    try testing.expectEqual(@as(u16, 503), r3.status);
    try testing.expect(has(r3.note, "Wikipedia refused"));
}

const Ring = struct {
    fn get(_: *const anyopaque, a: std.mem.Allocator, id: []const u8) ?[]const u8 {
        for ([_][2][]const u8{ .{ "search.serper", "serper-key" }, .{ "search.serpex", "sk_serpex" } }) |x| if (std.mem.eql(u8, x[0], id)) return a.dupe(u8, x[1]) catch null;
        return null;
    }
    const keys: engines.Keys = .{ .ctx = "", .f = get };
};

test "chain: a paid engine is asked only when the free one has nothing, with its key and nobody else's, and says what it cost" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fx = .{};
    try f.s.start();
    defer f.s.stop();
    defer f.s.freeReqs();
    const o = try f.opts(a, "/ddg/?q=");
    const serper: engines.Backend = .{ .backend = .serper, .url = try f.url(a, "/serper") };
    const serpex: engines.Backend = .{ .backend = .serpex, .url = try f.url(a, "/serpex") };

    const own = try chain.search(a, testing.io, .{ .list = &.{ .{ .backend = .searxng, .url = try f.url(a, "/own") }, serper }, .keys = Ring.keys }, o, "zig", null);
    try testing.expectEqualStrings("SearXNG", own.engine);
    try testing.expect(own.dollars == 0 and f.s.reqCount() == 1);

    // her SearXNG answers, and the engines behind it are blocked
    const blocked: engines.Backend = .{ .backend = .searxng, .url = try f.url(a, "/blocked") };
    const paid = try chain.search(a, testing.io, .{ .list = &.{ blocked, serper, serpex }, .keys = Ring.keys }, o, "zig news", .week);
    try testing.expectEqualStrings("From Serper", paid.hits[0].title);
    try testing.expect(has(paid.note, "SearXNG failed (EnginesBlocked); these are from Serper"));
    try testing.expectApproxEqAbs(@as(f64, 0.001), paid.dollars, 1e-9);
    try testing.expect(std.mem.eql(u8, paid.by, "serper") and f.s.reqCount() == 3);
    const sent = f.s.reqAt(2);
    try testing.expect(std.mem.startsWith(u8, sent, "POST /serper ") and std.ascii.findIgnoreCase(sent, "x-api-key: serper-key\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, sent, "{\"q\":\"zig news\",\"tbs\":\"qdr:w\"}"));
    try testing.expect(!has(f.s.reqAt(1), "serper-key"));

    // no credit there: the next one, and what the user has to know of it
    const out: engines.Backend = .{ .backend = .serper, .url = try f.url(a, "/no-credit") };
    const next = try chain.search(a, testing.io, .{ .list = &.{ out, serpex }, .keys = Ring.keys }, o, "zig news", .week);
    try testing.expectEqualStrings("From Serpex", next.hits[0].title);
    try testing.expectApproxEqAbs(@as(f64, 0.0008), next.dollars, 1e-9);
    try testing.expectEqualStrings("Serper has no credit left", next.trouble);
    const last = f.s.reqAt(f.s.reqCount() - 1);
    var day: [10]u8 = undefined;
    try testing.expect(std.ascii.findIgnoreCase(last, "authorization: Bearer sk_serpex\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, last, try std.fmt.allocPrint(a, "{{\"q\":\"zig news after:{s}\"}}", .{@import("dates.zig").ago(&day, 7)})));

    // before the model has asked for it nothing is paid, and no worse engine takes its place
    const n = f.s.reqCount();
    const early = try chain.search(a, testing.io, .{ .list = &.{ blocked, serper }, .keys = Ring.keys, .free = true }, o, "zig", null);
    try testing.expect(early.status == 503 and f.s.reqCount() == n + 1);

    // without a key it goes on, and that is said
    const none = try chain.search(a, testing.io, .{ .list = &.{serper} }, try f.opts(a, "/ddg-ok/?q="), "zig", null);
    try testing.expectEqualStrings("DuckDuckGo", none.engine);
    try testing.expectEqualStrings("Serper has no key", none.trouble);
}

test "chain: an engine of the user's own that has nothing is an answer, once nobody else has something" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fx = .{};
    try f.s.start();
    defer f.s.stop();
    const c: engines.Config = .{ .list = &.{.{ .backend = .searxng, .url = try f.url(a, "/sx-empty") }} };
    var o = try f.opts(a, "/ddg/?q=");
    o.wiki_url = try f.url(a, "/ddg/?q=");
    const r = try chain.search(a, testing.io, c, o, "zig", null);
    try testing.expect(r.status == 200 and r.hits.len == 0 and has(r.note, "SearXNG: no hits"));
    f.p = .{}; // (nobody rests)
    const w = try chain.search(a, testing.io, c, try f.opts(a, "/ddg-ok/?q="), "zig", null);
    try testing.expectEqualStrings("DuckDuckGo", w.engine);
}

test "chain: the owner's backend first; when it is down, the keyless engines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fx = .{};
    try f.s.start();
    defer f.s.stop();
    const o = try f.opts(a, "/ddg-ok/?q=");
    const own = try chain.search(a, testing.io, .{ .list = &.{.{ .backend = .searxng, .url = try f.url(a, "/own") }} }, o, "zig", null);
    try testing.expectEqualStrings("SearXNG", own.engine);
    try testing.expectEqualStrings("", own.note);
    const down = try chain.search(a, testing.io, .{ .list = &.{.{ .backend = .searxng, .url = "http://127.0.0.1:1" }} }, o, "zig", null);
    try testing.expectEqualStrings("DuckDuckGo", down.engine);
    try testing.expectEqualStrings("From DDG", down.hits[0].title);
    // DuckDuckGo and DuckDuckGo lite race concurrently, so a fast lite refusal may appear between the two notes
    try testing.expect(has(down.note, "SearXNG failed (ConnectionRefused)") and has(down.note, "these are from DuckDuckGo"));
}

const slow_ddg = "<div class=\"result\"><a rel=\"nofollow\" class=\"result__a\" href=\"https://slow.example/\">Slow DDG</a><a class=\"result__snippet\" href=\"x\">s</a></div>";

const Asks = struct {
    mu: std.Io.Mutex = .init,
    seen: std.ArrayList([]const u8) = .empty,
    fn rec(ctx: *anyopaque, what: []const u8) void {
        const s: *Asks = @ptrCast(@alignCast(ctx));
        s.mu.lockUncancelable(testing.io);
        defer s.mu.unlock(testing.io);
        s.seen.append(testing.allocator, what) catch {};
    }
    fn has(s: *Asks, what: []const u8) bool {
        for (s.seen.items) |x| if (std.mem.eql(u8, x, what)) return true;
        return false;
    }
};

test "race: the first engine to answer with hits wins; it does not wait for a slow engine" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fx = .{};
    const rs = [_]fake.Reply{
        .{ .path = "/hang/", .hang = true },
        .{ .path = "/ddg-ok/", .body = ddg_page },
    };
    f.s.replies = &rs;
    try f.s.start();
    defer f.s.stop();
    var o = try f.opts(a, "/hang/?q=");
    o.timeout_ms = 30_000; // the hanging engine would not answer for 30 s
    var r = chain.testRun(a, o);
    // Engine 0 hangs; engine 1 answers at once. First-answer-wins returns engine 1
    // promptly; the old wait-for-all would sit the full 30 s (and, in engine order,
    // have reported engine 0's failure first — here it must not wait at all).
    var tasks = [_]chain.TestTask{
        .{ .what = "Hang", .url = try f.url(a, "/hang/?q=x"), .o = o, .gap_ms = 0, .kind = .ddg },
        .{ .what = "DuckDuckGo", .url = try f.url(a, "/ddg-ok/?q=x"), .o = o, .gap_ms = 0, .kind = .ddg },
    };
    const t0 = std.Io.Clock.awake.now(testing.io);
    const got = try chain.testRace(&r, &tasks);
    const elapsed_ns = std.Io.Timestamp.durationTo(t0, std.Io.Clock.awake.now(testing.io)).nanoseconds;
    const ms: i64 = @intCast(@divTrunc(elapsed_ns, std.time.ns_per_ms));
    try testing.expect(got != null);
    try testing.expectEqualStrings("From DDG", got.?.hits[0].title);
    try testing.expect(!tasks[0].sent); // its page never came back
    try testing.expect(tasks[0].began); // but its ask began (the hang swallowed it)
    try testing.expect(tasks[1].sent);
    try testing.expect(ms < 5_000); // did not wait out the hanging engine
}

test "race: an engine that sent keeps its slot; one cancelled unsent hands it back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fx = .{};
    const rs = [_]fake.Reply{
        .{ .path = "/ddg-ok/", .body = ddg_page },
        .{ .path = "/slow/", .hang = true },
    };
    f.s.replies = &rs;
    try f.s.start();
    defer f.s.stop();
    var asks: Asks = .{};
    defer asks.seen.deinit(testing.allocator);
    var o = try f.opts(a, "/ddg-ok/?q=");
    o.timeout_ms = 30_000; // the hanging engine would not answer for 30 s
    o.pace_ms = null; // gapOf must use each task's 60 s gap, not Fx's 0
    const gap_ms: u64 = 60_000;
    var r = chain.testRun(a, o);
    _ = &r;
    var tasks = [_]chain.TestTask{
        .{ .what = "Slow", .url = try f.url(a, "/slow/?q=x"), .o = o, .gap_ms = gap_ms, .kind = .ddg, .hook = Asks.rec, .hook_ctx = &asks },
        .{ .what = "Fast", .url = try f.url(a, "/ddg-ok/?q=x"), .o = o, .gap_ms = gap_ms, .kind = .ddg, .hook = Asks.rec, .hook_ctx = &asks },
    };
    const got = try chain.testRace(&r, &tasks);
    try testing.expect(got != null);
    try testing.expectEqualStrings("From DDG", got.?.hits[0].title);
    try testing.expect(asks.has("Fast")); // Fast's ask began
    try testing.expect(tasks[1].sent); // Fast sent: its slot is spent, kept
    try testing.expect(tasks[0].began and !tasks[0].sent); // Slow asked, no page back: slot kept too
    // Behavioural, via the pacer: with a 60 s gap, both keys are now too far off to
    // ask again — a sent/begun engine keeps its interval, never handed back.
    // (Release-on-cancel for an engine still sleeping to its slot is pacer.release's
    // own test.)
    const io = testing.io;
    try testing.expect(f.p.slot(io, tasks[1].key, gap_ms) == null); // sent: gap kept
    try testing.expect(f.p.slot(io, tasks[0].key, gap_ms) == null); // began: gap kept too
}

test "race: a cancelled loser is not marked failed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fx = .{};
    const rs = [_]fake.Reply{
        .{ .path = "/hang/", .hang = true },
        .{ .path = "/ddg-ok/", .body = ddg_page },
    };
    f.s.replies = &rs;
    try f.s.start();
    defer f.s.stop();
    var o = try f.opts(a, "/hang/?q=");
    o.timeout_ms = 30_000;
    var r = chain.testRun(a, o);
    var tasks = [_]chain.TestTask{
        .{ .what = "Hang", .url = try f.url(a, "/hang/?q=x"), .o = o, .gap_ms = 0, .kind = .ddg },
        .{ .what = "DuckDuckGo", .url = try f.url(a, "/ddg-ok/?q=x"), .o = o, .gap_ms = 0, .kind = .ddg },
    };
    const got = try chain.testRace(&r, &tasks);
    try testing.expect(got != null);
    try testing.expect(!tasks[0].failed); // cancelled loser: never failed
    try testing.expect(tasks[0].note_buf == null or std.mem.indexOf(u8, tasks[0].note_buf.?, "Canceled") == null);
}

test "chain: an unreadable reply is one engine failing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fx = .{};
    try f.s.start();
    defer f.s.stop();
    const o = try f.opts(a, "/ddg/?q=");
    const r = try chain.search(a, testing.io, .{ .list = &.{.{ .backend = .searxng, .url = try f.url(a, "/sx-junk") }} }, o, "zig", null);
    try testing.expectEqualStrings("Wikipedia", r.engine);
    try testing.expect(has(r.note, "SearXNG failed (SyntaxError)"));
    // Wikipedia answering with junk is a failed search, not an empty success
    var o4 = o;
    o4.wiki_url = try f.url(a, "/sx-junk/search?q=");
    const r4 = try chain.search(a, testing.io, .{}, o4, "other", null);
    try testing.expectEqual(@as(u16, 503), r4.status);
    try testing.expect(has(r4.note, "Wikipedia: unreadable reply"));
}

test "chain: Wikipedia with nothing is no answer; the other engines' reasons are told" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fx = .{};
    const rs = [_]fake.Reply{
        .{ .path = "/ddg/", .status = "429 Too Many Requests", .body = "" },
        .{ .path = "/lite/", .status = "403 Forbidden", .body = "" },
        .{ .path = "/w/", .ctype = "application/json", .body = "[\"q\",[],[],[]]" },
        .{ .path = "/w-odd/", .ctype = "application/json", .body = "{}" },
    };
    f.s.replies = &rs;
    try f.s.start();
    defer f.s.stop();
    var o = try f.opts(a, "/ddg/?q=");
    // an empty list, and a reply parseWiki reads nothing in
    for ([_][]const u8{ "/w/?search=", "/w-odd/?search=" }) |wiki| {
        f.p = .{};
        o.wiki_url = try f.url(a, wiki);
        const r = try chain.search(a, testing.io, .{}, o, "zig", null);
        try testing.expectEqual(@as(u16, 503), r.status);
        try testing.expect(has(r.note, "DuckDuckGo refused") and has(r.note, "Wikipedia: no hits"));
    }
}
