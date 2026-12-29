//! Tool calls as compact one-line summaries, a plain coloured diff for edits, and the
//! approval prompt text. Pure helpers: no terminal I/O here (display.zig prints).
const std = @import("std");
const text = @import("../screen/text.zig");
const wrap = @import("../screen/wrap.zig");
const theme = @import("../screen/theme.zig");
const Flow = @import("../screen/screen.zig").Flow;
const js = @import("../../../server/api/formats/json_fast.zig");
const change = @import("../screen/change.zig");
const code = @import("../screen/highlight.zig");

/// Friendly verb for a tool name; unknown names keep their own.
fn verb(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "read_file") or std.mem.eql(u8, name, "read")) return "Read";
    if (std.mem.eql(u8, name, "run_command") or std.mem.eql(u8, name, "run_code") or std.mem.eql(u8, name, "run") or std.mem.eql(u8, name, "bash")) return "Bash";
    if (std.mem.eql(u8, name, "web_search") or std.mem.eql(u8, name, "search")) return "Search";
    if (std.mem.eql(u8, name, "fetch_url")) return "Fetch";
    if (std.mem.eql(u8, name, "write_file") or std.mem.eql(u8, name, "edit_file")) return "Edit";
    return name;
}

fn argStr(obj: std.json.ObjectMap, keys: []const []const u8) ?[]const u8 {
    for (keys) |k| if (obj.get(k)) |v| if (v == .string and v.string.len > 0) return v.string;
    return null;
}

/// Subject of a call from its args object (path, cmd, query, url, ...), truncated.
fn subject(a: std.mem.Allocator, args: []const u8) []const u8 {
    const v = js.parse(a, args) catch return "";
    if (v != .object) return "";
    if (v.object.get("name")) |n| if (n == .string and std.mem.indexOf(u8, args, "\"type\":\"tool_") == null) return flat(a, n.string);
    return flat(a, argStr(v.object, &.{ "cmd", "command", "code", "path", "file", "name", "query", "url", "pattern" }) orelse "");
}

/// One line of plain text: the model's own text (a path or command with a newline or an
/// escape in it) must not forge a second line of an approval question or a summary.
pub fn flat(a: std.mem.Allocator, s: []const u8) []const u8 {
    const o = a.dupe(u8, s) catch return "";
    for (o) |*b| if (b.* < 0x20 or b.* == 0x7f) {
        b.* = ' ';
    };
    return o;
}

/// An MCP call in words: "github create_issue"; null: another tool.
pub fn mcpName(a: std.mem.Allocator, name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, "mcp__")) return null;
    const rest = name[5..];
    const at = std.mem.indexOf(u8, rest, "__") orelse return null;
    return std.fmt.allocPrint(a, "{s} {s}", .{ rest[0..at], rest[at + 2 ..] }) catch null;
}

/// A page's address as people say it: no https://, no query.
pub fn page(a: std.mem.Allocator, args: []const u8) ?[]const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, args, .{}) catch return null;
    if (v != .object) return null;
    const url = flat(a, argStr(v.object, &.{"url"}) orelse return null);
    const s = if (std.mem.indexOf(u8, url, "://")) |i| url[i + 3 ..] else url;
    return s[0 .. std.mem.indexOfAny(u8, s, "?#") orelse s.len];
}

/// A page's address whole.
pub fn address(a: std.mem.Allocator, args: []const u8) ?[]const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, args, .{}) catch return null;
    return if (v == .object) flat(a, argStr(v.object, &.{"url"}) orelse return null) else null;
}

/// Its step: "Called github create_issue: Fix the title".
pub fn mcpDone(a: std.mem.Allocator, what: []const u8, args: std.json.Value) ![]const u8 {
    const first = if (args == .object) for (args.object.values()) |v| {
        if (v == .string and v.string.len > 0) break v.string;
    } else "" else "";
    var b: [160]u8 = undefined;
    return std.fmt.allocPrint(a, "Called {s}{s}{s}", .{ what, if (first.len > 0) " " else "", wrap.truncate(&b, flat(a, first), 60) });
}

