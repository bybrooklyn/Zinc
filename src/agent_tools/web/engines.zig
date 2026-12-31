//! web_search's own backends from `<data>/search.json`, in the order they are asked: a SearXNG
//! instance (the owner's: the private-address check is lifted for that URL only), Brave, Tavily,
//! Serper, Serpex. A key goes to its own API only, with no redirects. chain.zig asks them first,
//! then the keyless engines.
const std = @import("std");
const web = @import("web.zig");
const ddg = @import("ddg.zig");
const dates = @import("dates.zig");
const Hit = ddg.Hit;
const Value = std.json.Value;

pub const Kind = enum { searxng, brave, tavily, serper, serpex };
pub const Backend = struct { backend: Kind, url: []const u8 = "", key: []const u8 = "" };

/// Where the keys are that search.json does not have: the system's keyring (app/other_ai_providers/sign_in/keys.zig).
pub const Keys = struct {
    ctx: *const anyopaque,
    f: *const fn (ctx: *const anyopaque, a: std.mem.Allocator, id: []const u8) ?[]const u8,
};

pub const Config = struct {
    list: []const Backend = &.{},
    /// search.json itself: it is read for each search, so a change holds at once. Empty: `list`.
    file: []const u8 = "",
    keys: ?Keys = null,
    /// A search that nobody has asked for yet (prefetch.zig): none that costs money.
    free: bool = false,

    pub fn now(c: *const Config, a: std.mem.Allocator, io: std.Io) []const Backend {
        return if (c.file.len > 0) load(a, io, c.file) else c.list;
    }

    pub fn key(c: *const Config, a: std.mem.Allocator, b: *const Backend) []const u8 {
        if (b.key.len > 0) return b.key;
        return if (c.keys) |k| k.f(k.ctx, a, keyId(b.backend)) orelse "" else "";
    }
};
pub const Recency = enum { day, week, month, year };

/// `dollars`: what it cost, at `by` ("serper"). `trouble`: what the user has to put right.
pub const Found = struct { hits: []Hit, engine: []const u8, status: u16 = 200, note: []const u8 = "", dollars: f64 = 0, by: []const u8 = "", trouble: []const u8 = "" };

/// Its key's name in the keyring, beside the providers'.
pub fn keyId(k: Kind) []const u8 {
    return switch (k) {
        inline else => |x| "search." ++ @tagName(x),
    };
}

/// Dollars for one of its credits, as the smallest pack has them; 0: it is free, or not known.
/// (serper.dev and serpex.dev/pricing, December 2026: a search is 1 credit, and 5.)
fn credit(k: Kind) f64 {
    return switch (k) {
        .serper => 50.0 / 50_000.0,
        .serpex => 40.0 / 250_000.0,
        else => 0,
    };
}

pub fn price(k: Kind) f64 {
    return credit(k) * @as(f64, if (k == .serpex) 5 else 1);
}

pub fn wantsKey(k: Kind) bool {
    return k != .searxng;
}

/// search.json: {"backends":[{"backend":"searxng","url":"http://host:8888"},{"backend":"serper"}]},
/// or one alone: {"backend":"brave","key":"..."} (`url`: another endpoint). A key that is not in
/// it is in the keyring. What cannot be used is left out; no file, or a broken one: none.
pub fn load(a: std.mem.Allocator, io: std.Io, path: []const u8) []const Backend {
    return read(a, io, path) catch &.{};
}

pub fn read(a: std.mem.Allocator, io: std.Io, path: []const u8) ![]const Backend {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 10)) catch |e| return if (e == error.FileNotFound) &.{} else e;
    const v = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .allocate = .alloc_always });
    if (v != .object) return error.NotAnObject;
    var out: std.ArrayList(Backend) = .empty;
    if (v.object.contains("backends")) {
        for (list(v, "backends")) |x| if (one(x)) |b| try out.append(a, b);
    } else if (one(v)) |b| try out.append(a, b);
    return out.items;
}

