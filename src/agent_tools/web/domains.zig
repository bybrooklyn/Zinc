//! allowed_domains / blocked_domains of a server-tool entry (Anthropic's rules): a domain
//! covers its subdomains, a path matches what starts with it (`*` in the path: anything),
//! web fetch matches on the domain alone (an entry with a path never matches it).
const std = @import("std");

pub const Domains = struct {
    allowed: []const []const u8 = &.{},
    blocked: []const []const u8 = &.{},

    pub fn empty(d: Domains) bool {
        return d.allowed.len == 0 and d.blocked.len == 0;
    }

    /// Whether `url` may be shown (search) or fetched (fetch).
    pub fn allows(d: Domains, url: []const u8, fetch: bool) bool {
        for (d.blocked) |e| if (matches(e, url, fetch)) return false;
        if (d.allowed.len == 0) return true;
        for (d.allowed) |e| if (matches(e, url, fetch)) return true;
        return false;
    }

    /// The query with site: operators, so the engine returns pages we may show (one
    /// allowed domain; several are left to the filter).
    pub fn query(d: Domains, a: std.mem.Allocator, q: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, q);
        if (d.allowed.len == 1) try out.print(a, " site:{s}", .{host(d.allowed[0])});
        for (d.blocked) |e| try out.print(a, " -site:{s}", .{host(e)});
        return out.items;
    }
};

fn host(entry: []const u8) []const u8 {
    @setRuntimeSafety(true);
    return entry[0 .. std.mem.indexOfScalar(u8, entry, '/') orelse entry.len];
}

/// A valid entry: no scheme, no wildcard, port, userinfo, query or bracket in the domain, ASCII.
pub fn valid(entry: []const u8) bool {
    const h = host(entry);
    if (h.len == 0 or std.mem.indexOf(u8, entry, "://") != null or std.mem.indexOfAny(u8, h, "*:@?#[]\\") != null) return false;
    for (entry) |ch| if (ch <= ' ' or ch >= 0x7f) return false;
    return true;
}

fn matches(entry: []const u8, url: []const u8, fetch: bool) bool {
    @setRuntimeSafety(true);
    const u = std.Uri.parse(url) catch return false;
    var hb: [256]u8 = undefined;
    const h = std.mem.trimEnd(u8, (u.host orelse return false).toRaw(&hb) catch return false, "."); // "bad.com." is bad.com
    const eh = host(entry);
    const ec = std.mem.trimEnd(u8, eh, ".");
    const host_ok = std.ascii.eqlIgnoreCase(h, ec) or (h.len > ec.len and h[h.len - ec.len - 1] == '.' and std.ascii.eqlIgnoreCase(h[h.len - ec.len ..], ec));
    if (!host_ok) return false;
    if (eh.len == entry.len) return true;
    if (fetch) return false;
    var pb: [2048]u8 = undefined;
    const path = u.path.toRaw(&pb) catch return false;
    return glob(entry[eh.len..], path);
}

/// `pat` matches a prefix of `s`; `*` matches any run. Linear: the first
/// segment is anchored, each later segment is found once, in order, with the
/// earliest match (any later match leaves less room, never more).
fn glob(pat: []const u8, s: []const u8) bool {
    @setRuntimeSafety(true);
    if (pat.len == 0) return true;
    var p: usize = 0;
    var t: usize = 0;
    if (pat[0] != '*') {
        const end = std.mem.indexOfScalar(u8, pat, '*') orelse pat.len;
        if (s.len < end or !std.mem.eql(u8, pat[0..end], s[0..end])) return false;
        p = end;
        t = end;
    }
    while (p < pat.len) {
        while (p < pat.len and pat[p] == '*') p += 1;
        if (p == pat.len) return true;
        const end = std.mem.indexOfScalarPos(u8, pat, p, '*') orelse pat.len;
        const seg = pat[p..end];
        const at = std.mem.indexOf(u8, s[t..], seg) orelse return false;
        t += at + seg.len;
        p = end;
    }
    return true;
}

