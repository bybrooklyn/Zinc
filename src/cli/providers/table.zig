//! Who can be asked besides Zinc's own server. The table is list.zon: a provider is a line of
//! data there, and only what differs from the usual stands in it.
const std = @import("std");

/// How it is spoken to: OpenAI's chat completions, Anthropic's Messages, OpenAI's Responses.
pub const Format = enum { chat, messages, responses };
/// key: one is pasted. openrouter: in the browser, or one is pasted. chatgpt: in the browser.
/// local: a program on this computer, no key. address: the user types where it is.
/// ssh: Zinc's own server on another computer of the user's (over_ssh/).
pub const SignIn = enum { key, openrouter, chatgpt, local, address, ssh };

pub const Entry = struct {
    id: []const u8,
    name: []const u8,
    note: []const u8 = "",
    url: []const u8, // what /models and the rest go behind
    format: Format = .chat,
    sign_in: SignIn = .key,
    keys: []const u8 = "", // the page a key comes from
    env: []const u8 = "", // where programs look for the key by habit
    credit: []const u8 = "", // the page to pay or see what is left
    check: []const u8 = "/models", // refuses a wrong key
    dev: []const u8 = "", // its id in models.dev, when that is another
    think: enum { effort, openrouter } = .effort, // how much it thinks: reasoning_effort, or reasoning{}
    echo: bool = false, // each reply goes back with its thinking, or it is refused
    beats: bool = false, // its streams are never silent for long, also while the model thinks: silence means that the line is dead
    holds: u16 = 0, // minutes its cache keeps a chat after the last use, by its own documents (0: they do not say)
    longer: bool = false, // that is the least: it may keep it longer
    plan: bool = false, // a plan, not credit: no prices, and OpenAI's rules for it
    mixed: bool = false, // each of its models says which format it wants (model.Model.speaks)

    pub fn devId(e: *const Entry) []const u8 {
        return if (e.dev.len > 0) e.dev else e.id;
    }
};

pub const all: []const Entry = @import("list.zon");

pub fn find(id: []const u8) ?*const Entry {
    for (all) |*e| if (std.mem.eql(u8, e.id, id)) return e;
    return null;
}

/// The entry as a model of a `mixed` provider is spoken to: Messages has an address of its own.
pub fn speaking(a: std.mem.Allocator, e: Entry, f: ?Format) !Entry {
    var out = e;
    if (!e.mixed) return out;
    out.format = f orelse return out;
    if (out.format == .messages) out.url = try std.mem.replaceOwned(u8, a, e.url, "/openai/", "/anthropic/");
    return out;
}

/// OpenCode asks other programs for their own name and one id for each conversation.
pub fn opencode(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "https://opencode.ai/");
}

test "a model of a mixed provider is spoken to in its own format" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const go = find("opencode-go").?.*;
    const m = try speaking(ar.allocator(), go, .messages);
    try std.testing.expectEqualStrings("https://opencode.ai/inference/go/anthropic/v1", m.url);
    try std.testing.expectEqualStrings(go.url, (try speaking(ar.allocator(), go, .responses)).url);
    try std.testing.expectEqual(Format.chat, (try speaking(ar.allocator(), find("opencode").?.*, .messages)).format);
    try std.testing.expect(opencode(go.url) and !opencode("https://opencode.ai.example/v1") and !opencode(find("openai").?.url));
}

/// The host in an address, for people and for errors.
pub fn host(url: []const u8) []const u8 {
    const s = if (std.mem.indexOf(u8, url, "://")) |i| url[i + 3 ..] else url;
    const h = s[0 .. std.mem.indexOfAny(u8, s, "/?#") orelse s.len];
    return if (std.mem.lastIndexOfScalar(u8, h, '@')) |i| h[i + 1 ..] else h;
}

