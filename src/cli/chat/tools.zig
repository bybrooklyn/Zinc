//! Tool calls as compact one-line summaries, a plain coloured diff for edits, and the
//! approval prompt text. Pure helpers: no terminal I/O here (display.zig prints).
const std = @import("std");
const text = @import("text.zig");
const wrap = @import("wrap.zig");
const theme = @import("theme.zig");
const Flow = @import("screen.zig").Flow;
const js = @import("../../sys/json_fast.zig");

/// Friendly verb for a tool name; unknown names keep their own.
fn verb(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "read_file") or std.mem.eql(u8, name, "read")) return "Read";
    if (std.mem.eql(u8, name, "run_command") or std.mem.eql(u8, name, "run_code") or std.mem.eql(u8, name, "run") or std.mem.eql(u8, name, "bash")) return "Bash";
    if (std.mem.eql(u8, name, "web_search") or std.mem.eql(u8, name, "search")) return "Search";
    if (std.mem.eql(u8, name, "fetch_url")) return "Fetch";
    if (std.mem.eql(u8, name, "write_file") or std.mem.eql(u8, name, "edit_file")) return "Edit";
    return name;
}

/// What kind of step it is, as a colour: looking, changing, running, handing on.
pub fn hue(name: []const u8) []const u8 {
    const is = struct {
        fn of(n: []const u8, list: []const []const u8) bool {
            for (list) |x| if (std.mem.eql(u8, n, x)) return true;
            return false;
        }
    }.of;
    if (is(name, &.{ "edit_file", "write_file" })) return theme.change;
    if (is(name, &.{ "run_command", "run_code", "run", "bash", "background" })) return theme.run;
    if (is(name, &.{ "task", "skill" }) or std.mem.startsWith(u8, name, "mcp__")) return theme.hand;
    return theme.accent;
}

test "tools: a step's colour says what it does" {
    try std.testing.expectEqualStrings(theme.accent, hue("read_file"));
    try std.testing.expectEqualStrings(theme.change, hue("edit_file"));
    try std.testing.expectEqualStrings(theme.run, hue("run_command"));
    try std.testing.expectEqualStrings(theme.hand, hue("mcp__github__create_issue"));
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
    const n = @import("text.zig").completePrefix(s[0..@min(s.len, buf.len)]).len;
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

/// Whether a call edits a file (name or its args name it an edit/write).
pub fn isEdit(name: []const u8, args: []const u8) bool {
    if (std.mem.eql(u8, name, "edit_file") or std.mem.eql(u8, name, "write_file") or std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "write")) return true;
    // tool_end JSON carries the tool in `name`; args JSON may carry old/new text too.
    return std.mem.indexOf(u8, args, "\"old\"") != null and std.mem.indexOf(u8, args, "\"new\"") != null;
}

/// "+3 -1" edit counts from a common prefix/suffix line diff.
pub const Counts = struct { add: usize, del: usize };

fn linesOf(a: std.mem.Allocator, s: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |l| try out.append(a, l);
    if (out.items.len > 0 and out.items[out.items.len - 1].len == 0 and s.len > 0 and s[s.len - 1] == '\n')
        _ = out.pop();
    return out.toOwnedSlice(a);
}

pub fn diffCounts(old: []const u8, new: []const u8) Counts {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = linesOf(a, old) catch return .{ .add = 0, .del = 0 };
    const n = linesOf(a, new) catch return .{ .add = 0, .del = 0 };
    var pre: usize = 0;
    while (pre < o.len and pre < n.len and std.mem.eql(u8, o[pre], n[pre])) pre += 1;
    var suf: usize = 0;
    while (suf < o.len - pre and suf < n.len - pre and std.mem.eql(u8, o[o.len - 1 - suf], n[n.len - 1 - suf])) suf += 1;
    return .{ .add = n.len - pre - suf, .del = o.len - pre - suf };
}