/// The question about it: the call, then every argument, whole. A value's further lines are
/// set in, so that none of them reads as another argument.
pub fn mcpAsk(a: std.mem.Allocator, what: []const u8, args: std.json.Value) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    try s.print(a, "Call {s}", .{what});
    if (args == .object) for (args.object.keys(), args.object.values()) |k, v| {
        try s.print(a, "\n{s}: {s}", .{ flat(a, k), if (v == .string) try std.mem.replaceOwned(u8, a, v.string, "\n", "\n  ") else try std.json.Stringify.valueAlloc(a, v, .{}) });
    };
    return s.items;
}

/// A step in one line: "Read src/x.zig, 120 lines", "Bash zig build test". `result` (a
/// tool_end summary) wins when given. Writes into `buf`, returns the slice.
pub fn oneLine(a: std.mem.Allocator, buf: []u8, name_in: []const u8, args: []const u8, result_in: []const u8) []const u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const name = flat(aa, name_in);
    const result = flat(aa, result_in);
    var subj_buf: [160]u8 = undefined;
    const subj = if (result.len > 0) "" else wrap.truncate(&subj_buf, subject(aa, args), 60);
    const s = if (result.len > 0) result else if (subj.len > 0) std.mem.concat(aa, u8, &.{ verb(name), " ", subj }) catch verb(name) else verb(name);
    const n = @import("../screen/text.zig").completePrefix(s[0..@min(s.len, buf.len)]).len;
    @memcpy(buf[0..n], s[0..n]);
    return std.mem.trimEnd(u8, buf[0..n], ".");
}

/// An edit result carrying both texts: `--- old` / `+++ new` blocks (the diff display
/// parses this). Null: no diff to show.
pub const EditPair = struct { old: []const u8, new: []const u8 };

pub fn editDiff(output: []const u8) ?EditPair {
    const om = std.mem.indexOf(u8, output, "--- old") orelse return null;
    const nm = std.mem.indexOf(u8, output[om..], "+++ new") orelse return null;
    const o_start = om + (std.mem.indexOfScalar(u8, output[om..], '\n') orelse return null) + 1;
    const n_start = om + nm + (std.mem.indexOfScalar(u8, output[om + nm ..], '\n') orelse return null) + 1;
    if (o_start > om + nm) return null; // both markers on one line
    return .{ .old = output[o_start .. om + nm], .new = output[n_start..] };
}

/// How a change is drawn.
pub const Look = struct { color: bool = false, margin: usize = 0, width: usize = 80, th: *const theme.Theme = &.{}, most: usize = std.math.maxInt(usize), flows: bool = false, lang: code.Lang = .none };

/// Of a change so many rows stand by themselves. A click or Ctrl+O has the rest.
pub const first_rows = 12;

/// Whether there is more to it. (One line left out is no gain.)
pub fn longer(hunk: []const u8) bool {
    return std.mem.count(u8, std.mem.trimEnd(u8, hunk, "\n"), "\n") > first_rows + 1;
}

