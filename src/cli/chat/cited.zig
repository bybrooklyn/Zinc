//! "[32]" in a subagent's answer says nothing to who asked it, for the pages stand in the
//! subagent's own conversation: title and address of each go with the answer.
const std = @import("std");
const convo = @import("convo.zig");
const searches = @import("../providers/searches.zig");
const Page = searches.Page;
const Allocator = std.mem.Allocator;
const has = std.mem.indexOf;

pub fn under(a: Allocator, answer: []const u8, msgs: []const convo.Msg) ![]const u8 {
    var out: std.ArrayList(Page) = .empty;
    var known: ?[]const Page = null;
    var i: usize = 0;
    next: while (std.mem.indexOfScalarPos(u8, answer, i, '[')) |from| {
        i = from + 1;
        const end = std.mem.indexOfNonePos(u8, answer, i, "0123456789") orelse break;
        if (end == i or end - i > 6 or answer[end] != ']') continue;
        if (from > 0 and (std.ascii.isAlphanumeric(answer[from - 1]) or answer[from - 1] == '_')) continue; // row[3]
        const n = std.fmt.parseInt(usize, answer[i..end], 10) catch continue;
        for (out.items) |p| if (p.n == n) continue :next;
        if (known == null) known = try pages(a, msgs);
        for (known.?) |p| if (p.n == n) {
            if (has(u8, answer, p.u) == null and has(u8, answer, try searches.address(a, p.u)) == null) try out.append(a, p);
            continue :next;
        };
    }
    if (out.items.len == 0) return answer;
    const list = try searches.sources(a, out.items);
    return std.mem.concat(a, u8, &.{ answer, if (has(u8, answer, searches.head) != null) list[searches.head.len + 1 ..] else list });
}

/// All that its searches and the pages it opened gave: "[3] Title", and the address on the next line.
fn pages(a: Allocator, msgs: []const convo.Msg) ![]const Page {
    var l: std.ArrayList(Page) = .empty;
    for (msgs) |*m| {
        for (searches.read(a, m.searched)) |x| try l.appendSlice(a, x.s);
        if (m.role != .tool) continue;
        var it = std.mem.splitScalar(u8, m.content, '\n');
        while (it.next()) |s| {
            const e = has(u8, s, "] ") orelse continue;
            if (s[0] != '[') continue;
            const n = std.fmt.parseInt(usize, s[1..e], 10) catch continue;
            const u = std.mem.sliceTo(it.peek() orelse break, ' ');
            if (std.mem.startsWith(u8, u, "http://") or std.mem.startsWith(u8, u, "https://")) try l.append(a, .{ .n = n, .t = s[e + 2 ..], .u = u });
        }
    }
    return l.items;
}

test "a subagent's answer has the pages behind its numbers, each once, and none for a row of a table" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const msgs = [_]convo.Msg{
        .{ .role = .tool, .content = "Results for \"zig\" (today is 2026-12-25):\n\n[31] Zig's news\nhttps://ziglang.org/news/ \u{b7} ziglang.org\nA new release.\n\n[32] Download (all)\nhttps://ziglang.org/a_(b) \u{b7} ziglang.org" },
        .{ .role = .assistant, .content = "x", .searched = "[{\"q\":\"go\",\"s\":[{\"n\":33,\"t\":\"Go\",\"u\":\"https://go.dev/dl/\"}]}]" },
    };
    try std.testing.expectEqualStrings("0.17.1 is out [32][33], see row[31] and [32]. [99]\n\nSources:\n\n- [32] [Download (all)](https://ziglang.org/a_%28b%29)\n- [33] [Go](https://go.dev/dl/)", try under(a, "0.17.1 is out [32][33], see row[31] and [32]. [99]", &msgs));
    // what Claude cited itself is there already
    const own = "Go 1.27 [33]. News [31].\n\nSources:\n\n- [33] [Go](https://go.dev/dl/)";
    try std.testing.expectEqualStrings(own ++ "\n- [31] [Zig's news](https://ziglang.org/news/)", try under(a, own, &msgs));
    try std.testing.expectEqualStrings("Nothing [", try under(a, "Nothing [", &msgs));
}