test "domains: subdomains, paths, wildcards, fetch on the domain alone" {
    const d: Domains = .{ .allowed = &.{ "example.com", "docs.python.org", "blog.org/posts/*/2025" } };
    try std.testing.expect(d.allows("https://example.com/x", false));
    try std.testing.expect(d.allows("https://docs.example.com/", true));
    try std.testing.expect(!d.allows("https://python.org/", false));
    try std.testing.expect(!d.allows("https://notexample.com/", false));
    try std.testing.expect(d.allows("https://blog.org/posts/a/2025/x", false));
    try std.testing.expect(!d.allows("https://blog.org/posts/a/2025/x", true));
    const b: Domains = .{ .blocked = &.{"bad.com"} };
    try std.testing.expect(!b.allows("http://www.bad.com/", true) and b.allows("http://good.com/", true));
    // tools1 #4 #15: a rooted host is the same host; an entry that could never match is refused
    try std.testing.expect(!b.allows("https://bad.com./page", true) and !b.allows("https://www.bad.com./", false));
    try std.testing.expect(!valid("bad.com:443") and !valid("u@bad.com") and !valid("bad.com?x") and valid("a.org/x?y"));
    try std.testing.expect(valid("example.com/*/articles") and !valid("*.example.com") and !valid("https://a.com"));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("zig", try d.query(arena.allocator(), "zig"));
    try std.testing.expectEqualStrings("zig site:a.org", try (Domains{ .allowed = &.{"a.org/x"} }).query(arena.allocator(), "zig"));
    try std.testing.expectEqualStrings("zig -site:bad.com", try b.query(arena.allocator(), "zig"));
}

test "domains: empty, non-URL and malformed inputs never allow" {
    // empty config is unrestricted: anything goes, no parse needed
    try std.testing.expect((Domains{}).allows("https://anything.example/", false));
    try std.testing.expect((Domains{}).allows("not a url", false));
    // an entry without a scheme or with a wildcard/invalid byte is refused by valid()
    try std.testing.expect(!valid(""));
    try std.testing.expect(!valid(" "));
    try std.testing.expect(!valid("a b.com"));
    try std.testing.expect(!valid("/path-only"));
    try std.testing.expect(!valid("ex\u{7f}.com"));
    // hostname comparison is case-insensitive, subdomains need the dot boundary
    const d: Domains = .{ .allowed = &.{"Example.COM"} };
    try std.testing.expect(d.allows("https://EXAMPLE.com/", false));
    try std.testing.expect(d.allows("https://WWW.example.com/", false));
    try std.testing.expect(!d.allows("https://badexample.com/", false));
    // with an allow-list, an unparseable URL matches nothing
    try std.testing.expect(!d.allows("not a url", false));
    try std.testing.expect(!d.allows("", false));
    // blocked wins over allowed for the same host
    const both: Domains = .{ .allowed = &.{"example.com"}, .blocked = &.{"example.com"} };
    try std.testing.expect(!both.allows("https://example.com/", false));
    // query(): several allowed stay off the query, every blocked is a -site:
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const q = try (Domains{ .allowed = &.{ "a.com", "b.com" }, .blocked = &.{ "c.com/x", "d.com" } }).query(arena.allocator(), "zig");
    try std.testing.expectEqualStrings("zig -site:c.com -site:d.com", q);
}

test "domains: many stars in a path do not blow up (glob is not exponential)" {
    // before the iterative wildcard match this pattern/path pair took >20M
    // recursive calls (an entry like this hangs search filtering for minutes)
    const d: Domains = .{ .allowed = &.{"blog.org/*a*a*a*a*a*a*a*b"} };
    var path_buf: [512]u8 = undefined;
    path_buf[0] = '/';
    var pos: usize = 1;
    for (0..200) |_| {
        path_buf[pos] = 'a';
        pos += 1;
    }
    var url_buf: [512]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://blog.org{s}", .{path_buf[0..pos]});
    try std.testing.expect(!d.allows(url, false));
    // and a genuine match through the same stars still matches
    // stars match any run (including empty), so seven a's each eat one 'a'
    try std.testing.expect(d.allows("https://blog.org/xxaaaaaaab", false));
    try std.testing.expect(!d.allows("https://blog.org/xxaaaaaaa", false));
    // consecutive stars, a trailing star, and the anchored first segment
    try std.testing.expect((Domains{ .allowed = &.{"blog.org/**"} }).allows("https://blog.org/anything", false));
    try std.testing.expect((Domains{ .allowed = &.{"blog.org/a**b"} }).allows("https://blog.org/axxb", false));
    try std.testing.expect(!(Domains{ .allowed = &.{"blog.org/ab*"} }).allows("https://blog.org/xab", false));
    // a long literal segment after a star: found in one scan, not rescanned per retry
    var seg_buf: [200]u8 = undefined;
    @memset(&seg_buf, 'a');
    const seg = seg_buf[0..];
    const hit = try std.fmt.allocPrint(std.testing.allocator, "https://blog.org/{s}b", .{seg});
    defer std.testing.allocator.free(hit);
    const miss = try std.fmt.allocPrint(std.testing.allocator, "https://blog.org/{s}", .{seg});
    defer std.testing.allocator.free(miss);
    const long: Domains = .{ .allowed = &.{try std.fmt.allocPrint(std.testing.allocator, "blog.org/*{s}b", .{seg})} };
    defer std.testing.allocator.free(long.allowed[0]);
    try std.testing.expect(long.allows(hit, false));
    try std.testing.expect(!long.allows(miss, false));
}
