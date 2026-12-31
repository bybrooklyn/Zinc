//! What was said in this chat, as it was written, and what is known of it: for the row at the mouse
//! (at_mouse.zig). The screen has an answer only as it is drawn, without its Markdown.
const std = @import("std");
const text = @import("../screen/text.zig");
const Allocator = std.mem.Allocator;

pub const Text = struct {
    text: []const u8,
    as: []const u8 = "", // how it stands on the screen where that is something else: a long paste is a mark there
    mine: bool = false, // the user's
    when: i64 = 0, // ms since 1970; 0: from an earlier chat, which does not say
    name: []const u8 = "", // who answered
    ms: i64 = 0,
    tokens: usize = 0,
    rate: f64 = 0, // of them a second
    cost: []const u8 = "",

    /// "Qwen4   1m 26s   412 tokens   41 tok/s"; "sent today 14:02   12 words". Only what is known.
    pub fn facts(x: *const Text, buf: []u8, now: i64) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        put(x, &w, now) catch {};
        return w.buffered();
    }

    fn put(x: *const Text, w: *std.Io.Writer, now: i64) !void {
        const sep = struct {
            fn f(o: *std.Io.Writer) !void {
                if (o.end > 0) try o.writeAll(text.sep);
            }
        }.f;
        var b: [24]u8 = undefined;
        if (x.mine and x.when > 0) try w.print("sent {s}", .{day(&b, x.when, now)});
        if (x.name.len > 0) try w.print("{f}", .{text.safe(x.name)});
        if (x.ms > 0) {
            try sep(w);
            try w.writeAll(@import("../who_answers/remote_info.zig").took(&b, x.ms));
        }
        try sep(w);
        if (x.tokens > 0) try w.print("{d} token{s}", .{ x.tokens, if (x.tokens == 1) "" else "s" }) else {
            var n: usize = 0;
            var it = std.mem.tokenizeAny(u8, x.text, " \r\n\t");
            while (it.next()) |_| n += 1;
            try w.print("{d} word{s}", .{ n, if (n == 1) "" else "s" });
        }
        if (x.rate >= 0.5) try w.print(text.sep ++ "{d:.0} tok/s", .{x.rate});
        if (x.cost.len > 0) try w.print(text.sep ++ "{s}", .{x.cost});
    }
};

/// "today 14:02", "yesterday 9:12", "Monday", "3 Dec"
pub fn day(b: *[24]u8, ms: i64, now: i64) []const u8 {
    var fba: std.heap.FixedBufferAllocator = .init(b);
    return @import("start.zig").onDay(fba.allocator(), ms, now) catch "";
}

pub const Texts = struct {
    l: std.ArrayList(Text) = .empty,
    bytes: usize = 0,

    const most = 512 << 10; // of them all; the oldest go

    pub fn deinit(t: *Texts, gpa: Allocator) void {
        while (t.l.items.len > 0) t.drop(gpa);
        t.l.deinit(gpa);
    }

    fn drop(t: *Texts, gpa: Allocator) void {
        const x = t.l.orderedRemove(0);
        t.bytes -= x.text.len;
        for ([_][]const u8{ x.text, x.as, x.name, x.cost }) |s| gpa.free(s);
    }

    /// Takes a copy of `x`. (Without memory it is not there, and the screen's own text has to do.)
    pub fn add(t: *Texts, gpa: Allocator, x: Text) void {
        if (std.mem.trim(u8, x.text, " \r\n\t").len == 0 or x.text.len > most / 2) return;
        var y = x;
        y.text = gpa.dupe(u8, std.mem.trim(u8, x.text, "\r\n")) catch return;
        y.as = if (std.mem.eql(u8, x.as, x.text)) "" else gpa.dupe(u8, x.as) catch "";
        y.name = gpa.dupe(u8, x.name) catch "";
        y.cost = gpa.dupe(u8, x.cost) catch "";
        t.l.append(gpa, y) catch {
            for ([_][]const u8{ y.text, y.as, y.name, y.cost }) |s| gpa.free(s);
            return;
        };
        t.bytes += y.text.len;
        while (t.bytes > most) t.drop(gpa);
    }

    /// The one that stands on the screen as `shown`; `later`: so many that look the same stand under it.
    pub fn find(t: *const Texts, shown: []const u8, mine: bool, later: usize) ?*const Text {
        var left = later;
        var i = t.l.items.len;
        while (i > 0) {
            i -= 1;
            const x = &t.l.items[i];
            if (x.mine != mine or !same(shown, if (x.as.len > 0) x.as else x.text)) continue;
            if (left == 0) return x;
            left -= 1;
        }
        return null;
    }
};