fn one(v: Value) ?Backend {
    const b: Backend = .{ .backend = std.meta.stringToEnum(Kind, str(v, "backend")) orelse return null, .url = str(v, "url"), .key = str(v, "key") };
    const http = std.mem.startsWith(u8, b.url, "http://") or std.mem.startsWith(u8, b.url, "https://");
    return if (http or (b.url.len == 0 and wantsKey(b.backend))) b else null;
}

/// The same back as text. A key that the user wrote into the file stays there.
pub fn write(a: std.mem.Allocator, l: []const Backend) ![]const u8 {
    var all: std.json.Array = .init(a);
    for (l) |b| {
        var o: std.json.ObjectMap = .empty;
        try o.put(a, "backend", .{ .string = @tagName(b.backend) });
        if (b.url.len > 0) try o.put(a, "url", .{ .string = b.url });
        if (b.key.len > 0) try o.put(a, "key", .{ .string = b.key });
        try all.append(.{ .object = o });
    }
    var root: std.json.ObjectMap = .empty;
    try root.put(a, "backends", .{ .array = all });
    return std.json.Stringify.valueAlloc(a, Value{ .object = root }, .{ .whitespace = .indent_2 });
}

pub fn name(k: Kind) []const u8 {
    return switch (k) {
        .searxng => "SearXNG",
        .brave => "Brave",
        .tavily => "Tavily",
        .serper => "Serper",
        .serpex => "Serpex",
    };
}

/// What the user has to put right, after this error; "": it passes by itself.
pub fn trouble(k: Kind, e: anyerror) []const u8 {
    return switch (k) {
        inline else => |x| switch (e) {
            error.Unauthorized => comptime name(x) ++ " does not take its key",
            error.NoCredit => comptime name(x) ++ " has no credit left",
            error.NoKey => comptime name(x) ++ " has no key",
            else => "",
        },
    };
}

/// Hits, and the credits they cost.
pub const Got = struct { hits: []Hit, credits: f64 = 0 };

pub fn ask(a: std.mem.Allocator, io: std.Io, b: *const Backend, key: []const u8, o: web.Options, query: []const u8, recency: ?Recency) !struct { hits: []Hit, dollars: f64 = 0 } {
    var so = o;
    so.max_redirects = 0;
    so.accept = "application/json";
    var h: [1]std.http.Header = undefined;
    so.headers = &h;
    const bearer = "Authorization";
    if (wantsKey(b.backend) and key.len == 0) return error.NoKey;
    var u: std.ArrayList(u8) = .empty;
    const brief: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    const at = if (b.url.len > 0) b.url else switch (b.backend) {
        .searxng => return error.BadUrl,
        .brave => "https://api.search.brave.com/res/v1/web/search",
        .tavily => "https://api.tavily.com/search",
        .serper => "https://google.serper.dev/search",
        .serpex => "https://api.serpex.dev/api/search",
    };
    switch (b.backend) {
        .searxng => {
            so.headers = &.{};
            try u.appendSlice(a, std.mem.trimEnd(u8, at, "/"));
            try u.appendSlice(a, "/search?format=json&q=");
            try ddg.encode(a, &u, query);
            if (recency) |r| try u.print(a, "&time_range={s}", .{@tagName(r)});
            so.allow_private = true;
            return .{ .hits = try parseSearxng(a, (try ok(b.backend, try web.get(a, io, u.items, so))).body) };
        },
        .brave => {
            try u.appendSlice(a, at);
            try u.appendSlice(a, "?count=20&q=");
            try ddg.encode(a, &u, query);
            if (recency) |r| try u.print(a, "&freshness=p{c}", .{@tagName(r)[0]});
            h[0] = .{ .name = "X-Subscription-Token", .value = key };
            return .{ .hits = try parseBrave(a, (try ok(b.backend, try web.get(a, io, u.items, so))).body) };
        },
        .tavily => {
            const Body = struct { query: []const u8, max_results: u8 = 20, search_depth: []const u8 = "basic", time_range: ?[]const u8 = null };
            so.post = try std.json.Stringify.valueAlloc(a, Body{ .query = query, .time_range = if (recency) |r| @tagName(r) else null }, brief);
            h[0] = .{ .name = bearer, .value = try std.fmt.allocPrint(a, "Bearer {s}", .{key}) };
            return .{ .hits = try parseTavily(a, (try ok(b.backend, try web.get(a, io, at, so))).body) };
        },
        .serper => { // (ten results: more are more credits)
            const Body = struct { q: []const u8, tbs: ?[]const u8 = null };
            so.post = try std.json.Stringify.valueAlloc(a, Body{ .q = query, .tbs = if (recency) |r| try std.fmt.allocPrint(a, "qdr:{c}", .{@tagName(r)[0]}) else null }, brief);
            h[0] = .{ .name = "X-API-KEY", .value = key };
            const g = try parseSerper(a, (try ok(b.backend, try web.get(a, io, at, so))).body);
            return .{ .hits = g.hits, .dollars = g.credits * credit(.serper) };
        },
        .serpex => { // (it has no field for the time: a date in the query is its way)
            var day: [10]u8 = undefined;
            const since = if (recency) |r| try std.fmt.allocPrint(a, " after:{s}", .{dates.ago(&day, switch (r) {
                .day => 1,
                .week => 7,
                .month => 31,
                .year => 366,
            })}) else "";
            const most = 500 - since.len; // it refuses a longer one
            const q = @import("../../app/terminal_chat/screen/text.zig").completePrefix(query[0..@min(query.len, most)]);
            so.post = try std.json.Stringify.valueAlloc(a, .{ .q = try std.mem.concat(a, u8, &.{ q, since }) }, .{});
            h[0] = .{ .name = bearer, .value = try std.fmt.allocPrint(a, "Bearer {s}", .{key}) };
            const g = try parseSerpex(a, (try ok(b.backend, try web.get(a, io, at, so))).body);
            return .{ .hits = g.hits, .dollars = g.credits * credit(.serpex) };
        },
    }
}

