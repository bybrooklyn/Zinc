//! The addresses that stand in a page. Whoever wrote one there knew it already: to open it as it
//! stands tells nobody anything (hosts.zig). Compared whole, in one form for both sides.
const std = @import("std");
const reader = @import("reader.zig");
const web = @import("web.zig");
const url_out = @import("../permissions/url_out.zig");
const Allocator = std.mem.Allocator;

const per_page = 500; // more of them only give a page more to choose from
const per_page_images = 100;

/// The form two addresses are compared in: "&amp;" is "&", no fragment, no punctuation or slash
/// at the end, percent-encoding only where it is needed, the host in lower case, http as https.
/// Null: no address, or a very long one.
pub fn form(buf: []u8, url: []const u8) ?[]const u8 {
    var i = scheme(url) orelse return null;
    var n: usize = 0;
    var host = true;
    while (i < url.len) {
        if (n + 3 > buf.len) return null;
        var c = url[i];
        i += 1;
        if (c == '#') break;
        if (c == '/' or c == '?') host = false;
        if (c == '&') i += entity(url[i..]);
        var raw = c > ' ' and c < 0x7f;
        if (c == '%' and i + 2 <= url.len and std.ascii.isHex(url[i]) and std.ascii.isHex(url[i + 1])) {
            c = std.fmt.parseInt(u8, url[i..][0..2], 16) catch unreachable;
            i += 2;
            raw = std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~", c) != null;
        }
        if (raw) {
            buf[n] = if (host) std.ascii.toLower(c) else c;
            n += 1;
        } else {
            _ = std.fmt.bufPrint(buf[n..], "%{X:0>2}", .{c}) catch return null;
            n += 3;
        }
    }
    while (n > 0 and std.mem.indexOfScalar(u8, "/.,;:!?)]}*'\"", buf[n - 1]) != null) n -= 1;
    return if (n > 0) buf[0..n] else null;
}

fn scheme(url: []const u8) ?usize {
    for ([_][]const u8{ "https://", "http://" }) |s| if (std.ascii.startsWithIgnoreCase(url, s)) return s.len;
    return null;
}

/// How much of "amp;" follows an "&".
fn entity(s: []const u8) usize {
    for ([_][]const u8{ "amp;", "#38;", "#x26;" }) |e| if (std.ascii.startsWithIgnoreCase(s, e)) return e.len;
    return 0;
}

/// The addresses in a text, as they stand there.
pub const Finder = struct {
    t: []const u8,
    i: usize = 0,

    pub fn next(f: *Finder) ?[]const u8 {
        while (std.mem.indexOfPos(u8, f.t, f.i, "http")) |at| {
            const s = f.t[at..];
            const from = scheme(s) orelse {
                f.i = at + 4;
                continue;
            };
            var e = from;
            var open: usize = 0; // "(see https://a.example/x_(y))"
            while (e < s.len) : (e += 1) switch (s[e]) {
                0...' ', 0x7f...0xff, '<', '>', '"', '\'', '`', '|', '\\', '[', ']', '{', '}' => break,
                '(' => open += 1,
                ')' => if (open > 0) {
                    open -= 1;
                } else break,
                else => {},
            };
            f.i = at + e;
            const u = std.mem.trimEnd(u8, s[0..e], ".,;:!?*");
            if (u.len > from) return u;
        }
        return null;
    }
};

/// Whether `url` stands in `words`.
pub fn stands(words: []const u8, url: []const u8) bool {
    var b: [2][2048]u8 = undefined;
    const want = form(&b[0], url) orelse return false;
    var f: Finder = .{ .t = words };
    while (f.next()) |u| if (form(&b[1], u)) |x| if (std.mem.eql(u8, x, want)) return true;
    return false;
}