/// Plain unified-style diff: common prefix/suffix lines dim, `-` red, `+` green
/// (no colour when `color` is false). Bounded by the prefix/suffix trim.
pub fn renderDiff(w: *std.Io.Writer, old: []const u8, new: []const u8, color: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = try linesOf(a, old);
    const n = try linesOf(a, new);
    var pre: usize = 0;
    while (pre < o.len and pre < n.len and std.mem.eql(u8, o[pre], n[pre])) pre += 1;
    var suf: usize = 0;
    while (suf < o.len - pre and suf < n.len - pre and std.mem.eql(u8, o[o.len - 1 - suf], n[n.len - 1 - suf])) suf += 1;
    const ctx = if (color) "\x1b[2m" else "";
    const rst = if (color) "\x1b[0m" else "";
    for (o[0..pre]) |l| try w.print("{s}  {f}{s}\n", .{ ctx, text.safe(l), rst });
    for (o[pre .. o.len - suf]) |l| try w.print("{s}- {f}{s}\n", .{ if (color) "\x1b[31m" else "", text.safe(l), rst });
    for (n[pre .. n.len - suf]) |l| try w.print("{s}+ {f}{s}\n", .{ if (color) "\x1b[32m" else "", text.safe(l), rst });
    for (o[o.len - suf ..]) |l| try w.print("{s}  {f}{s}\n", .{ ctx, text.safe(l), rst });
}

/// How a change is drawn.
pub const Look = struct { color: bool = false, margin: usize = 0, width: usize = 80, th: *const theme.Theme = &.{}, most: usize = std.math.maxInt(usize), flows: bool = false };

/// The lines of a new file that show by themselves: Ctrl+O has all of it.
pub const file_rows = 20;

/// Whether a diff is a new file that is longer than that. (One line left out is no gain.)
pub fn longFile(hunk: []const u8) bool {
    return std.mem.startsWith(u8, hunk, "@@ -1,0 +") and std.mem.count(u8, std.mem.trimEnd(u8, hunk, "\n"), "\n") > file_rows + 1;
}

