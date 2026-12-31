//! The web pages that got a number in a chat ("[32]", web_here.zig, or the server's own tools), and a
//! text with links in the place of such numbers: a subagent's report is read by somebody who never saw
//! its list, and a number out of it leads nowhere.
const std = @import("std");
const text_mod = @import("../screen/text.zig");
const Allocator = std.mem.Allocator;

pub const Page = struct { title: []const u8, url: []const u8 };

pub const Pages = struct {
    gpa: Allocator,
    ar: ?std.heap.ArenaAllocator = null,
    all: std.AutoHashMapUnmanaged(usize, Page) = .empty,
    read: std.ArrayList(Page) = .empty, // those that were opened, not only found

    pub fn deinit(p: *Pages) void {
        if (p.ar) |*x| x.deinit();
        p.* = .{ .gpa = p.gpa };
    }

    /// (The first one that has a number keeps it: they are given out once.)
    pub fn put(p: *Pages, n: usize, title: []const u8, url: []const u8) !void {
        if (p.ar == null) p.ar = .init(p.gpa);
        const a = p.ar.?.allocator();
        const g = try p.all.getOrPut(a, n);
        if (g.found_existing) return;
        g.value_ptr.* = .{ .title = "", .url = "" };
        g.value_ptr.* = .{ .title = try a.dupe(u8, title), .url = try a.dupe(u8, url) };
    }

    pub fn opened(p: *Pages, title: []const u8, url: []const u8) !void {
        for (p.read.items) |x| if (std.mem.eql(u8, x.url, url)) return;
        if (p.ar == null) p.ar = .init(p.gpa);
        const a = p.ar.?.allocator();
        try p.read.append(a, .{ .title = try a.dupe(u8, title), .url = try a.dupe(u8, url) });
    }

    /// Links to those that were opened and do not stand in `s`; "": it has them all.
    pub fn missing(p: *const Pages, a: Allocator, s: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var n: usize = 0;
        for (p.read.items) |x| {
            if (n == 8 or std.mem.indexOf(u8, s, std.mem.trimEnd(u8, x.url, "/")) != null) continue;
            try out.print(a, "{s}[{s}]({s})", .{ if (n > 0) ", " else "", if (x.title.len > 0) try plain(a, x.title) else host(x.url), x.url });
            n += 1;
        }
        return out.items;
    }

    pub fn get(p: *const Pages, n: usize) ?Page {
        const x = p.all.get(n) orelse return null;
        return if (x.url.len > 0) x else null;
    }
};

/// `s` with each number of `from` as a link: the first time by the page's title, then by its host.
pub fn linked(a: Allocator, s: []const u8, from: []const *const Pages) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var had: std.AutoHashMapUnmanaged(usize, void) = .empty;
    var i: usize = 0;
    var code = false; // in `these`
    var fence = false; // between ``` and ```
    while (i < s.len) {
        const start = i == 0 or s[i - 1] == '\n';
        if (start) {
            code = false;
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, s[i..@min(s.len, i + 8)], " "), "```")) fence = !fence;
        }
        if (s[i] == '`') code = !code;
        if (s[i] != '[' or code or fence or (i > 0 and (std.ascii.isAlphanumeric(s[i - 1]) or s[i - 1] == '_'))) {
            try out.append(a, s[i]);
            i += 1;
            continue;
        }
        const m = try mark(a, s[i..], from) orelse {
            try out.append(a, '[');
            i += 1;
            continue;
        };
        const end = i + m.len;
        const row = s[end .. std.mem.indexOfScalarPos(u8, s, end, '\n') orelse s.len];
        i = end;
        // a list at the end has the address already: "[1] https://...", "- [1] [Title](https://...)"
        const item = std.mem.endsWith(u8, s[0 .. end - m.len], "\n- ");
        if ((start or item) and m.pages.len == 1 and std.mem.indexOf(u8, row, "://") != null) {
            if (item) i += @intFromBool(row[0] == ' ') else try out.appendSlice(a, "-");
            continue;
        }
        try out.append(a, '(');
        for (m.pages, 0..) |n, k| {
            const p = find(from, n).?;
            if (k > 0) try out.appendSlice(a, ", ");
            const again = (try had.getOrPut(a, n)).found_existing;
            try out.print(a, "[{s}]({s})", .{ if (again or p.title.len == 0) host(p.url) else try plain(a, p.title), p.url });
        }
        try out.print(a, "{s})", .{m.more});
    }
    return out.items;
}

fn find(from: []const *const Pages, n: usize) ?Page {
    for (from) |p| if (p.get(n)) |x| return x;
    return null;
}