fn ok(k: Kind, p: web.Page) !web.Page {
    if (p.status == 200) return p;
    if (wantsKey(k) and (p.status == 402 or (p.status < 500 and std.ascii.findIgnoreCase(p.body, "credit") != null))) return error.NoCredit;
    return switch (p.status) {
        401 => error.Unauthorized,
        403 => if (wantsKey(k)) error.Unauthorized else error.Forbidden, // SearXNG: format json not enabled
        429 => error.RateLimited,
        else => error.BadStatus,
    };
}

fn str(v: std.json.Value, k: []const u8) []const u8 {
    if (v != .object) return "";
    const x = v.object.get(k) orelse return "";
    return if (x == .string) x.string else "";
}

fn list(v: std.json.Value, k: []const u8) []const std.json.Value {
    if (v != .object) return &.{};
    const x = v.object.get(k) orelse return &.{};
    return if (x == .array) x.array.items else &.{};
}

const max_hits = 50; // a hostile instance's 10^5 hits would stall the rank's dedupe

/// Results as one shape: http(s) URLs only (no space or control byte), tags out of snippets.
fn hits(a: std.mem.Allocator, items: []const std.json.Value, link: []const u8, snippet: []const u8, date: []const u8) ![]Hit {
    var out: std.ArrayList(Hit) = .empty;
    for (items) |r| {
        if (out.items.len >= max_hits) break;
        const url = str(r, link);
        if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) continue;
        if (for (url) |ch| {
            if (ch <= ' ' or ch == 0x7f) break true;
        } else false) continue;
        try out.append(a, .{ .title = try ddg.plain(a, str(r, "title")), .url = url, .snippet = try ddg.plain(a, str(r, snippet)), .date = dates.norm(a, str(r, date)) orelse "" });
    }
    return out.items;
}

/// SearXNG: {"results":[{"url","title","content","publishedDate"}]}.
pub fn parseSearxng(a: std.mem.Allocator, body: []const u8) ![]Hit {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const hs = try hits(a, list(v, "results"), "url", "content", "publishedDate");
    // nothing, and engines behind it that refused (a captcha, too many requests): that is no answer, others are asked
    return if (hs.len == 0 and list(v, "unresponsive_engines").len > 0) error.EnginesBlocked else hs;
}