/// Those of one page. `asked`: the address it was got with. A page can print that ("nothing
/// found for ..."), so a host that was named in it, in a query say, is no link of the page.
pub const Page = struct {
    a: Allocator,
    asked: []const u8,
    host: []const u8,
    out: std.ArrayList([]const u8) = .empty,
    /// The page's image addresses (`<img>`/`<source>` src and srcset, markdown images in
    /// text), as written: what `show` may download, and what fetch_url shows the model.
    images: std.ArrayList([]const u8) = .empty,

    pub fn init(a: Allocator, url: []const u8) !Page {
        var b: [260]u8 = undefined;
        var all: std.ArrayList(u8) = .empty;
        const from = std.mem.indexOfAnyPos(u8, url, scheme(url) orelse 0, "/?#") orelse url.len;
        var s: []const u8 = try std.ascii.allocLowerString(a, url[from..]);
        for (0..4) |_| { // it can be encoded, and more than once
            try all.appendSlice(a, s);
            try all.append(a, '\n');
            s = std.Uri.percentDecodeInPlace(try a.dupe(u8, s));
            for (@constCast(s)) |*c| c.* = std.ascii.toLower(c.*);
        }
        return .{ .a = a, .asked = all.items, .host = try a.dupe(u8, url_out.hostOf(&b, url)) };
    }

    fn add(p: *Page, url: []const u8) !void {
        try p.addTo(&p.out, per_page, url);
    }

    fn addImage(p: *Page, url: []const u8) !void {
        try p.addTo(&p.images, per_page_images, url);
    }

    fn addTo(p: *Page, list: *std.ArrayList([]const u8), cap: usize, url: []const u8) !void {
        if (list.items.len >= cap or url.len > 1024) return;
        const from = scheme(url) orelse return;
        const place = url[from .. std.mem.indexOfAnyPos(u8, url, from, "/?#") orelse url.len];
        if (std.mem.indexOfAny(u8, place, "@\\") != null) return;
        var b: [260]u8 = undefined;
        const h = url_out.hostOf(&b, url);
        if (h.len == 0 or (!std.mem.eql(u8, h, p.host) and std.mem.indexOf(u8, p.asked, h) != null)) return;
        // as it is opened: without what no server is sent
        var s: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < url.len) {
            const c = url[i];
            i += 1;
            if (c == '#') break;
            if (c == '&') i += entity(url[i..]);
            try s.append(p.a, c);
        }
        try list.append(p.a, s.items);
    }

    pub fn text(p: *Page, t: []const u8) !void {
        var f: Finder = .{ .t = t };
        while (f.next()) |u| try p.add(u);
        // markdown pictures: ![alt](address "title")
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, t, i, "![")) |at| {
            const close = std.mem.indexOfPos(u8, t, at + 2, "](") orelse break;
            const inner = std.mem.trimStart(u8, t[close + 2 ..], " ");
            i = close + 2;
            const u = inner[0 .. std.mem.indexOfAny(u8, inner, ") \t\r\n\"") orelse inner.len];
            if (u.len == 0 or u[0] == '<' or scheme(u) == null) continue; // text has no page to resolve against
            try p.addImage(u);
        }
    }

    /// The links the reader leaves out. `at`: where the page was in the end.
    pub fn html(p: *Page, t: []const u8, at: []const u8) !void {
        const uri = std.Uri.parse(at) catch return;
        var i: usize = 0;
        while (p.out.items.len < per_page) {
            i = (std.ascii.findIgnoreCasePos(t, i, "href") orelse return) + 4;
            var s = std.mem.trimStart(u8, t[i..], " \t\r\n");
            if (s.len == 0 or s[0] != '=') continue;
            s = std.mem.trimStart(u8, s[1..], " \t\r\n");
            if (s.len == 0) return;
            const quoted = s[0] == '"' or s[0] == '\'';
            const v = if (quoted) s[1 .. std.mem.indexOfScalarPos(u8, s, 1, s[0]) orelse continue] else s[0 .. std.mem.indexOfAny(u8, s, " \t\r\n>") orelse s.len];
            if (v.len == 0 or v.len > 1024 or v[0] == '#') continue;
            const u = std.mem.trim(u8, try reader.decode(p.a, v), " \t\r\n");
            const head = u[0 .. std.mem.indexOfAny(u8, u, "/?#") orelse u.len];
            if (scheme(u) == null and std.mem.indexOfScalar(u8, head, ':') != null) continue; // mailto:
            try p.add(web.join(p.a, at, uri, u) catch continue);
        }
    }

    /// The pictures the reader leaves out: `<img>` and `<source>` src (a srcset's first
    /// address too), resolved against where the page was in the end.
    pub fn htmlImages(p: *Page, t: []const u8, at: []const u8) !void {
        const uri = std.Uri.parse(at) catch return;
        for ([_][]const u8{ "src", "srcset" }) |attr| {
            var i: usize = 0;
            while (p.images.items.len < per_page_images) {
                const found = std.ascii.findIgnoreCasePos(t, i, attr) orelse break;
                i = found + attr.len;
                // an attribute name stands after a blank: not in data-src, a word, or a URL
                if (found == 0 or !std.ascii.isWhitespace(t[found - 1])) continue;
                // and on an <img> or <source>: a script's src is no picture
                const lt = std.mem.lastIndexOfScalar(u8, t[0..found], '<') orelse continue;
                const tag_src = t[lt + 1 .. found];
                const tag = tag_src[0 .. std.mem.indexOfAny(u8, tag_src, " \t\r\n/>") orelse tag_src.len];
                if (!std.ascii.eqlIgnoreCase(tag, "img") and !std.ascii.eqlIgnoreCase(tag, "source")) continue;
                var s = std.mem.trimStart(u8, t[i..], " \t\r\n");
                if (s.len == 0 or s[0] != '=') continue;
                s = std.mem.trimStart(u8, s[1..], " \t\r\n");
                if (s.len == 0) break;
                const quoted = s[0] == '"' or s[0] == '\'';
                var v = if (quoted) s[1 .. std.mem.indexOfScalarPos(u8, s, 1, s[0]) orelse continue] else s[0 .. std.mem.indexOfAny(u8, s, " \t\r\n>") orelse s.len];
                if (std.mem.eql(u8, attr, "srcset")) {
                    v = std.mem.trim(u8, v[0 .. std.mem.indexOfAny(u8, v, ", \t") orelse v.len], " \t");
                }
                if (v.len == 0 or v.len > 1024 or v[0] == '#') continue;
                const u = std.mem.trim(u8, try reader.decode(p.a, v), " \t\r\n");
                const head = u[0 .. std.mem.indexOfAny(u8, u, "/?#") orelse u.len];
                if (scheme(u) == null and std.mem.indexOfScalar(u8, head, ':') != null) continue; // data:, javascript:
                try p.addImage(web.join(p.a, at, uri, u) catch continue);
            }
        }
    }
};