const Mark = struct { len: usize, pages: []const usize, more: []const u8 };

/// "[3]", "[3, 4]", "[3, section 2]" at the start of `s`; null: it is something else.
fn mark(a: Allocator, s: []const u8, from: []const *const Pages) !?Mark {
    const end = std.mem.indexOfAnyPos(u8, s, 1, "[]\n") orelse return null;
    if (s[end] != ']' or end > 80 or (end + 1 < s.len and s[end + 1] == '(')) return null;
    var ns: std.ArrayList(usize) = .empty;
    var it = std.mem.splitScalar(u8, s[1..end], ',');
    var at: usize = 1;
    var more: []const u8 = "";
    while (it.next()) |part| {
        const n = std.fmt.parseInt(usize, std.mem.trim(u8, part, " "), 10) catch {
            if (ns.items.len == 0) return null;
            more = s[at - 1 .. end]; // (with its comma)
            break;
        };
        if (find(from, n) == null) return null;
        try ns.append(a, n);
        at += part.len + 1;
    }
    return .{ .len = end + 1, .pages = ns.items, .more = more };
}

fn host(url: []const u8) []const u8 {
    const from = if (std.mem.indexOf(u8, url, "://")) |i| i + 3 else 0;
    const h = std.mem.sliceTo(url[from..], '/');
    return if (std.mem.startsWith(u8, h, "www.")) h[4..] else h;
}

/// A title that can stand in a link's brackets.
fn plain(a: Allocator, t: []const u8) ![]const u8 {
    const s = try a.dupe(u8, text_mod.completePrefix(t[0..@min(t.len, 80)]));
    for (s) |*b| switch (b.*) {
        '[', ']', '\n', '\r', '\t' => b.* = ' ',
        else => {},
    };
    return std.mem.trim(u8, s, " ");
}

test "pages: a number is the page it stands for, by title and then by host" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var one: Pages = .{ .gpa = t.allocator };
    defer one.deinit();
    var two: Pages = .{ .gpa = t.allocator };
    defer two.deinit();
    try one.put(3, "App Review [Guidelines]", "https://developer.apple.com/review/");
    try one.put(3, "Another page", "https://evil.example/"); // a number is given out once
    try two.put(32, "FlipaClip", "https://www.apps.apple.com/x");
    for ([_][2][]const u8{
        .{ "It must use it [3].", "It must use it ([App Review  Guidelines](https://developer.apple.com/review/))." },
        .{ "a [32] b [32]", "a ([FlipaClip](https://www.apps.apple.com/x)) b ([apps.apple.com](https://www.apps.apple.com/x))" },
        .{ "both [3][32], or [3, 32]", "both ([App Review  Guidelines](https://developer.apple.com/review/))([FlipaClip](https://www.apps.apple.com/x)), or ([developer.apple.com](https://developer.apple.com/review/), [apps.apple.com](https://www.apps.apple.com/x))" },
        .{ "so [3, \u{a7}44 of it]", "so ([App Review  Guidelines](https://developer.apple.com/review/), \u{a7}44 of it)" },
        .{ "Sources:\n[3] https://developer.apple.com/review/", "Sources:\n- https://developer.apple.com/review/" },
        .{ "Sources:\n\n- [32] [FlipaClip](https://www.apps.apple.com/x)", "Sources:\n\n- [FlipaClip](https://www.apps.apple.com/x)" },
        // what is no number of theirs
        .{ "l[3] `x [3]` [4] [3](https://a.b) [ ] [x]", "l[3] `x [3]` [4] [3](https://a.b) [ ] [x]" },
        .{ "```\nx = [3]\n```\nand [32]", "```\nx = [3]\n```\nand ([FlipaClip](https://www.apps.apple.com/x))" },
    }) |x| try t.expectEqualStrings(x[1], try linked(a, x[0], &.{ &one, &two }));
}

test "pages: those that were opened and are not named in a report are told with it" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var p: Pages = .{ .gpa = t.allocator };
    defer p.deinit();
    try t.expectEqualStrings("", try p.missing(a, "x"));
    for ([_][2][]const u8{ .{ "One", "https://a.example/1/" }, .{ "", "https://www.b.example/2" }, .{ "One", "https://a.example/1/" } }) |x| try p.opened(x[0], x[1]);
    try t.expectEqualStrings("[One](https://a.example/1/), [b.example](https://www.b.example/2)", try p.missing(a, "nothing of them"));
    try t.expectEqualStrings("[b.example](https://www.b.example/2)", try p.missing(a, "as (https://a.example/1) says"));
}