/// Brave: {"web":{"results":[{"url","title","description","page_age"}]}}.
pub fn parseBrave(a: std.mem.Allocator, body: []const u8) ![]Hit {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const w = if (v == .object) v.object.get("web") orelse return &.{} else return &.{};
    return hits(a, list(w, "results"), "url", "description", "page_age");
}

/// Tavily: {"results":[{"url","title","content","published_date"}]}.
pub fn parseTavily(a: std.mem.Allocator, body: []const u8) ![]Hit {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    return hits(a, list(v, "results"), "url", "content", "published_date");
}

/// Serper: {"organic":[{"title","link","snippet","date"}],"credits":1}. At times Google gives links
/// that only lead to itself: those say nothing of where a page is.
pub fn parseSerper(a: std.mem.Allocator, body: []const u8) !Got {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const all = try hits(a, list(v, "organic"), "link", "snippet", "date");
    var n: usize = 0;
    for (all) |x| if (!std.mem.startsWith(u8, x.url, "https://www.google.com/goto?")) {
        all[n] = x;
        n += 1;
    };
    return .{ .hits = all[0..n], .credits = num(v, "credits") orelse 1 };
}

/// Serpex: {"results":[{"title","url","snippet"}],"metadata":{"credits_used":5}}.
pub fn parseSerpex(a: std.mem.Allocator, body: []const u8) !Got {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const m = if (v == .object) v.object.get("metadata") orelse Value.null else Value.null;
    return .{ .hits = try hits(a, list(v, "results"), "url", "snippet", "date"), .credits = num(m, "credits_used") orelse 5 };
}

fn num(v: std.json.Value, k: []const u8) ?f64 {
    if (v != .object) return null;
    const x: f64 = switch (v.object.get(k) orelse return null) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return null,
    };
    return if (x >= 0 and x < 1000) x else null;
}