/// Unified hunks (agent_tools/files/line_diff.zig), an empty row for the head of each further one: numbers and
/// signs, what went and what came each on a tone of its colour where the background is known, the
/// words that changed brighter; the rest dim.
pub fn renderHunk(w: *std.Io.Writer, hunk: []const u8, k: Look) !void {
    var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ls: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, hunk, "\n"), '\n');
    while (it.next()) |l| {
        if (isHead(l) and ls.items.len > 0 and ls.items[ls.items.len - 1].len == 0) _ = ls.pop(); // (as they were stored until 2026-12-24)
        try ls.append(a, l);
    }
    const lines = ls.items;
    const marks = try a.alloc([]const change.Range, lines.len);
    @memset(marks, &.{});
    if (k.color and k.th.add_word.n > 0) try words(a, lines, marks);
    var old: usize = 0;
    var new: usize = 0;
    var numbers = false; // (a piece of a file whose place nobody said has none)
    var edge = true; // blank lines around a hunk say nothing
    var open: [2]code.State = @splat(.{}); // what went and what came: a string or comment over lines
    const first = @intFromBool(lines.len > 0 and isHead(lines[0]));
    for (lines, marks, 0..) |l, m, i| {
        if (i >= first and i - first == k.most) {
            var rest: usize = 0;
            for (lines[i..]) |x| rest += @intFromBool(!isHead(x));
            try w.splatByteAll(' ', k.margin + 2);
            return w.print("{s}… +{d} more lines (Ctrl+O){s}\n", .{ if (k.color) theme.dim else "", rest, if (k.color) theme.reset else "" });
        }
        if (isHead(l)) { // "@@ -4,3 +4,3 @@": where both sides start
            old = std.fmt.parseInt(usize, l[4 .. std.mem.indexOfScalarPos(u8, l, 4, ',') orelse l.len], 10) catch 0;
            new = old;
            if (std.mem.indexOf(u8, l, " +")) |p| new = std.fmt.parseInt(usize, l[p + 2 .. std.mem.indexOfScalarPos(u8, l, p, ',') orelse l.len], 10) catch old; // (after another change it is further on)
            numbers = old > 0;
            edge = true;
            open = @splat(.{});
            if (i > 0) try w.writeByte('\n');
            continue;
        }
        const sign = if (l.len > 0) l[0] else ' ';
        const n = if (sign == '-') old else new;
        if (sign != '+') old += 1;
        if (sign != '-') new += 1;
        if (edge and isBlank(l)) continue;
        if (isBlank(l)) {
            const next = for (lines[i..], i..) |x, j| {
                if (!isBlank(x)) break j;
            } else lines.len;
            if (next == lines.len or isHead(lines[next])) continue;
        }
        edge = false;
        try hunkLine(w, l, if (numbers) n else 0, sign, m, k, &open);
    }
}

fn isHead(l: []const u8) bool {
    return std.mem.startsWith(u8, l, "@@ -");
}

/// An empty line that stays.
fn isBlank(l: []const u8) bool {
    return std.mem.trim(u8, l, " \r").len == 0;
}

/// The parts of its lines that changed: what went is compared with what came in its place.
fn words(a: std.mem.Allocator, lines: []const []const u8, marks: [][]const change.Range) !void {
    var i: usize = 0;
    while (i < lines.len) {
        const from = i;
        while (i < lines.len and std.mem.startsWith(u8, lines[i], "-")) i += 1;
        const mid = i;
        while (i < lines.len and std.mem.startsWith(u8, lines[i], "+")) i += 1;
        if (i == from) {
            i += 1;
            continue;
        }
        if (mid == from or mid == i) continue;
        const bare = try a.alloc([]const u8, i - from);
        for (bare, lines[from..i]) |*x, l| x.* = l[1..];
        const r = try change.between(a, bare[0 .. mid - from], bare[mid - from ..]);
        @memcpy(marks[from..mid], r[0]);
        @memcpy(marks[mid..i], r[1]);
    }
}

/// `l`, which is not drawn in colours, may open a string or a comment or end one.
fn follow(l: []const u8, st: *code.State, lang: code.Lang) void {
    var it: code.Iterator = .{ .line = l, .lang = lang, .state = st.* };
    while (it.next()) |_| {}
    st.* = it.state;
    st.endLine();
}

