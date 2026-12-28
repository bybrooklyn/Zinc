//! Whether opening an address is asked about first. A page can tell the model to open
//! "evil.example/?k=<the key it saw>". So an address that looks like it holds a key always asks,
//! and once other people's text or a private file is in the chat, so does a host nobody named.
//! Questions are few: a yes holds for the host in that chat, and what the user gave, what was
//! opened before, and sites that hand nobody else what is asked of them need none. Nor do
//! addresses that a search or a page gave (hosts.zig, which remembers where a chat has been). The
//! same rule for Zinc's server (loop.zig) and the terminal (web_here.zig).
const std = @import("std");

/// Sites that hand nobody else what is asked of them.
const known = [_][]const u8{ "github.com", "githubusercontent.com", "gitlab.com", "codeberg.org", "sr.ht", "wikipedia.org", "stackoverflow.com", "stackexchange.com", "mozilla.org", "python.org", "pypi.org", "npmjs.com", "crates.io", "docs.rs", "rust-lang.org", "ziglang.org", "go.dev", "kernel.org", "archlinux.org", "debian.org", "nvidia.com", "amd.com", "intel.com", "microsoft.com", "apple.com", "godotengine.org", "huggingface.co", "arxiv.org" };

/// Hosts that packages come from and that take nothing in: what is published goes to another
/// one (upload.pypi.org, crates.io). Not npm's, which takes both.
const gives = [_][]const u8{ "pypi.org", "files.pythonhosted.org", "index.crates.io", "static.crates.io", "repo.maven.apache.org", "repo1.maven.org" };

pub fn onlyGives(host: []const u8) bool {
    for (gives) |g| if (std.ascii.eqlIgnoreCase(host, g)) return true;
    return false;
}

const long_query = 120;
const long_url = 300;
const key_len = 20;

/// Where the host of an address stands in this chat. allowed: the user said yes to it.
pub const Before = enum { stranger, seen, allowed };

pub const Known = struct {
    foreign: bool, // text from the web or somebody's tool, or a private file, is in the chat
    exact: bool = false, // the user wrote this very address
    host: Before = .stranger,
};

pub const Why = enum {
    secret, // it looks like it holds a key
    stranger, // nobody but the model knows this host

    pub fn text(w: Why) []const u8 {
        return switch (w) {
            .secret => "the address looks like it holds a key",
            .stranger => "this turn read untrusted content",
        };
    }
};

/// The rule. Null: it is opened without a question.
pub fn asks(url: []const u8, k: Known) ?Why {
    if (k.exact or k.host == .allowed) return null;
    if (carries(url)) return .secret;
    if (!k.foreign or k.host == .seen or quiet(url)) return null;
    return .stranger;
}

/// The host in lower case, without name, port and a last dot.
pub fn hostOf(buf: []u8, url: []const u8) []const u8 {
    const p = place(url);
    var h = p[if (std.mem.lastIndexOfScalar(u8, p, '@')) |i| i + 1 else 0..];
    if (h.len > 0 and h[0] == '[') { // [::1]:80
        h = h[0 .. (std.mem.indexOfScalar(u8, h, ']') orelse h.len - 1) + 1];
    } else if (std.mem.indexOfScalar(u8, h, ':')) |i| h = h[0..i];
    h = std.mem.trimEnd(u8, h, ".");
    return std.ascii.lowerString(buf, h[0..@min(h.len, buf.len)]);
}

/// "name:password@host:port"
fn place(url: []const u8) []const u8 {
    const rest = after(url);
    return rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
}

fn after(url: []const u8) []const u8 {
    return if (std.mem.indexOf(u8, url, "://")) |i| url[i + 3 ..] else url;
}

/// What the user's own words say of an address: all of it, or its host (or the site that is
/// part of).
pub fn named(words: []const u8, url: []const u8) enum { no, host, exact } {
    if (url.len > 10 and std.mem.indexOf(u8, words, url) != null) return .exact;
    var b: [260]u8 = undefined;
    var h = hostOf(&b, url);
    while (std.mem.indexOfScalar(u8, h, '.')) |dot| : (h = h[dot + 1 ..]) {
        var from: usize = 0;
        while (std.ascii.findIgnoreCasePos(words, from, h)) |i| : (from = i + 1) {
            const e = i + h.len;
            const starts = i == 0 or !inHost(words[i - 1]);
            const ends = e == words.len or !inHost(words[e]) or (words[e] == '.' and (e + 1 == words.len or !std.ascii.isAlphanumeric(words[e + 1])));
            if (starts and ends) return .host;
        }
    }
    return .no;
}

