//! Fuzz targets for what comes from the web beside the pages themselves (tools_fuzz.zig):
//! search results, the list of public search servers, icons, links and addresses.
const std = @import("std");
const fuzz = @import("../../tests/broken_input/fuzz.zig");
const ddg = @import("ddg.zig");
const engines = @import("engines.zig");
const favicons = @import("favicons.zig");
const links = @import("links.zig");
const url_out = @import("../permissions/url_out.zig");
const web = @import("web.zig");
const cites = @import("cites.zig");
const dates = @import("dates.zig");
const domains = @import("domains.zig");

const words = [_][]const u8{
    "<a class=\"result__a\" href=\"", "class=\"result__snippet\"", "result-link", "result-snippet", "//duckduckgo.com/l/?uddg=", "https%3A%2F%2Fa.example%2F", "%0a",    "%",     "%zz",
    "&#10;",                          "&#x1b;",                    "&#1114112;",  "</a>",           "</td>",                     "<",                          ">",      "\"",    "'",
    "http://",                        "https://",                  "//",          "..",             "/",                         "?",                          "#",      ":",     "@",
    "[::1]",                          "a.example",                 "co.uk",       ".",              "www.",                      ":80",                        ":99999", "\\",    " ",
    "<link rel=icon href=",           "sizes=",                    "9999x9999",   "-1x-1",          "type=image/png",            "<body>",                     "href=",  "&amp;", "2026-12-08",
    "9999999999999",                  "7th December 2026",         "\xc3\xa4",    "\xff",           "%F0%9F",                    "utm_a=1",                    "&",      "=",     "arxiv.org/pdf/1.2v3",
};

/// What a hit shows stands in lines of its own ("[1] title", the address under it): with a line
/// break in it a page could write results that no search gave.
fn oneLine(s: []const u8) !void {
    for (s) |c| if (c == '\n' or c == '\r') {
        std.debug.print("a line break in \"{f}\"\n", .{std.ascii.hexEscape(s, .lower)});
        return error.Invariant;
    };
}

fn hits(l: []const ddg.Hit) !void {
    for (l) |h| {
        try oneLine(h.title);
        try oneLine(h.url);
        try oneLine(h.snippet);
        try oneLine(h.date);
        if (!std.mem.startsWith(u8, h.url, "http")) return error.Invariant;
    }
}

fn pageOne(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    _ = ddg.refused(200, in);
    if (ddg.parse(a, in, 20)) |l| try hits(l) else |_| {}
    if (ddg.parseLite(a, in, 20)) |l| try hits(l) else |_| {}
    const icon = favicons.iconLink(a, in, "https://www.a.example/x/y") orelse return;
    if (!std.mem.startsWith(u8, icon, "http") or !favicons.sameSite(a, icon, "https://a.example/")) return error.Invariant;
}

test "fuzz: a search page, and the icon a page names" {
    const seeds = [_][]const u8{
        @embedFile("../testdata/ddg.html"),
        "<a rel=\"nofollow\" href=\"//duckduckgo.com/l/?uddg=https%3A%2F%2Fziglang.org%2F&amp;rut=1\" class='result-link'>Home &#x26A1; Zig</a></td></tr><td class='result-snippet'>Zig is a <b>language</b>.</td>",
        "<a class=\"result__a\" href=\"http://x\">t</a><span>2026-01-02T00:00</span><a class=\"result__snippet\">s</a>",
        "<head><link rel=\"shortcut icon\" sizes=\"16x16 32x32\" type=\"image/png\" href=\"/i.png?x#y\"><link rel=apple-touch-icon href=//static.a.example/t.png></head><body>",
    };
    try fuzz.run("search_page", &seeds, .{ .words = &words }, {}, pageOne);
}

fn jsonOne(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    if (engines.parseSearxng(a, in)) |l| try hits(l) else |_| {}
    if (engines.parseBrave(a, in)) |l| try hits(l) else |_| {}
    if (engines.parseTavily(a, in)) |l| try hits(l) else |_| {}
    if (engines.parseSerper(a, in)) |g| try hits(g.hits) else |_| {}
    if (engines.parseSerpex(a, in)) |g| try hits(g.hits) else |_| {}
}

test "fuzz: the JSON of the search engines, and the list of public ones" {
    const seeds = [_][]const u8{
        "{\"results\":[{\"url\":\"https://a.org/p\",\"title\":\"A &amp; B\",\"content\":\"About <b>llm</b>\",\"publishedDate\":\"2026-12-01T00:00:00\"},{\"url\":\"https://b.org/\",\"title\":\"B\",\"content\":\"\",\"published_date\":\"Mon, 07 Dec 2026 10:00:00 GMT\"}]}",
        "{\"web\":{\"results\":[{\"title\":\"Hit\",\"url\":\"https://c.org/x\",\"description\":\"The <strong>newest</strong>\",\"page_age\":\"2026-12-02T10:00:00\"}]}}",
        "{\"instances\":{\"https://s.example/\":{\"network_type\":\"normal\",\"error\":null,\"timing\":{\"search\":{\"success_percentage\":100}},\"uptime\":{\"uptimeWeek\":99.5}}}}",
    };
    try fuzz.run("search_json", &seeds, .{ .json = true, .words = &words }, {}, jsonOne);
}