/// Whether `shown` can be `written` as it is drawn: the letters and digits tell, for Markdown's marks,
/// the lines of a table and how it is wrapped are not the same in both. The first ones are enough.
pub fn same(shown: []const u8, written: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    for (0..60) |n| {
        const a = next(shown, &i, false);
        const b = next(written, &j, true);
        if (a == null and b == null) return n > 0;
        if (a == null or b == null or a.? != b.?) return false;
    }
    return true;
}

fn next(s: []const u8, i: *usize, md: bool) ?u8 {
    while (i.* < s.len) {
        const c = s[i.*];
        if (md and c == '`' and std.mem.startsWith(u8, s[i.*..], "```")) { // the name of the language is not shown
            i.* = std.mem.indexOfScalarPos(u8, s, i.*, '\n') orelse s.len;
            continue;
        }
        if (c == 0xe2) { // dots, lines, arrows, quotes
            i.* += 3;
            continue;
        }
        i.* += 1;
        if (std.ascii.isAlphanumeric(c) or c >= 0x80) return c;
    }
    return null;
}

test "an answer on the screen is found as it was written, the right one of two that look the same" {
    const gpa = std.testing.allocator;
    var t: Texts = .{};
    defer t.deinit(gpa);
    t.add(gpa, .{ .text = "Done.", .tokens = 1 });
    t.add(gpa, .{ .text = "Done.", .mine = true });
    t.add(gpa, .{ .text = "## How\n\nIt is **late**:\n\n```python\ndef a():\n```\n\n| a | b |\n|---|---|\n| 1 | 2 |\n", .name = "Qwen4", .ms = 86_000, .tokens = 412, .rate = 41.2 });
    t.add(gpa, .{ .text = "Done.", .tokens = 3 });
    t.add(gpa, .{ .text = "Größe: 夜 «x»", .tokens = 9 });
    try std.testing.expectEqual(@as(usize, 3), t.find("● Done.", false, 0).?.tokens);
    try std.testing.expectEqual(@as(usize, 1), t.find("● Done.", false, 1).?.tokens);
    try std.testing.expect(t.find("Done.", false, 2) == null and t.find("Done. And more", false, 0) == null and t.find("", false, 0) == null and t.find("●", false, 0) == null);
    try std.testing.expect(t.find("Done.", true, 0).?.mine);
    try std.testing.expectEqual(@as(usize, 9), t.find("Größe: 夜 «x»", false, 0).?.tokens);
    t.add(gpa, .{ .text = "why?\n1\n2\n3", .as = "why? [3 lines]", .mine = true });
    try std.testing.expectEqualStrings("why?\n1\n2\n3", t.find("why? [3 lines]", true, 0).?.text);
    var b: [120]u8 = undefined;
    const x = t.find("How\n\nIt is late:\n\n  def a():\n\n a   b\n───────\n 1   2", false, 0).?;
    try std.testing.expectEqualStrings("Qwen4   1m 26s   412 tokens   41 tok/s", x.facts(&b, 0));
    try std.testing.expectEqualStrings("1 word", t.find("Done.", true, 0).?.facts(&b, 0));
    // it does not grow without an end
    const long = try gpa.alloc(u8, 100 << 10);
    defer gpa.free(long);
    @memset(long, 'x');
    for (0..20) |_| t.add(gpa, .{ .text = long });
    try std.testing.expect(t.bytes <= Texts.most and t.find("Done.", false, 0) == null);
}