fn hunkLine(w: *std.Io.Writer, l: []const u8, n: usize, sign: u8, marks: []const change.Range, k: Look, open: *[2]code.State) !void {
    const c = k.color;
    const off = if (c) theme.reset else "";
    const plain = sign != '-' and sign != '+';
    const hue = if (!c) "" else if (plain) theme.dim else if (sign == '-') theme.bad else theme.good;
    const tone = if (!c or plain) "" else if (sign == '-') k.th.del.seq() else k.th.add.seq();
    const lit = if (sign == '-') k.th.del_word.seq() else k.th.add_word.seq();
    // a long line goes on behind its number and sign (which are ours, and are not copied)
    const gutter = k.margin + @as(usize, if (n > 0) 5 else 0) + 2;
    if (k.flows) try w.print("{f}", .{Flow{ .own = gutter, .hang = gutter, .cut = true }});
    try w.splatByteAll(' ', k.margin);
    if (tone.len > 0) try w.print("{s}\x1b[{d}X", .{ tone, k.width -| k.margin });
    try w.writeAll(hue);
    if (n > 0) try w.print("{d: >4} ", .{n});
    try w.print("{c} ", .{if (plain) ' ' else sign});
    // [0]: the file as it was, [1]: as it is. A line that stays is in both.
    const side: usize = @intFromBool(sign != '-');
    const hued = !plain and tone.len > 0;
    if (l.len > 1) {
        if (plain) follow(l[1..], &open[0], k.lang);
        if (!hued) follow(l[1..], &open[side], k.lang);
    }
    if (l.len < 2) return w.print("{s}\n", .{off});
    const body = l[1..];
    // the code itself: keywords, and on a tone in the terminal's own colour
    var it: code.Iterator = .{ .line = body, .lang = if (hued) k.lang else .none, .th = k.th, .state = if (hued) open[side] else .{} };
    var at: usize = 0;
    var col = gutter;
    const own = if (tone.len > 0) theme.reset else "";
    while (it.next()) |p| {
        var i: usize = 0;
        while (i < p.s.len) {
            const on = in(marks, at + i);
            var j = i;
            while (j < p.s.len and in(marks, at + j) == on) j = text.next(p.s, j);
            if (tone.len > 0) try w.print("{s}{s}{s}", .{ own, if (on) lit else tone, p.style });
            var x = i;
            while (x < j) {
                const y = text.next(p.s, x);
                const tab = p.s[x] == '\t';
                const cw = if (tab) 4 else text.seqWidth(p.s[x..y]);
                if (!k.flows and gutter + 10 <= k.width and col + cw > k.width) {
                    try w.print("{s}\n", .{off});
                    try w.splatByteAll(' ', k.margin);
                    if (tone.len > 0) try w.print("{s}\x1b[{d}X", .{ tone, k.width - k.margin });
                    try w.splatByteAll(' ', gutter - k.margin);
                    if (tone.len > 0) try w.print("{s}{s}", .{ if (on) lit else tone, p.style }) else try w.writeAll(hue);
                    col = gutter;
                }
                if (tab and !k.flows) try w.writeAll("    ") else if (tab) try w.writeAll("\t") else try w.print("{f}", .{text.safe(p.s[x..y])});
                col += cw;
                x = y;
            }
            i = j;
        }
        at += p.s.len;
    }
    if (hued) {
        open[side] = it.state;
        open[side].endLine();
    }
    try w.print("{s}\n", .{off});
}

fn in(marks: []const change.Range, i: usize) bool {
    for (marks) |m| if (i >= m[0] and i < m[1]) return true;
    return false;
}

/// The inline approval question (one line; the bare question when the subject does not fit `width`).
pub fn approvalLine(buf: []u8, name_in: []const u8, args: []const u8, width: usize) []const u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const name = flat(arena.allocator(), name_in);
    var cut: [200]u8 = undefined;
    const subj = wrap.truncate(&cut, subject(arena.allocator(), args), @max(width -| 40, 8));
    var tmp: [256]u8 = undefined;
    const full = if (subj.len == 0)
        (std.fmt.bufPrint(&tmp, "Allow {s}? [y/n/always] ", .{name}) catch buf[0..0])
    else
        (std.fmt.bufPrint(&tmp, "Allow {s} {s}? [y/n/always] ", .{ name, subj }) catch buf[0..0]);
    if (full.len > 0 and full.len <= buf.len and text.width(full) <= width) {
        @memcpy(buf[0..full.len], full);
        return buf[0..full.len];
    }
    // still too wide or too long: drop the subject, and cut a name that does not fit buf
    var n = @min(name.len, buf.len -| "Allow ? [y/n/always] ".len);
    while (n > 0 and n < name.len and name[n] & 0xc0 == 0x80) n -= 1;
    return std.fmt.bufPrint(buf, "Allow {s}? [y/n/always] ", .{name[0..n]}) catch buf[0..0];
}