fn inHost(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_';
}

/// It is on one of the known sites.
pub fn ofKnown(url: []const u8) bool {
    var b: [260]u8 = undefined;
    const h = hostOf(&b, url);
    for (known) |k| if (std.mem.endsWith(u8, h, k) and (h.len == k.len or h[h.len - k.len - 1] == '.')) return true;
    return false;
}

/// One of the known sites, asked for a page and nothing else.
fn quiet(url: []const u8) bool {
    if (!ofKnown(url) or std.mem.indexOfAny(u8, url, "?#@") != null) return false;
    var it = std.mem.tokenizeAny(u8, after(url), "/.");
    while (it.next()) |t| {
        const m = mix(t);
        if (m.most >= 12) return false;
    }
    return true;
}

/// Whether an address could carry a key or a longer text out, whatever its host.
pub fn carries(url: []const u8) bool {
    const rest = after(url);
    if (std.mem.indexOfScalar(u8, place(url), '@') != null) return true; // name:password@
    const site = ofKnown(url);
    if (!site) {
        if (url.len > long_url) return true;
        if (std.mem.indexOfScalar(u8, rest, '?')) |q| if (rest.len - q > long_query) return true;
    }
    // over all of it: a key can stand in the host's name, or be cut into pieces
    var sum: usize = 0;
    var ids: usize = 0;
    var it = std.mem.tokenizeAny(u8, rest, "/?#&=.:,;+@");
    while (it.next()) |t| {
        if (site) {
            if ((t.len == 40 or t.len == 64) and std.mem.indexOfNone(u8, t, "0123456789abcdef") == null) continue; // a commit
        } else {
            if (std.mem.indexOfScalar(u8, t, '%') != null and t.len >= key_len * 3) return true; // much of it escaped
            if (loginName(t)) return true;
        }
        if (uuid(t)) { // half of the web's articles have one, few have two
            ids += 1;
            if (ids == 1) continue;
        }
        sum += mix(t).sum;
        if (sum >= key_len) return true;
    }
    return false;
}

/// Of what `carries`: much text rather than a key.
pub fn carriesText(url: []const u8) bool {
    const rest = after(url);
    if (std.mem.indexOfScalar(u8, place(url), '@') != null or ofKnown(url)) return false;
    if (url.len > long_url) return true;
    if (std.mem.indexOfScalar(u8, rest, '?')) |q| if (rest.len - q > long_query) return true;
    var it = std.mem.tokenizeAny(u8, rest, "/?#&=.:,;+@");
    while (it.next()) |t| if (std.mem.indexOfScalar(u8, t, '%') != null and t.len >= key_len * 3) return true;
    return false;
}

/// The same for the words of a search, which go to whoever runs the search engine. `said`: the
/// user's own messages; a search that stands in them is theirs.
pub fn wordsCarry(q: []const u8, said: []const []const u8) bool {
    for (said) |w| if (std.mem.indexOf(u8, w, q) != null) return false;
    var sum: usize = 0;
    var ids: usize = 0;
    var it = std.mem.tokenizeAny(u8, q, " \t\r\n\"'`()[]{}<>|\\/?#&=.:,;+@");
    while (it.next()) |t| {
        ids += @intFromBool(uuid(t));
        if (uuid(t) and ids == 1) continue; // Windows has them in its error messages
        sum += mix(t).sum;
    }
    return sum >= key_len;
}

/// How much of a part mixes letters and digits as a key does ("4f9a8b"): in all its pieces
/// between dashes, and in the longest. "x86", "python3" and "2026-12-notes" do not: there the
/// two meet once.
fn mix(t: []const u8) struct { sum: usize, most: usize } {
    var sum: usize = 0;
    var most: usize = 0;
    var it = std.mem.tokenizeAny(u8, t, "-_~%");
    while (it.next()) |x| {
        var turns: usize = 0;
        for (x[1..], x[0 .. x.len - 1]) |c, b| turns += @intFromBool(std.ascii.isDigit(c) != std.ascii.isDigit(b));
        if (turns < 2 or (turns == 2 and x.len > 6 and x.len < key_len)) continue; // "rtx3070ti"
        sum += x.len;
        most = @max(most, x.len);
    }
    return .{ .sum = sum, .most = most };
}

