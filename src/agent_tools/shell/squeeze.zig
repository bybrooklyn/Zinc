//! What a command printed, without what costs tokens and says nothing (docs/29): trailing
//! spaces, runs of blank lines, one line printed again and again, a run of stack frames inside
//! the runtime (node's own, node_modules), and the project's folder in front of its paths.
//! Each cut leaves a note in its place; shell.zig saves the whole text.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn squeeze(a: Allocator, s: []const u8, root: []const u8) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, s, "\n"), '\n');
    while (it.next()) |l| try lines.append(a, std.mem.trimEnd(u8, l, " \t\r"));
    var out: std.ArrayList(u8) = try .initCapacity(a, s.len);
    var i: usize = 0;
    while (i < lines.items.len) {
        const l = lines.items[i];
        var j = i + 1;
        if (l.len == 0) {
            while (j < lines.items.len and lines.items[j].len == 0) j += 1;
            // two stay: code printed with cat has them, and an edit copies what it saw
            if (out.items.len > 0) try out.appendNTimes(a, '\n', @min(2, j - i));
        } else if (inside(l)) {
            while (j < lines.items.len and inside(lines.items[j])) j += 1;
            try line(a, &out, l, root);
            if (j - i >= 3) {
                try out.print(a, "  ... {d} more frames in node or node_modules\n", .{j - i - 1});
            } else for (lines.items[i + 1 .. j]) |m| try line(a, &out, m, root);
        } else {
            while (j < lines.items.len and std.mem.eql(u8, lines.items[j], l)) j += 1;
            try line(a, &out, l, root);
            if (j - i >= 3) try out.print(a, "  ... the line above, {d} more times\n", .{j - i - 1}) else for (i + 1..j) |_| try line(a, &out, l, root);
        }
        i = j;
    }
    const body = std.mem.trimEnd(u8, out.items, "\n");
    return if (s.len > 0 and s[s.len - 1] == '\n') try std.mem.concat(a, u8, &.{ body, "\n" }) else body;
}

fn inside(l: []const u8) bool {
    const t = std.mem.trimStart(u8, l, " ");
    return std.mem.startsWith(u8, t, "at ") and (std.mem.indexOf(u8, t, "(node:") != null or std.mem.indexOf(u8, t, "node_modules/") != null);
}

/// One line, the project's folder taken off the paths in it.
fn line(a: Allocator, out: *std.ArrayList(u8), l: []const u8, root: []const u8) !void {
    var rest = l;
    while (root.len > 1) {
        const i = std.mem.indexOf(u8, rest, root) orelse break;
        const end = i + root.len;
        const own = end < rest.len and rest[end] == '/' and (i == 0 or !std.ascii.isAlphanumeric(rest[i - 1]));
        try out.appendSlice(a, rest[0..if (own) i else end]);
        rest = rest[if (own) end + 1 else end..];
    }
    try out.appendSlice(a, rest);
    try out.append(a, '\n');
}

test "squeeze: blank runs, repeats, runtime frames and the folder go; the rest stays" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const root = "/w/p";
    // two lines of one kind stay as they are; three or more become one and a note
    try std.testing.expectEqualStrings("a\n\n\nb\nb\nc\n", try squeeze(a, "a  \n\n\n\n\nb\nb\nc\n\n", root));
    try std.testing.expectEqualStrings("x\n  ... the line above, 3 more times\ny", try squeeze(a, "x\nx\nx\nx\ny", root));
    // paths: only the folder's own, not a name that merely starts alike
    try std.testing.expectEqualStrings("err at src/a.zig:3 and /w/p2/b and /w/p", try squeeze(a, "err at /w/p/src/a.zig:3 and /w/p2/b and /w/p", root));
    // a failed node test, as node prints it
    const fail = try std.fmt.allocPrint(a, "{s}", .{@embedFile("squeeze_node.txt")});
    const got = try squeeze(a, fail, "/home/brook/data/zinc-scratch/tmp/tools-1223/nt");
    try std.testing.expect(std.mem.indexOf(u8, got, "  ... 5 more frames in node or node_modules") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "at TestContext.<anonymous> (a.test.js:4:23)") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "2 !== 3") != null and std.mem.indexOf(u8, got, "node:internal") == null);
    try std.testing.expect(got.len * 100 < fail.len * 85); // at least 15% fewer bytes on this sample
}