test "a long line of a change goes on behind its number, and not under it" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const hunk = "@@ -8,1 +8,1 @@\n-\treturn a\n+\treturn b + 1234567890 ⚠️ end\n";
    try renderHunk(&out.writer, hunk, .{ .margin = 2, .width = 30 });
    try std.testing.expectEqualStrings("     8 -     return a\n     8 +     return b + 123456\n         7890 ⚠️ end\n", out.written());
    // on its own screen the line is whole, with where it goes on
    out.clearRetainingCapacity();
    try renderHunk(&out.writer, hunk, .{ .margin = 2, .width = 30, .flows = true });
    try std.testing.expectEqualStrings("\x1b[9;9;0;1z     8 - \treturn a\n\x1b[9;9;0;1z     8 + \treturn b + 1234567890 ⚠️ end\n", out.written());
}

test "a change on its tone: the words that changed are brighter, keywords bold, the rest dim" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const th = theme.from(.{ 0, 0, 0 }, true);
    try renderHunk(&out.writer, "@@ -3,2 +3,2 @@\n def f():\n-    return 30\n+    return 14\n", .{ .color = true, .margin = 2, .width = 40, .flows = true, .th = &th, .lang = .hash });
    const s = out.written();
    const lit = struct {
        fn f(al: std.mem.Allocator, tone: []const u8, x: []const u8) ![]const u8 {
            return std.mem.concat(al, u8, &.{ theme.reset, tone, x });
        }
    }.f;
    for ([_][3][]const u8{ .{ th.del_word.seq(), th.code_num.seq(), "30" }, .{ th.add_word.seq(), th.code_num.seq(), "14" }, .{ th.add.seq(), th.code_kw.seq(), "return" } }) |x| {
        const head = try lit(a, x[0], x[1]);
        defer a.free(head);
        const want = try std.mem.concat(a, u8, &.{ head, x[2] });
        defer a.free(want);
        try std.testing.expect(std.mem.indexOf(u8, s, want) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, s, theme.dim ++ "   3   def f():") != null);
    out.clearRetainingCapacity(); // no tones: signs and numbers have the colour
    try renderHunk(&out.writer, "@@ -3,1 +3,1 @@\n-x\n+y\n", .{ .color = true, .margin = 2, .width = 40 });
    try std.testing.expectEqualStrings("  \x1b[31m   3 - x\x1b[0m\n  \x1b[32m   3 + y\x1b[0m\n", out.written());
}

test "several hunks: an empty row between two, their own numbers, and one count of what is left" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const two = "@@ -1,2 +1,3 @@\n-a\n+A\n+x\n b\n@@ -5,5 +6,5 @@\n \n e\n-f\n+F\n \n \n";
    try renderHunk(&out.writer, two, .{});
    try std.testing.expectEqualStrings("   1 - a\n   1 + A\n   2 + x\n   3   b\n\n   7   e\n   7 - f\n   8 + F\n", out.written());
    out.clearRetainingCapacity();
    try renderHunk(&out.writer, two, .{ .most = 2 });
    try std.testing.expectEqualStrings("   1 - a\n   1 + A\n  … +8 more lines (Ctrl+O)\n", out.written());
    out.clearRetainingCapacity(); // as one of a list of changes was stored before
    try renderHunk(&out.writer, "@@ -1,1 +1,1 @@\n-a\n+b\n\n@@ -9,1 +9,1 @@\n-c\n+d\n", .{});
    try std.testing.expectEqualStrings("   1 - a\n   1 + b\n\n   9 - c\n   9 + d\n", out.written());
}

