//! How something seen is written for the model, for any screen (a web page, a window): a line of its own
//! for what can be used, `[5] button "Add" (disabled)`, its number the handle that stays with it; what
//! changed since the last look as + and - lines; and a long list cut with where to go on.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const most_name = 100;

pub fn item(a: Allocator, n: u64, role: []const u8, name: []const u8, state: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "[{d}] {s}{s}{f}{s}{s}{s}", .{
        n,
        role,
        if (name.len > 0) " " else "",
        Quoted{ .s = name },
        if (state.len > 0) " (" else "",
        state,
        if (state.len > 0) ")" else "",
    });
}

const Quoted = struct {
    s: []const u8,
    pub fn format(q: Quoted, w: *std.Io.Writer) !void {
        if (q.s.len == 0) return;
        try w.writeByte('"');
        for (cut(q.s, most_name)) |c| try w.writeByte(if (c < 0x20) ' ' else if (c == '"') '\'' else c);
        if (q.s.len > most_name) try w.writeAll("…");
        try w.writeByte('"');
    }
};

/// At most `max` bytes, no character cut in two.
pub fn cut(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and s[n] & 0xc0 == 0x80) n -= 1;
    return s[0..n];
}

/// The handle that the model means by `5`, `[5]`, `e5` or `@e5`; null: it is a text.
pub fn handle(s: []const u8) ?u64 {
    var t = std.mem.trim(u8, s, " \t[]");
    if (std.mem.startsWith(u8, t, "@")) t = t[1..];
    if (std.mem.startsWith(u8, t, "e")) t = t[1..];
    if (t.len == 0 or t.len > 9) return null;
    for (t) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u64, t, 10) catch null;
}

/// The lines from `from` (1 is the first), as many as fit into `max` bytes, and how to get the rest.
pub fn part(a: Allocator, lines: []const []const u8, from: usize, max: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i = @min(@max(from, 1) - 1, lines.len);
    while (i < lines.len and (out.items.len == 0 or out.items.len + lines[i].len < max)) : (i += 1) {
        try out.appendSlice(a, lines[i]);
        try out.append(a, '\n');
    }
    if (i < lines.len) try out.print(a, "[{d} more lines: from {d}]\n", .{ lines.len - i, i + 1 });
    return out.items;
}

pub const Change = struct { text: []const u8, same: bool };

const most_diffed = 1500;
const most_changes = 60;

/// + and - lines from `old` to `new`; null: so much is another that the whole list says it better.
pub fn changes(a: Allocator, old: []const []const u8, new: []const []const u8) !?Change {
    var head: usize = 0;
    while (head < old.len and head < new.len and std.mem.eql(u8, old[head], new[head])) head += 1;
    var tail: usize = 0;
    while (tail < old.len - head and tail < new.len - head and std.mem.eql(u8, old[old.len - 1 - tail], new[new.len - 1 - tail])) tail += 1;
    const o = old[head .. old.len - tail];
    const n = new[head .. new.len - tail];
    if (o.len == 0 and n.len == 0) return .{ .text = "", .same = true };
    if (o.len > most_diffed or n.len > most_diffed) return null;
    // the longest run of lines that both have, in order
    const w = n.len + 1;
    const len = try a.alloc(u16, (o.len + 1) * w);
    @memset(len, 0);
    var i = o.len;
    while (i > 0) {
        i -= 1;
        var j = n.len;
        while (j > 0) {
            j -= 1;
            len[i * w + j] = if (std.mem.eql(u8, o[i], n[j])) len[(i + 1) * w + j + 1] + 1 else @max(len[(i + 1) * w + j], len[i * w + j + 1]);
        }
    }
    var out: std.ArrayList(u8) = .empty;
    var x: usize = 0;
    var y: usize = 0;
    var count: usize = 0;
    while (x < o.len or y < n.len) {
        if (x < o.len and y < n.len and std.mem.eql(u8, o[x], n[y])) {
            x += 1;
            y += 1;
            continue;
        }
        const gone = y == n.len or (x < o.len and len[(x + 1) * w + y] >= len[x * w + y + 1]);
        try out.print(a, "{s}{s}\n", .{ if (gone) "- " else "+ ", if (gone) o[x] else n[y] });
        if (gone) x += 1 else y += 1;
        count += 1;
        if (count > most_changes) return null;
    }
    const kept = head + tail + len[0];
    return if (count > 8 and count > 2 * kept) null else .{ .text = out.items, .same = false };
}

test "handles: a line, a handle, a part" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try std.testing.expectEqualStrings("[5] button \"Say 'hi' now\" (disabled)", try item(a, 5, "button", "Say \"hi\"\nnow", "disabled"));
    try std.testing.expectEqualStrings("[2] text", try item(a, 2, "text", "", ""));
    for ([_][]const u8{ "5", "[5]", "e5", "@e5", " 5 " }) |s| try std.testing.expectEqual(5, handle(s).?);
    for ([_][]const u8{ "Add", "e", "5 more", "", "-1" }) |s| try std.testing.expectEqual(null, handle(s));
    const l: []const []const u8 = &.{ "one", "two", "three" };
    try std.testing.expectEqualStrings("one\ntwo\n[1 more lines: from 3]\n", try part(a, l, 1, 8));
    try std.testing.expectEqualStrings("three\n", try part(a, l, 3, 8));
}

test "handles: what changed" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const old: []const []const u8 = &.{ "# Todo", "[1] text", "[2] button \"Add\"", "0 left" };
    const new: []const []const u8 = &.{ "# Todo", "[1] text", "[2] button \"Add\"", "milk", "[3] checkbox", "1 left" };
    const c = (try changes(a, old, new)).?;
    try std.testing.expectEqualStrings("- 0 left\n+ milk\n+ [3] checkbox\n+ 1 left\n", c.text);
    try std.testing.expect((try changes(a, old, old)).?.same);
    var other: [20][]const u8 = undefined;
    for (&other, 0..) |*s, i| s.* = try std.fmt.allocPrint(a, "{d}", .{i});
    try std.testing.expectEqual(null, try changes(a, old, &other));
}
