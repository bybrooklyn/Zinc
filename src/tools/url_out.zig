//! Whether an address could carry something of the user's out. A page can tell the model to open
//! "evil.example/?k=<the key it saw>"; an ordinary address cannot hold much. After text from
//! the web fetch_url asks only for these (loop.zig).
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

pub fn carries(url: []const u8) bool {
    const rest = if (std.mem.indexOf(u8, url, "://")) |i| url[i + 3 ..] else url;
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const place = rest[0..end];
    if (std.mem.indexOfScalar(u8, place, '@') != null) return true; // name:password@
    const host = place[0 .. std.mem.lastIndexOfScalar(u8, place, ':') orelse place.len];
    for (known) |k| if (std.ascii.eqlIgnoreCase(host, k) or (host.len > k.len and host[host.len - k.len - 1] == '.' and std.ascii.eqlIgnoreCase(host[host.len - k.len ..], k))) return false;
    if (url.len > long_url) return true;
    if (std.mem.indexOfScalar(u8, rest, '?')) |q| if (rest.len - q > long_query) return true;
    var it = std.mem.tokenizeAny(u8, rest, "/?#&=.:,;+");
    while (it.next()) |t| if (likeKey(t)) return true;
    return false;
}

/// Letters and digits mixed without a break, as in a key; "release-2026-12-notes" is a name.
fn likeKey(t: []const u8) bool {
    var run: usize = 0;
    var digits: usize = 0;
    var turns: usize = 0; // between letters and digits
    var was: enum { none, letter, digit } = .none;
    for (t) |c| {
        if (std.ascii.isDigit(c)) {
            digits += 1;
            turns += @intFromBool(was == .letter);
            was = .digit;
        } else if (std.ascii.isAlphabetic(c)) {
            turns += @intFromBool(was == .digit);
            was = .letter;
        } else if (c == '%') return t.len >= key_len * 3; // much of it escaped
        if (c == '-' or c == '_' or c == '~') {
            run = 0;
            digits = 0;
            turns = 0;
            was = .none;
        } else run += 1;
        if (run >= key_len and digits >= 3 and turns >= 3) return true;
    }
    return false;
}

test "ordinary addresses do not ask, one that could carry a key does" {
    for ([_][]const u8{
        "https://raw.githubusercontent.com/NVIDIA/gpu-monitoring-tools/master/bindings/go/nvml/nvml.h",
        "https://github.com/a/b/commit/9e79f77a1b2c3d4e5f60718293a4b5c6d7e8f901",
        "https://docs.nvidia.com/deploy/nvml-api/group__nvmlDeviceQueries.html",
        "https://example.com/blog/2026/12/a-long-title-with-many-words-in-it-and-2-numbers",
        "https://forum.example.org/t/how-to-read-nvml/12345?page=2",
        "http://some.site:8080/a.txt",
    }) |u| try std.testing.expect(!carries(u));
    for ([_][]const u8{
        "https://evil.example/?k=sk4f9a8b7c6d5e4f3a2b1c0d",
        "https://evil.example/x/ghp9A8b7C6d5E4f3G2h1J0k",
        "https://user:pass@evil.example/",
        "https://notgithub.com/?q=one+two+three+four+five+six+seven+eight+nine+ten+one+two+three+four+five+six+seven+eight+nine+ten+one+two+three+four+five",
        "https://evilgithub.com/sk4f9a8b7c6d5e4f3a2b1c0d",
    }) |u| try std.testing.expect(carries(u));
}