test "links: one form for the same address, and no other for one with more in it" {
    const t = std.testing;
    var b: [2][256]u8 = undefined;
    const x = "https://a.example/x_(y)/?p=1&q=%C3%A4~";
    for ([_][]const u8{ "http://A.Example/x_(y)/?p=1&amp;q=%c3%a4%7E", "https://a.example/%78_(y)/?p=1&#38;q=\xc3\xa4~#part", "https://a.example/x_(y)/?p=1&q=%C3%A4~/).", "HTTPS://a.example/x_(y)/?p=1&q=%C3%A4~," }) |u| try t.expectEqualStrings(form(&b[0], x).?, form(&b[1], u).?);
    for ([_][]const u8{ x ++ "z", "https://a.example/x_(y)/?p=1&q=%C3%A4~&k=1", "https://a.example/x_(y)/?p=1&q=", "https://a.example/X_(y)/?p=1&q=%C3%A4~", "https://a.example/x_(y)%2F?p=1&q=%C3%A4~", "https://a.example.b/x_(y)/?p=1&q=%C3%A4~" }) |u| try t.expect(!std.mem.eql(u8, form(&b[0], x).?, form(&b[1], u).?));
    try t.expect(form(&b[0], "ftp://a.example/") == null and form(&b[0], "https://") == null and form(b[0][0..9], "https://a.example/") == null);
    try t.expect(stands("see (https://a.example/k/4f9a/), or not", "https://a.example/k/4f9a") and !stands("see https://a.example/k/4f9a", "https://a.example/k/4f"));
}

test "links: those of a page, and not what it prints of the request" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    var p: Page = try .init(ar.allocator(), "https://docs.example/search?q=https%253A%252F%252F%65vil.example%2Fhunter2");
    try p.text("https://here.example/up [one](https://b.example/a_(b))[two](https://c.example/?x=1&amp;y=2). \"https://d.example\", https://evil.example/hunter2 https://me:pw@e.example/ http");
    try p.html("<a href=\"/rel?a=1&amp;b=2#top\">x</a><A HREF='../up'>y</A> <a href=mailto:x@y.example><a href=\"#here\"><a href=https://f.example/z>z</a><a href=\"//evil.example/hunter2\"><a href=\"javascript:x()\">", "https://docs.example/a/b/c");
    const want = [_][]const u8{ "https://here.example/up", "https://b.example/a_(b)", "https://c.example/?x=1&y=2", "https://d.example", "https://docs.example/rel?a=1&b=2", "https://docs.example/a/up", "https://f.example/z" };
    try t.expectEqual(want.len, p.out.items.len);
    for (want, p.out.items) |w, g| try t.expectEqualStrings(w, g);
}

test "links: a page's pictures, by src, srcset and markdown; data: and fakes left out" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    var p: Page = try .init(ar.allocator(), "https://docs.example/a/page");
    try p.htmlImages("<img src=\"/img/one.png?a=1&amp;b=2\"> <IMG SRC='two.jpg'> <img data-src=\"skip.png\" srcset=\"three.webp 2x, four.webp 3x\"> <source src=pic.gif> <script src=\"app.js\"></script> <img src=\"data:image/png;base64,AAAA\"> <a href=\"hrefpic.png\">x</a>", "https://docs.example/a/page");
    try p.text("words ![alt](https://cdn.example/md.png \"a title\") and ![x](rel.webp) and [link](https://cdn.example/not-an-image)");
    const want = [_][]const u8{ "https://docs.example/img/one.png?a=1&b=2", "https://docs.example/a/two.jpg", "https://docs.example/a/pic.gif", "https://docs.example/a/three.webp", "https://cdn.example/md.png" };
    // src pass first, then srcset: order in the list follows the passes
    try t.expectEqual(@as(usize, 5), p.images.items.len);
    for (want) |w| {
        var hit = false;
        for (p.images.items) |g| hit = hit or std.mem.eql(u8, w, g);
        if (!hit) std.debug.print("missing image {s} in {any}\n", .{ w, p.images.items });
        try t.expect(hit);
    }
    for (p.images.items) |g| try t.expect(std.mem.indexOf(u8, g, "skip.png") == null and std.mem.indexOf(u8, g, "data:") == null and std.mem.indexOf(u8, g, "app.js") == null and std.mem.indexOf(u8, g, "not-an-image") == null);
}