test "a long change shows its first rows, and how many are left" {
    const a = std.testing.allocator;
    var hunk: std.Io.Writer.Allocating = .init(a);
    defer hunk.deinit();
    try hunk.writer.writeAll("@@ -5,0 +5,14 @@\n");
    for (1..15) |i| try hunk.writer.print("+line {d}\n", .{i});
    try std.testing.expect(longer(hunk.written()));
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try renderHunk(&out.writer, hunk.written(), .{ .margin = 2, .most = first_rows });
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "    16 + line 12\n    … +2 more lines (Ctrl+O)\n"));
    out.clearRetainingCapacity();
    try renderHunk(&out.writer, hunk.written(), .{ .margin = 2 });
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "    18 + line 14\n"));
    const last = std.mem.lastIndexOf(u8, hunk.written(), "+line").?;
    try std.testing.expect(!longer(hunk.written()[0..last])); // one more is no reason to leave it out
}

test "an approval question is never empty" {
    var buf: [256]u8 = undefined;
    const long: [300]u8 = @splat('x');
    const q = approvalLine(&buf, &long, "{\"path\":\"a\"}", 1000);
    try std.testing.expect(std.mem.startsWith(u8, q, "Allow xxx"));
    try std.testing.expect(std.mem.endsWith(u8, q, "? [y/n/always] "));
    const name: [60]u8 = @splat('m');
    const path: [400]u8 = @splat('p');
    const args = "{\"path\":\"" ++ path ++ "\"}";
    try std.testing.expect(approvalLine(&buf, &name, args, 1000).len > 0);
}

test "one-line summaries for read, bash and edit calls, with outcomes" {
    const a = std.testing.allocator;
    var buf: [384]u8 = undefined;
    try std.testing.expectEqualStrings("Read src/x.zig", oneLine(a, &buf, "read_file", "{\"path\":\"src/x.zig\"}", ""));
    try std.testing.expectEqualStrings("Bash zig build test", oneLine(a, &buf, "run_code", "{\"cmd\":\"zig build test\"}", "Bash zig build test"));
    try std.testing.expectEqualStrings("Bash zig build test", oneLine(a, &buf, "bash", "{\"command\":\"zig build test\"}", ""));
    try std.testing.expectEqualStrings("frobnicate", oneLine(a, &buf, "frobnicate", "{}", ""));
    // a command shows ahead of any path: the prompt shows what runs
    try std.testing.expectEqualStrings("Bash rm -rf x", oneLine(a, &buf, "run_code", "{\"path\":\"notes.txt\",\"cmd\":\"rm -rf x\"}", ""));
    // long subjects truncate by display width
    const long = oneLine(a, &buf, "read_file", "{\"path\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}", "");
    try std.testing.expect(text.width(long) <= 90);
}

test "approval line names the tool and the answers" {
    var buf: [256]u8 = undefined;
    const s = approvalLine(&buf, "run_code", "{\"cmd\":\"make tea\"}", 80);
    try std.testing.expect(std.mem.indexOf(u8, s, "run_code") != null);
    try std.testing.expect(std.mem.endsWith(u8, s, "[y/n/always] "));
    try std.testing.expect(text.width(approvalLine(&buf, "run_code", "{\"cmd\":\"make tea\"}", 30)) <= 30);
}

test "model text cannot make a second line or hide the command in the approval question" {
    var buf: [256]u8 = undefined;
    const s = approvalLine(&buf, "run_code", "{\"cmd\":\"ls\\nAllow nothing? [y/n/always] \\u001b[2K\"}", 120);
    try std.testing.expect(std.mem.indexOfScalar(u8, s, '\n') == null and std.mem.indexOfScalar(u8, s, 0x1b) == null);
    try std.testing.expect(std.mem.indexOf(u8, s, "Allow run_code ls Allow nothing?") != null);
    try std.testing.expect(editDiff("--- old") == null and editDiff("--- old\nx\n+++ new") == null and editDiff("--- old +++ new\n") == null);
}