fn addressOne(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const cut = std.mem.indexOfScalar(u8, in, '\n') orelse in.len;
    const url = in[0..cut];
    const rest = in[@min(in.len, cut + 1)..];
    _ = favicons.canonicalType(url);
    _ = favicons.sniff(url);
    _ = favicons.registrable(url);
    _ = favicons.originFavicon(a, url);
    if (favicons.normalizeDomain(a, url) catch null) |d| for (d) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-' and c != '.') return error.Invariant;
    for ([_][2][]const u8{ .{ "https://a.example/x/y?q", url }, .{ url, rest } }) |p| if (favicons.resolveUrl(a, p[0], p[1])) |u| {
        if (!std.mem.startsWith(u8, u, "http://") and !std.mem.startsWith(u8, u, "https://")) return error.Invariant;
    };
    // where a redirect goes: never from https to http
    if (std.Uri.parse(url)) |uri| {
        const to = web.join(a, url, uri, rest) catch "";
        if (std.ascii.startsWithIgnoreCase(url, "https://") and std.ascii.startsWithIgnoreCase(to, "http://")) return error.Invariant;
    } else |_| {}
    // the forms of an address have one form themselves
    var b: [2][4096]u8 = undefined;
    const odd = for (url, 0..) |c, i| { // (a "%" that escapes nothing can become part of an escape)
        if (c == '%' and !(i + 2 < url.len and std.ascii.isHex(url[i + 1]) and std.ascii.isHex(url[i + 2]))) break true;
    } else false;
    if (!odd) if (links.form(&b[0], url)) |f| {
        const again = links.form(&b[1], try std.mem.concat(a, u8, &.{ "https://", f })) orelse return error.Invariant;
        if (!std.mem.eql(u8, f, again)) return error.Invariant;
    };
    _ = links.stands(rest, url);
    if (links.Page.init(a, url)) |p_| {
        var p = p_;
        try p.text(rest);
        try p.html(rest, url);
        for (p.out.items) |u| if (!std.ascii.startsWithIgnoreCase(u, "http")) return error.Invariant;
    } else |_| {}
    for ([_]url_out.Before{ .stranger, .seen, .allowed }) |h| _ = url_out.asks(url, .{ .foreign = true, .host = h });
    _ = url_out.named(rest, url);
    _ = cites.domain(url);
    _ = try cites.key(a, url);
    var q: [64]u8 = undefined;
    _ = cites.normQuery(&q, url);
    if (dates.norm(a, url)) |d| if (d.len != 10) return error.Invariant;
    const d: domains.Domains = .{ .allowed = &.{ "a.example", url }, .blocked = &.{"b.example/x*y"} };
    if (domains.valid(url)) _ = try d.query(a, rest);
    _ = d.allows(rest, true);
    _ = d.allows(rest, false);
}

test "fuzz: addresses, links and dates" {
    const seeds = [_][]const u8{
        "https://a.example/x_(y)/?p=1&q=%C3%A4~\nsee https://a.example/k/4f9a/ and <a href=\"../up?x=1&amp;y=2#top\">",
        "http://user:pw@[2001:db8::1]:8080/a/../b/./c?d=e#f\n//b.example/x",
        "https://docs.example/search?q=https%253A%252F%252Fevil.example%2Fhunter2\n<a href=/rel>x</a><A HREF='../up'>",
        "https://arxiv.org/pdf/2501.01234v2.pdf?utm_source=x&ref=y\n?q=2",
        "7th December 2026\n",
        "1765152000\nimage/png; charset=x",
    };
    try fuzz.run("address", &seeds, .{ .iters = 1000, .words = &words }, {}, addressOne);
}

const head_words = words ++ [_][]const u8{
    "HTTP/1.1 200 OK\r\n", "HTTP/1.1 302 Found\r\n", "Location: ", "Location: /x\r\n", "Content-Encoding: gzip\r\n", "Content-Encoding: deflate\r\n", "Transfer-Encoding: chunked\r\n", "Content-Length: 3\r\n", "Content-Length: 18446744073709551615\r\n", "\r\n", "\r\n\r\n", "5\r\n", "0\r\n\r\n", "\x1f\x8b\x08\x00",
};

fn getOne(f: *@import("../mcp/mcp_fuzz.zig").Fake, gpa: std.mem.Allocator, in: []const u8) !void {
    f.say = in;
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const url = try std.fmt.allocPrint(ar.allocator(), "http://127.0.0.1:{d}/a", .{f.port});
    const p = web.get(ar.allocator(), std.testing.io, url, .{ .allow_private = true, .timeout_ms = 1500, .max_bytes = 1 << 16, .max_redirects = 2 }) catch return;
    if (p.body.len > 1 << 16) return error.Invariant;
}

test "fuzz: a page over HTTP: its head, chunks, compressed bytes, where it leads to" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var z: std.Io.Writer.Allocating = .init(gpa);
    defer z.deinit();
    try z.writer.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Encoding: gzip\r\n\r\n");
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var c = try std.compress.flate.Compress.init(&z.writer, window, .gzip, .level_4);
    try c.writer.writeAll(@embedFile("../testdata/ddg.html"));
    try c.finish();
    const seeds = [_][]const u8{
        z.written(),
        "HTTP/1.1 302 Found\r\nLocation: ../b?c#d\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n5;x=y\r\nhello\r\nA\r\n0123456789\r\n0\r\nT: u\r\n\r\n",
        "HTTP/1.0 200 OK\nContent-Type: text/plain\n\nplain",
    };
    var f: @import("../mcp/mcp_fuzz.zig").Fake = .{ .fd = -1, .port = 0 };
    try f.start();
    defer f.stop();
    try fuzz.run("page_http", &seeds, .{ .iters = 150, .words = &head_words }, &f, getOne);
}