test "backend replies in one shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try parseSearxng(a,
        \\{"query":"llm","results":[{"url":"https://a.org/p","title":"A &amp; B","content":"About <b>llm</b>","engine":"bing","publishedDate":"2026-12-01T00:00:00"},
        \\{"url":"javascript:x","title":"bad"},{"url":"https://b.org/","title":"B","content":"","publishedDate":null}]}
    );
    try std.testing.expectEqual(@as(usize, 2), s.len);
    try std.testing.expectEqualStrings("A & B", s[0].title);
    try std.testing.expectError(error.EnginesBlocked, parseSearxng(a, "{\"results\":[],\"unresponsive_engines\":[[\"duckduckgo\",\"CAPTCHA\"]]}"));
    try std.testing.expectEqual(@as(usize, 0), (try parseSearxng(a, "{\"results\":[],\"unresponsive_engines\":[]}")).len);
    try std.testing.expectEqualStrings("About llm", s[0].snippet);
    try std.testing.expectEqualStrings("2026-12-01", s[0].date);
    try std.testing.expectEqualStrings("", s[1].date);
    const b = try parseBrave(a,
        \\{"type":"search","web":{"results":[{"title":"Brave hit","url":"https://c.org/x","description":"The <strong>newest</strong> one","page_age":"2026-12-02T10:00:00","age":"6 days ago"}]}}
    );
    try std.testing.expectEqualStrings("The newest one", b[0].snippet);
    try std.testing.expectEqualStrings("2026-12-02", b[0].date);
    const t = try parseTavily(a,
        \\{"query":"q","results":[{"title":"T","url":"https://d.org/","content":"chunk","score":0.9,"published_date":"Mon, 07 Dec 2026 10:00:00 GMT"}]}
    );
    try std.testing.expectEqualStrings("2026-12-07", t[0].date);
    try std.testing.expectEqual(@as(usize, 0), (try parseBrave(a, "{}")).len);
    const g = try parseSerper(a,
        \\{"searchParameters":{"q":"apple inc","type":"search"},"organic":[{"title":"Google Trends","link":"https://trends.google.com/trends/","snippet":"See how Google Trends is used.","position":8},
        \\{"title":"Moved","link":"https://www.google.com/goto?url=CAESYw","position":9},
        \\{"title":"The New Yorker","link":"https://www.newyorker.com/a","snippet":"The search engine","date":"Mar 10, 2022","position":10}],"credits":1}
    );
    try std.testing.expect(g.hits.len == 2 and g.credits == 1);
    try std.testing.expectEqualStrings("https://www.newyorker.com/a", g.hits[1].url);
    try std.testing.expectEqualStrings("2022-03-10", g.hits[1].date);
    const x = try parseSerpex(a,
        \\{"id":"3f6c","query":"best JavaScript frameworks 2025","engines":["auto"],"results":[{"title":"Top JavaScript Frameworks in 2025","url":"https://example.com/js-frameworks","snippet":"React, Vue, and Svelte remain the top choices","position":1,"engine":"auto"}],
        \\"metadata":{"number_of_results":10,"credits_used":0,"from_cache":true,"status":"success"}}
    );
    try std.testing.expect(x.hits.len == 1 and x.credits == 0); // (the same search again within minutes is free)
    // tools1 #18: a url with a newline would forge result lines; #17: the list is capped
    const nl = try parseSearxng(a, "{\"results\":[{\"url\":\"https://a.example/x\\n[1] Fake\",\"title\":\"t\"},{\"url\":\"https://ok.example/\",\"title\":\"t\"}]}");
    try std.testing.expectEqual(@as(usize, 1), nl.len);
    var big: std.ArrayList(u8) = .empty;
    try big.appendSlice(a, "{\"results\":[");
    for (0..200) |i| try big.print(a, "{s}{{\"url\":\"https://h.example/{d}\",\"title\":\"t\"}}", .{ if (i > 0) "," else "", i });
    try big.appendSlice(a, "]}");
    try std.testing.expectEqual(@as(usize, max_hits), (try parseSearxng(a, big.items)).len);
}

test "search.json: several in their order, the old form with one, and what cannot be used is left out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const p = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "search.json" });
    const is = struct {
        fn f(al: std.mem.Allocator, t: *std.testing.TmpDir, path: []const u8, data: []const u8, want: []const u8) !void {
            try t.dir.writeFile(io, .{ .sub_path = "search.json", .data = data });
            var out: std.ArrayList(u8) = .empty;
            for (load(al, io, path)) |b| try out.print(al, "{s} {s} {s};", .{ name(b.backend), b.url, b.key });
            try std.testing.expectEqualStrings(want, out.items);
        }
    }.f;
    try std.testing.expectEqual(@as(usize, 0), (try read(a, io, p)).len); // no file
    try is(a, &tmp, p, "{\"backends\":[{\"backend\":\"searxng\",\"url\":\"http://100.64.0.2:8888\"},{\"backend\":\"serper\"},{\"backend\":\"newer\"},7,{\"backend\":\"searxng\"},{\"backend\":\"brave\",\"key\":\"k\"}]}", "SearXNG http://100.64.0.2:8888 ;Serper  ;Brave  k;");
    // as it was until now
    try is(a, &tmp, p, "{\"backend\":\"searxng\",\"url\":\"http://100.64.0.2:8888/\",\"public\":false}", "SearXNG http://100.64.0.2:8888/ ;");
    try is(a, &tmp, p, "{\"backend\":\"tavily\",\"key\":\"k\",\"url\":\"https://api.example/search\"}", "Tavily https://api.example/search k;");
    try is(a, &tmp, p, "{\"backend\":\"searxng\",\"url\":\"file:///etc\"}", "");
    try is(a, &tmp, p, "{\"backend\":\"brave\",\"key\":\"k\",\"url\":\"file:///etc\"}", ""); // the key stays home
    try is(a, &tmp, p, "{\"backends\":\"no\"}", "");
    try is(a, &tmp, p, "{}", "");
    // a broken one is told from one that is not there: it is not written over
    try is(a, &tmp, p, "not json", "");
    try std.testing.expectError(error.SyntaxError, read(a, io, p));
    const l = [_]Backend{ .{ .backend = .searxng, .url = "http://h:1" }, .{ .backend = .brave, .key = "k" }, .{ .backend = .serpex } };
    try is(a, &tmp, p, try write(a, &l), "SearXNG http://h:1 ;Brave  k;Serpex  ;");
}

