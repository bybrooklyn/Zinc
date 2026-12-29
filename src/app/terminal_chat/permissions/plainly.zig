//! A command as a question shows it, with nothing left out unseen. What drives a terminal is
//! dropped when text is drawn (text.zig, `Safe`), some of it with the rest of its line, and the
//! command still has it: here it is written out. Empty space that would push the end or the
//! beginning off the screen is counted instead.
const std = @import("std");
const text = @import("../screen/text.zig");
const Allocator = std.mem.Allocator;

const most_lines = 3; // empty ones that stand together
const most_blanks = 40; // in one line

pub fn of(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (i == 0 or s[i - 1] == '\n') {
            const n, const end = empty(s, i);
            if (n > most_lines) {
                try out.print(a, "[{d} empty lines]\n", .{n});
                i = end;
                continue;
            }
        }
        const blanks = s.len - i - std.mem.trimStart(u8, s[i..], " \t").len;
        if (blanks > most_blanks) {
            try out.print(a, " [{d} spaces] ", .{blanks});
            i += blanks;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const cp: ?u21 = if (i + n <= s.len and (n > 1 or s[i] < 0x80)) std.unicode.utf8Decode(s[i..][0..n]) catch null else null;
        if (cp) |c| {
            if (c == '\n' or c == '\t' or !unseen(c)) try out.appendSlice(a, s[i..][0..n]) else if (c < 0x80) try out.print(a, "\\x{x:0>2}", .{c}) else try out.print(a, "\\u{{{x}}}", .{c});
            i += n;
        } else {
            try out.print(a, "\\x{x:0>2}", .{s[i]});
            i += 1;
        }
    }
    return if (std.mem.eql(u8, out.items, s)) s else out.items;
}

/// How many empty lines begin at `i`, and where they end.
fn empty(s: []const u8, i: usize) struct { usize, usize } {
    var n: usize = 0;
    var at = i;
    while (std.mem.indexOfScalarPos(u8, s, at, '\n')) |nl| : (at = nl + 1) {
        if (std.mem.trim(u8, s[at..nl], " \t\r").len > 0) break;
        n += 1;
    }
    return .{ n, at };
}

/// Drives the terminal, or has no width of its own. (What joins emoji and Persian letters stays.)
fn unseen(c: u21) bool {
    return switch (c) {
        0...0x1f, 0x7f...0x9f, 0xad, 0x61c, 0x180e, 0x200b, 0x200e, 0x200f, 0x2028...0x202e, 0x2060...0x206f, 0x3164, 0xfeff, 0xffa0, 0xe0000...0xe007f => true,
        else => false,
    };
}

test "a command in a question: what does not show is written out, and empty space is counted" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][2][]const u8{
        .{ "echo ok \u{9d}; rm -rf x", "echo ok \\u{9d}; rm -rf x" },
        .{ "ls\x1b]0; rm x", "ls\\x1b]0; rm x" },
        .{ "ls \u{202e}src\u{200b}", "ls \\u{202e}src\\u{200b}" },
        .{ "rm x\n\n\n\n \n\t\nls", "rm x\n[5 empty lines]\nls" },
        .{ "a\xffb", "a\\xffb" },
        .{ "git commit -m 'größer 👩‍💻'\n\n\tx  y\n", "git commit -m 'größer 👩‍💻'\n\n\tx  y\n" },
    }) |t| try std.testing.expectEqualStrings(t[1], try of(a, t[0]));
    const wide: [300]u8 = @splat(' ');
    try std.testing.expectEqualStrings("ls; [300 spaces] rm x", try of(a, "ls;" ++ &wide ++ "rm x"));
    // drawn as all text of a command is, nothing of it is missing
    const shown = try std.fmt.allocPrint(a, "{f}", .{text.safe(try of(a, "echo ok \u{9d}; rm -rf x"))});
    try std.testing.expect(std.mem.indexOf(u8, shown, "rm -rf x") != null);
}
