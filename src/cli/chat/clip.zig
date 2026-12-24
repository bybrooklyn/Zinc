//! /copy: to the clipboard. wl-copy where there is Wayland (it stays when the chat ends), else
//! the terminal's own way (OSC 52). Over ssh always that: the clipboard wanted is the one of the
//! computer in front of the user, not this one's.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Block = struct { lang: []const u8, text: []const u8, first: []const u8, lines: usize };

/// The ``` blocks of a Markdown text, their indentation taken off.
pub fn codeBlocks(a: Allocator, s: []const u8) ![]const Block {
    var out: std.ArrayList(Block) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    var fence: usize = 0;
    var in: usize = 0; // the fence's own indentation
    var lang: []const u8 = "";
    var b: std.ArrayList(u8) = .empty;
    while (it.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        const t = std.mem.trimStart(u8, l, " ");
        const n = std.mem.indexOfNone(u8, t, "`") orelse t.len;
        if (fence == 0) {
            if (n < 3) continue;
            fence = n;
            in = l.len - t.len;
            const w = std.mem.trim(u8, t[n..], " ");
            lang = w[0 .. std.mem.indexOfAny(u8, w, " {,") orelse w.len];
            b = .empty;
        } else if (n >= fence and n == t.len) {
            fence = 0;
            const text = std.mem.trimEnd(u8, b.items, "\n");
            if (text.len > 0) try out.append(a, .{ .lang = lang, .text = text, .first = std.mem.trim(u8, text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len], " \t"), .lines = std.mem.count(u8, text, "\n") + 1 });
        } else {
            const cut = @min(in, l.len - t.len);
            try b.print(a, "{s}\n", .{l[cut..]});
        }
    }
    return out.items;
}

pub fn copy(gpa: Allocator, io: std.Io, out: *std.Io.Writer, s: []const u8) !void {
    if (!@import("term.zig").far() and std.c.getenv("WAYLAND_DISPLAY") != null and wlCopy(io, s)) return;
    const enc = std.base64.standard.Encoder;
    const b = try gpa.alloc(u8, enc.calcSize(s.len));
    defer gpa.free(b);
    try out.print("\x1b]52;c;{s}\x07", .{enc.encode(b, s)});
    try out.flush();
}

fn wlCopy(io: std.Io, s: []const u8) bool {
    var child = std.process.spawn(io, .{ .argv = &.{"wl-copy"}, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore }) catch return false;
    var ok = true;
    child.stdin.?.writeStreamingAll(io, s) catch {
        ok = false;
    };
    child.stdin.?.close(io);
    child.stdin = null;
    const t = child.wait(io) catch return false;
    return ok and t.success();
}

test "code blocks: the text as it was written, without the fence's indentation" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const l = try codeBlocks(ar.allocator(), "Do this:\n\n```python\ndef f():\n    return 1\n```\n1. then\n   ```sh\n   ls\n     -l\n   ```\n````\n```\n````\n");
    try std.testing.expectEqual(@as(usize, 3), l.len);
    try std.testing.expectEqualStrings("def f():\n    return 1", l[0].text);
    try std.testing.expect(std.mem.eql(u8, l[0].lang, "python") and l[0].lines == 2 and std.mem.eql(u8, l[0].first, "def f():"));
    try std.testing.expectEqualStrings("ls\n  -l", l[1].text);
    try std.testing.expectEqualStrings("```", l[2].text);
}