/// This computer: nothing leaves it.
pub fn here(url: []const u8) bool {
    var h = host(url);
    if (h.len > 0 and h[0] == '[') return std.mem.startsWith(u8, h, "[::1]");
    if (std.mem.indexOfScalar(u8, h, ':')) |i| h = h[0..i];
    if (std.ascii.eqlIgnoreCase(h, "localhost")) return true;
    var it = std.mem.splitScalar(u8, h, '.');
    var n: usize = 0;
    while (it.next()) |x| : (n += 1) {
        const v = std.fmt.parseInt(u8, x, 10) catch return false;
        if (n == 0 and v != 127) return false;
    }
    return n == 4;
}

/// An address as people type it -> as it is used: with http:// (https:// for a name with a dot
/// and no port), without the end of a longer path that belongs to one request. Null: it is none.
pub fn address(a: std.mem.Allocator, typed: []const u8) !?[]const u8 {
    var s = std.mem.trim(u8, typed, " \t\r\n\"'");
    if (s.len == 0 or std.mem.indexOfAny(u8, s, " \t\r\n") != null) return null;
    for (s) |c| if (c < 0x21 or c > 0x7e) return null;
    if (std.mem.indexOf(u8, s, "://") == null) {
        const h = host(s);
        const far = std.mem.indexOfScalar(u8, h, '.') != null and std.mem.indexOfScalar(u8, h, ':') == null and !here(s);
        s = try std.mem.concat(a, u8, &.{ if (far) "https://" else "http://", s });
    }
    if (!std.mem.startsWith(u8, s, "http://") and !std.mem.startsWith(u8, s, "https://")) return null;
    if (std.mem.indexOfAny(u8, s, "?#")) |i| s = s[0..i];
    s = std.mem.trimEnd(u8, s, "/");
    for ([_][]const u8{ "/chat/completions", "/messages", "/responses", "/models" }) |x| if (std.mem.endsWith(u8, s, x)) {
        s = s[0 .. s.len - x.len];
    };
    const u = std.Uri.parse(s) catch return null;
    if (u.host == null or host(s).len == 0 or u.user != null or u.password != null) return null;
    return s;
}

test "the table: every line is whole, ids are their own, addresses are https" {
    for (all, 0..) |*e, i| {
        try std.testing.expect(e.id.len > 0 and e.name.len > 0);
        for (all[0..i]) |x| try std.testing.expect(!std.mem.eql(u8, x.id, e.id));
        switch (e.sign_in) {
            .local => try std.testing.expect(here(e.url)),
            .address, .ssh => try std.testing.expectEqualStrings("", e.url),
            else => try std.testing.expect(std.mem.startsWith(u8, e.url, "https://") and !here(e.url) and e.url[e.url.len - 1] != '/'),
        }
        if (e.sign_in == .key) try std.testing.expect(std.mem.startsWith(u8, e.keys, "https://") and e.env.len > 0);
    }
    try std.testing.expectEqualStrings("OpenRouter", all[0].name); // these stand first and last
    try std.testing.expect(all[1].plan and all[all.len - 1].sign_in == .address);
}

test "an address as it is typed" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][2][]const u8{
        .{ "localhost:11434", "http://localhost:11434" },
        .{ " http://127.0.0.1:1234/v1/ ", "http://127.0.0.1:1234/v1" },
        .{ "https://x.example/v1/chat/completions", "https://x.example/v1" },
        .{ "api.example.org/v1", "https://api.example.org/v1" },
        .{ "box:8000", "http://box:8000" },
    }) |x| try std.testing.expectEqualStrings(x[1], (try address(a, x[0])).?);
    for ([_][]const u8{ "", "ftp://x", "two words", "http://", "http://me:pw@x.example/v1", "h\u{e9}" }) |x| try std.testing.expect(try address(a, x) == null);
    try std.testing.expect(here("http://127.0.0.1:1/v1") and here("http://localhost/v1") and here("http://[::1]:9"));
    for ([_][]const u8{ "https://127.0.0.1.evil.example", "http://192.168.1.4:8000", "https://localhost.example", "http://1.27.0.0" }) |x| try std.testing.expect(!here(x));
}