/// A unified diff (project.zig's), its header left out: `-` red, `+` green, each on a tone
/// of its colour where the terminal's background is known, the rest dim.
pub fn renderHunk(w: *std.Io.Writer, hunk: []const u8, k: Look) !void {
    const color = k.color;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, hunk, "\n"), '\n');
    const first = it.peek() orelse return;
    var old: usize = 0;
    var new: usize = 0;
    if (std.mem.startsWith(u8, first, "@@ -")) { // "@@ -4,3 +4,3 @@": where both sides start
        _ = it.next();
        old = std.fmt.parseInt(usize, first[4 .. std.mem.indexOfScalarPos(u8, first, 4, ',') orelse first.len], 10) catch 0;
        new = old;
    }
    var edge = true; // blank lines around the change say nothing
    var rows: usize = 0;
    while (it.next()) |l| : (rows += 1) {
        if (rows == k.most) {
            try w.splatByteAll(' ', k.margin + 2);
            return w.print("{s}… {d} more lines (Ctrl+O){s}\n", .{ if (color) "\x1b[2m" else "", std.mem.count(u8, it.rest(), "\n") + 2, if (color) "\x1b[0m" else "" });
        }
        const sign = if (l.len > 0) l[0] else ' ';
        const n = if (sign == '-') old else new;
        if (sign != '+') old += 1;
        if (sign != '-') new += 1;
        if (sign == ' ' and std.mem.trim(u8, l, " \r").len == 0 and (edge or it.peek() == null)) continue;
        edge = false;
        // a long line goes on behind its number and sign (which are ours, and are not copied)
        const gutter = k.margin + @as(usize, if (n > 0) 5 else 0) + 2;
        if (k.flows) try w.print("{f}", .{Flow{ .own = gutter, .hang = gutter, .cut = true }});
        try w.splatByteAll(' ', k.margin);
        const tone = if (!color) "" else if (sign == '-') k.th.del.seq() else if (sign == '+') k.th.add.seq() else "";
        if (tone.len > 0) try w.print("{s}\x1b[{d}X", .{ tone, k.width -| k.margin });
        if (n > 0) try w.print("{s}{d: >5}{s}", .{ if (color) "\x1b[2m" else "", n, if (color) "\x1b[22m" else "" });
        const c = if (!color) "" else if (l.len > 0 and l[0] == '-') "\x1b[31m" else if (l.len > 0 and l[0] == '+') "\x1b[32m" else "\x1b[2m";
        const off = if (color) "\x1b[0m" else "";
        try w.print("{s} ", .{c});
        var b: [4096]u8 = undefined;
        const s: []const u8 = if (k.flows or gutter + 10 > k.width) "" else std.fmt.bufPrint(&b, "{f}", .{text.safe(l)}) catch "";
        if (s.len == 0) try w.print("{f}", .{text.safe(l)});
        var i: usize = 0;
        var col = gutter - 1;
        while (i < s.len) {
            const j = text.next(s, i);
            const tab = s[i] == '\t';
            const cw = if (tab) 4 else text.seqWidth(s[i..j]);
            if (col + cw > k.width) {
                try w.print("{s}\n", .{off});
                try w.splatByteAll(' ', k.margin);
                if (tone.len > 0) try w.print("{s}\x1b[{d}X", .{ tone, k.width - k.margin });
                try w.splatByteAll(' ', gutter - k.margin);
                try w.writeAll(c);
                col = gutter;
            }
            if (tab) try w.writeAll("    ") else try w.writeAll(s[i..j]);
            col += cw;
            i = j;
        }
        try w.print("{s}\n", .{off});
    }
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
    try std.testing.expectEqualStrings("      8 -    return a\n      8 +    return b + 123456\n         7890 ⚠️ end\n", out.written());
    // on its own screen the line is whole, with where it goes on
    out.clearRetainingCapacity();
    try renderHunk(&out.writer, hunk, .{ .margin = 2, .width = 30, .flows = true });
    try std.testing.expectEqualStrings("\x1b[9;9;0;1z      8 -\treturn a\n\x1b[9;9;0;1z      8 +\treturn b + 1234567890 ⚠️ end\n", out.written());
}

test "a long new file shows its first lines, and how many are left" {
    const a = std.testing.allocator;
    var hunk: std.Io.Writer.Allocating = .init(a);
    defer hunk.deinit();
    try hunk.writer.writeAll("@@ -1,0 +1,23 @@\n");
    for (1..24) |i| try hunk.writer.print("+line {d}\n", .{i});
    try std.testing.expect(longFile(hunk.written()));
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try renderHunk(&out.writer, hunk.written(), .{ .margin = 2, .most = file_rows });
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "     20 +line 20\n    … 3 more lines (Ctrl+O)\n"));
    out.clearRetainingCapacity();
    try renderHunk(&out.writer, hunk.written(), .{ .margin = 2 });
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "     23 +line 23\n"));
    try std.testing.expect(!longFile("@@ -1,0 +1,2 @@\n+a\n+b\n"));
    try std.testing.expect(!longFile("@@ -1,40 +1,40 @@\n" ++ @as([]const u8, "-a\n+b\n")));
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

test "diff counts and rendering, coloured and plain" {
    const old = "a\nb\nc\n";
    const new = "a\nx\nc\nd\n";
    const c = diffCounts(old, new);
    // prefix/suffix trim: `a` common; b→x replacement plus appended d (c is past the edit)
    try std.testing.expectEqual(@as(usize, 3), c.add);
    try std.testing.expectEqual(@as(usize, 2), c.del);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try renderDiff(&out.writer, old, new, false);
    try std.testing.expectEqualStrings("  a\n- b\n- c\n+ x\n+ c\n+ d\n", out.written());
    out.clearRetainingCapacity();
    try renderDiff(&out.writer, old, new, true);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[31m- b") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b[32m+ x") != null);
    try std.testing.expectEqual(@as(Counts, .{ .add = 0, .del = 0 }), diffCounts("same\n", "same\n"));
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