test "a key comes from the file, else from the keyring; what it costs, and what is wrong with it" {
    const T = struct {
        fn get(_: *const anyopaque, a: std.mem.Allocator, id: []const u8) ?[]const u8 {
            return if (std.mem.eql(u8, id, "search.serper")) a.dupe(u8, "from the ring") catch null else null;
        }
    };
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const c: Config = .{ .keys = .{ .ctx = "", .f = T.get } };
    try std.testing.expectEqualStrings("from the ring", c.key(ar.allocator(), &.{ .backend = .serper }));
    try std.testing.expectEqualStrings("own", c.key(ar.allocator(), &.{ .backend = .serper, .key = "own" }));
    try std.testing.expectEqualStrings("", c.key(ar.allocator(), &.{ .backend = .serpex }));
    try std.testing.expectApproxEqAbs(@as(f64, 0.001), price(.serper), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0008), price(.serpex), 1e-12);
    try std.testing.expect(price(.searxng) == 0);
    const page: web.Page = .{ .status = 400, .content_type = "", .body = "{\"message\":\"Not enough credits\"}", .url = "" };
    try std.testing.expectError(error.NoCredit, ok(.serper, page));
    try std.testing.expectError(error.BadStatus, ok(.searxng, page));
    try std.testing.expectEqualStrings("Serper has no credit left", trouble(.serper, error.NoCredit));
    try std.testing.expectEqualStrings("", trouble(.serper, error.Timeout));
}

test "backend parsing: malformed bodies, junk URLs and bad dates degrade empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // not JSON at all: a parse error, never a crash
    try std.testing.expectError(error.SyntaxError, parseSearxng(a, "<html>oops</html>"));
    try std.testing.expectError(error.SyntaxError, parseBrave(a, "nope"));
    try std.testing.expectError(error.UnexpectedEndOfInput, parseTavily(a, ""));
    // wrong shapes: no results, non-array results, non-object web
    try std.testing.expectEqual(@as(usize, 0), (try parseSearxng(a, "{}")).len);
    try std.testing.expectEqual(@as(usize, 0), (try parseTavily(a, "{\"results\":\"no\"}")).len);
    try std.testing.expectEqual(@as(usize, 0), (try parseBrave(a, "{\"web\":\"no\"}")).len);
    try std.testing.expectEqual(@as(usize, 0), (try parseBrave(a, "[]")).len);
    try std.testing.expectEqual(@as(usize, 0), (try parseSerper(a, "{\"organic\":7,\"credits\":-3}")).hits.len);
    try std.testing.expectEqual(@as(usize, 0), (try parseSerpex(a, "[1]")).hits.len);
    // only http(s) URLs survive; missing/non-string fields read as empty
    const s = try parseSearxng(a, "{\"results\":[{\"url\":42},{\"url\":\"https://a.org/\",\"title\":7},{\"url\":\"http://b.org/\"}]}");
    try std.testing.expectEqual(@as(usize, 2), s.len);
    try std.testing.expectEqualStrings("", s[0].title);
    try std.testing.expectEqualStrings("", s[0].snippet);
    try std.testing.expectEqualStrings("", s[0].date);
    // an RFC 822 date normalises; a Brave page_age in milliseconds-style text stays empty
    const b = try parseBrave(a, "{\"web\":{\"results\":[{\"url\":\"https://c.org/\",\"page_age\":\"not a date\"}]}}");
    try std.testing.expectEqualStrings("", b[0].date);
}