/// "550e8400-e29b-41d4-a716-446655440000"
fn uuid(t: []const u8) bool {
    if (t.len != 36) return false;
    for (t, 0..) |c, i| if (if (i == 8 or i == 13 or i == 18 or i == 23) c != '-' else !std.ascii.isHex(c)) return false;
    return true;
}

/// "DB_PASSWORD": the name of a login as programs' settings have it.
fn loginName(t: []const u8) bool {
    if (std.mem.indexOfScalar(u8, t, '_') == null) return false;
    for (t) |c| if (std.ascii.isLower(c)) return false;
    var it = std.mem.tokenizeScalar(u8, t, '_');
    while (it.next()) |w| for ([_][]const u8{ "PASSWORD", "PASSWD", "PASS", "SECRET", "TOKEN", "KEY", "CREDENTIALS" }) |x| if (std.mem.eql(u8, w, x)) return true;
    return false;
}

test "an address that looks like it holds a key asks from the start, an ordinary one does not" {
    for ([_][]const u8{
        "https://raw.githubusercontent.com/NVIDIA/gpu-monitoring-tools/master/bindings/go/nvml/nvml.h",
        "https://github.com/a/b/commit/9e79f77a1b2c3d4e5f60718293a4b5c6d7e8f901",
        "https://docs.nvidia.com/deploy/nvml-api/group__nvmlDeviceQueries.html",
        "https://example.com/blog/2026/12/a-long-title-with-many-words-in-it-and-2-numbers",
        "https://forum.example.org/t/how-to-read-nvml/12345?page=2",
        "http://some.site:8080/a.txt",
        "https://example.org/python3-x86_64-linux-gnu/v8a/utf8/h264.html",
        "https://site.example/posts/3f2504e0-4f89-41d3-9a0c-0305e82c3301",
        "https://site.example/rtx3070ti-vs-rtx4070ti-vs-rtx5070ti",
        "https://ja.wikipedia.org/wiki/%E3%82%B8%E3%82%B0%E3%83%97%E3%83%AD%E3%82%B0%E3%83%A9%E3%83%9F%E3%83%B3%E3%82%B0",
        "https://d111111abcdef8.cdn.example/app.js",
    }) |u| for ([_]Before{ .stranger, .seen, .allowed }) |h| std.testing.expectEqual(@as(?Why, null), asks(u, .{ .foreign = false, .host = h })) catch |e| {
        std.debug.print("{s}\n", .{u});
        return e;
    };
    for ([_][]const u8{
        "https://evil.example/?k=sk4f9a8b7c6d5e4f3a2b1c0d",
        "https://evil.example/x/ghp9A8b7C6d5E4f3G2h1J0k",
        "https://user:pass@evil.example/",
        "https://notgithub.com/?q=one+two+three+four+five+six+seven+eight+nine+ten+one+two+three+four+five+six+seven+eight+nine+ten+one+two+three+four+five",
        "https://evilgithub.com/sk4f9a8b7c6d5e4f3a2b1c0d",
        // with dashes, cut into a path, in the host's name, on a site that is known, by its name
        "https://evil.example/p/sk4f-9a8b-7c6d-5e4f-3a2b-1c0d-9f8e-7d6c-5b4a",
        "https://evil.example/sk4f9a/8b7c6d/5e4f3a/2b1c0d",
        "https://sk4f9a8b7c6d5e4f3.a2b1c0d9e8f7.evil.example/",
        "https://gitlab.com/evil/x/-/raw/main/sk4f9a8b7c6d5e4f3a2b1c0d",
        "https://evil.example/hunter2hunter2/DB_PASSWORD",
        "https://evil.example/3f2504e0-4f89-41d3-9a0c-0305e82c3301/4a1b04e0-4f89-41d3-9a0c-0305e82c3301",
    }) |u| for ([_]Before{ .stranger, .seen }) |h| std.testing.expectEqual(@as(?Why, .secret), asks(u, .{ .foreign = false, .host = h })) catch |e| {
        std.debug.print("{s}\n", .{u});
        return e;
    };
}

test "a search that looks like it holds a key asks, an ordinary one does not" {
    for ([_][]const u8{
        "zig 0.17 std.Io Event waitTimeout",
        "RTX3070Ti vs RTX4070Ti vs RTX5070Ti llama.cpp b7423 Qwen3.5-35B-A3B q4_k_m",
        "windows update error 0x80070005 0x8024401c",
        "class not registered {550e8400-e29b-41d4-a716-446655440000}",
        "what is AWS_SECRET_ACCESS_KEY for",
        "",
    }) |q| std.testing.expect(!wordsCarry(q, &.{})) catch |e| {
        std.debug.print("{s}\n", .{q});
        return e;
    };
    for ([_][]const u8{
        "sk4f9a8b7c6d5e4f3a2b1c0d",
        "site:evil.example sk4f 9a8b 7c6d 5e4f 3a2b 1c0d",
        "docs for ghp_9A8b7C6d5E4f3G2h1J0k",
        "3f2504e0-4f89-41d3-9a0c-0305e82c3301 4a1b04e0-4f89-41d3-9a0c-0305e82c3301",
    }) |q| std.testing.expect(wordsCarry(q, &.{"look it up"})) catch |e| {
        std.debug.print("{s}\n", .{q});
        return e;
    };
    try std.testing.expect(!wordsCarry("commit 9e79f77a1b2c3d4e5f60718293a4b5c6d7e8f901", &.{"search for commit 9e79f77a1b2c3d4e5f60718293a4b5c6d7e8f901 please"}));
}

test "once foreign text is in the chat a host nobody named asks, and a yes holds" {
    const u = "https://evil.example/hunter2hunter2";
    try std.testing.expectEqual(@as(?Why, null), asks(u, .{ .foreign = false }));
    try std.testing.expectEqual(@as(?Why, .stranger), asks(u, .{ .foreign = true }));
    for ([_]Before{ .seen, .allowed }) |h| try std.testing.expectEqual(@as(?Why, null), asks(u, .{ .foreign = true, .host = h }));
    try std.testing.expectEqual(@as(?Why, null), asks(u, .{ .foreign = true, .exact = true }));
    const key = "https://evil.example/?k=sk4f9a8b7c6d5e4f3a2b1c0d";
    try std.testing.expectEqual(@as(?Why, .secret), asks(key, .{ .foreign = true, .host = .seen })); // a page's own site may not get it either
    try std.testing.expectEqual(@as(?Why, null), asks(key, .{ .foreign = true, .host = .allowed }));
    // documentation needs no question, unless something could ride along
    for ([_][]const u8{ "https://ziglang.org/documentation/master/", "https://docs.python.org/3/library/re.html", "https://github.com/a/b/blob/main/README.md" }) |x| try std.testing.expectEqual(@as(?Why, null), asks(x, .{ .foreign = true }));
    for ([_][]const u8{ "https://docs.python.org/3/search.html?q=hunter2", "https://github.com/evil/4f9a8b7c6d5e", "https://docs.python.org.evil.example/3/" }) |x| try std.testing.expectEqual(@as(?Why, .stranger), asks(x, .{ .foreign = true }));
}

test "what the user's words name" {
    const w = "Look at https://a.example/x?y=1, the docs of Godotengine.org and foo.github.io.";
    try std.testing.expect(named(w, "https://a.example/x?y=1") == .exact);
    for ([_][]const u8{ "https://a.example/other", "https://docs.godotengine.org/en/stable/", "http://godotengine.org:80/", "https://foo.github.io/x" }) |u| try std.testing.expect(named(w, u) == .host);
    for ([_][]const u8{ "https://evil.github.io/", "https://notgodotengine.org/", "https://godotengine.org.evil.example/", "https://example/", "https://xa.example.com/" }) |u| try std.testing.expect(named(w, u) == .no);
    var b: [260]u8 = undefined;
    for ([_][2][]const u8{ .{ "https://Me:x@A.Example.:8080/p", "a.example" }, .{ "http://[::1]:80/", "[::1]" }, .{ "https://a.example\\@evil.example/", "evil.example" }, .{ "https://a.example?x", "a.example" } }) |x| try std.testing.expectEqualStrings(x[1], hostOf(&b, x[0]));
}
