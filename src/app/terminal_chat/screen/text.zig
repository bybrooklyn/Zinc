//! UTF-8 and display-width helpers for the chat REPL. A character here is what a reader takes for
//! one: a letter with its marks, an emoji with its colour or the ones it is joined to, a flag.
const std = @import("std");
const widths = @import("widths.zig");

/// Bytes in the UTF-8 sequence that starts with `b` (1 for a stray continuation byte).
/// Between the parts of a row of facts: room, and no sign.
pub const sep = "   ";

pub fn seqLen(b: u8) usize {
    if (b < 0x80) return 1;
    return std.unicode.utf8ByteSequenceLength(b) catch 1;
}

/// The second byte of U+0080-U+009F (after 0xC2): the C1 controls, CSI and OSC among
/// them, which xterm and VTE obey in UTF-8 too.
pub fn c1(b: u8) bool {
    return b >= 0x80 and b <= 0x9f;
}

/// A bidi override or isolate, U+202A-U+202E and U+2066-U+2069: it makes a text read differently.
pub fn turns(s: []const u8) bool {
    if (s.len != 3 or s[0] != 0xe2) return false;
    return (s[1] == 0x80 and s[2] >= 0xaa and s[2] <= 0xae) or (s[1] == 0x81 and s[2] >= 0xa6 and s[2] <= 0xa9);
}

/// Text from the model, a tool or a web page, printed as `{f}`: whole escape sequences
/// (CSI such as colours and cursor moves, OSC such as the clipboard and title, DCS and the
/// like), the other C0 controls but \n and \t, DEL, the C1 controls, bidi overrides and
/// isolates, and invalid UTF-8 are dropped, so it cannot drive the terminal or make a
/// command read differently from what runs. Ordinary right-to-left text stays. Every such
/// print goes through here; our own colours are written around it, and the user's typed
/// text is not filtered.
pub const Safe = struct {
    s: []const u8,

    pub fn format(self: Safe, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const s = self.s;
        var i: usize = 0;
        var run: usize = 0; // start of the bytes kept so far
        while (i < s.len) {
            const b = s[i];
            var n: usize = 1;
            var keep = true;
            if (b == 0x1b) {
                keep = false;
                n = escLen(s, i);
            } else if (b < 0x80) {
                keep = !((b < 0x20 and b != '\n' and b != '\t') or b == 0x7f);
            } else {
                n = @min(seqLen(b), s.len - i);
                const cp = if (n > 1 and n == seqLen(b)) std.unicode.utf8Decode(s[i..][0..n]) catch null else null;
                if (cp) |c| {
                    if (c == 0x9b) { // C1 CSI: the sequence goes with its lead
                        keep = false;
                        n += csiLen(s, i + n);
                    } else if (c == 0x9d) {
                        keep = false;
                        n += stringLen(s, i + n);
                    } else keep = !((c >= 0x80 and c <= 0x9f) or turns(s[i..][0..n]));
                } else {
                    keep = false;
                    n = 1;
                }
            }
            if (!keep) {
                try w.writeAll(s[run..i]);
                run = i + n;
            }
            i += n;
        }
        try w.writeAll(s[run..]);
    }
};

/// Bytes of the escape sequence starting at the ESC at `i`.
fn escLen(s: []const u8, i: usize) usize {
    if (i + 1 >= s.len) return 1;
    return switch (s[i + 1]) {
        '[' => 2 + csiLen(s, i + 2),
        ']', 'P', 'X', '^', '_' => 2 + stringLen(s, i + 2), // OSC, DCS, SOS, PM, APC
        0x20...0x2f => blk: { // ESC ( B and the like: intermediates, then the final byte
            var j = i + 2;
            while (j < s.len and s[j] >= 0x20 and s[j] <= 0x2f) j += 1;
            if (j < s.len and s[j] >= 0x30 and s[j] <= 0x7e) j += 1;
            break :blk j - i;
        },
        else => |c| if (c >= 0x30 and c <= 0x7e) 2 else 1, // ESC c, ESC 7 ...; ESC and a control: just the ESC
    };
}

/// Length of CSI parameters, intermediates and the final byte from `i` on.
fn csiLen(s: []const u8, i: usize) usize {
    var j = i;
    while (j < s.len and s[j] >= 0x20 and s[j] <= 0x3f) j += 1;
    if (j < s.len and s[j] >= 0x40 and s[j] <= 0x7e) j += 1;
    return j - i;
}

/// Length of a string sequence body from `i` on: to BEL or ST (ESC \), else to the end,
/// as a terminal would swallow it.
fn stringLen(s: []const u8, i: usize) usize {
    var j = i;
    while (j < s.len) : (j += 1) {
        if (s[j] == 0x07) return j + 1 - i;
        if (s[j] == 0x1b and j + 1 < s.len and s[j + 1] == '\\') return j + 2 - i;
    }
    return s.len - i;
}

pub fn safe(s: []const u8) Safe {
    return .{ .s = s };
}

/// `s` as valid UTF-8: invalid bytes become U+FFFD (a JSON string of binary tool output
/// would else be written as an array of numbers). `s` itself when it is already valid.
pub fn utf8Clean(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(s)) return s;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        const n = @min(seqLen(s[i]), s.len - i);
        if (n > 1 and n == seqLen(s[i]) and std.unicode.utf8ValidateSlice(s[i..][0..n])) {
            try out.appendSlice(a, s[i..][0..n]);
            i += n;
        } else if (s[i] < 0x80) {
            try out.append(a, s[i]);
            i += 1;
        } else {
            try out.appendSlice(a, "\u{fffd}");
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

/// Terminal columns for a codepoint: 0 for combining marks, 2 for wide East Asian and emoji.
fn cpWidth(cp: u21) usize {
    if (cp < 0x20 or cp == 0x7f or cp == 0xad) return 0;
    if (cp < 0x300) return 1;
    return if (in(&widths.zero, cp)) 0 else if (in(&widths.wide, cp)) 2 else 1;
}

fn in(t: []const [2]u21, cp: u21) bool {
    var a: usize = 0;
    var z = t.len;
    while (a < z) {
        const m = (a + z) / 2;
        if (cp > t[m][1]) a = m + 1 else if (cp < t[m][0]) z = m else return true;
    }
    return false;
}

/// The codepoint at `i`; null: invalid.
fn at(s: []const u8, i: usize) ?u21 {
    const n = seqLen(s[i]);
    if (n > s.len - i or (n == 1 and s[i] >= 0x80)) return null;
    return std.unicode.utf8Decode(s[i..][0..n]) catch null;
}

/// Byte index of the codepoint after `i`, for text that comes a codepoint at a time.
pub fn cpNext(s: []const u8, i: usize) usize {
    if (i >= s.len) return s.len;
    return @min(s.len, i + seqLen(s[i]));
}

/// Width of one character (invalid bytes count as 1). Terminals that know characters (Ghostty,
/// kitty, WezTerm) draw them so; an older one may give some emoji less.
pub fn seqWidth(s: []const u8) usize {
    if (s.len == 1 and s[0] < 0x80) return @intFromBool(s[0] >= 0x20 and s[0] != 0x7f); // most of all text
    const first = at(s, 0) orelse return 1;
    var w = cpWidth(first);
    var i = cpNext(s, 0);
    while (i < s.len and w > 0) : (i = cpNext(s, i)) switch (at(s, i) orelse 0) {
        0xfe0f => if (first >= 0x203c or first == 0xa9 or first == 0xae or first == '#' or first == '*' or (first >= '0' and first <= '9')) { // drawn as an emoji
            w = 2;
        },
        0xfe0e => w = 1, // drawn as text
        else => |c| w = @max(w, if (c >= 0x1f000) cpWidth(c) else 0),
    };
    return w;
}

/// Byte index after the character that begins at `i`.
pub fn next(s: []const u8, i: usize) usize {
    var j = cpNext(s, i);
    if (j >= s.len or s[j] < 0x80 or s[i] < 0x20) return j;
    var was = at(s, i) orelse return j;
    const first = was;
    if (first == 0x10eeee) { // a picture's cell (pictures.zig): its two diacritics are part of it, marks or not
        for (0..2) |_| {
            if (j >= s.len or s[j] < 0x80) break;
            _ = at(s, j) orelse break;
            j = cpNext(s, j);
        }
        return j;
    }
    while (j < s.len and s[j] >= 0x80) {
        const c = at(s, j) orelse break;
        const joins = in(&widths.zero, c) or c == 0xad or (c >= 0x1f3fb and c <= 0x1f3ff) or // (the colours of a hand)
            (was == 0x200d and first >= 0x203c and c >= 0x203c and cpWidth(c) > 0 and !(c >= 0x2e80 and c < 0xfe00)) or // a family
            (flag(c) and flag(was) and j == cpNext(s, i)) or
            (virama(was) and c >> 7 == was >> 7); // letters of India that become one
        if (!joins) break;
        if (!(c == 0x200d and virama(was))) was = c;
        j = cpNext(s, j);
    }
    return j;
}

fn flag(c: u21) bool {
    return c >= 0x1f1e6 and c <= 0x1f1ff;
}

fn virama(c: u21) bool {
    return switch (c) {
        0x94d, 0x9cd, 0xacd, 0xb4d, 0xc4d, 0xd4d => true,
        else => false,
    };
}

/// Display width of a UTF-8 string with no escapes in it.
pub fn width(s: []const u8) usize {
    var i: usize = 0;
    var w: usize = 0;
    while (i < s.len) {
        const j = next(s, i);
        w += seqWidth(s[i..j]);
        i = j;
    }
    return w;
}

/// `s` without a trailing incomplete UTF-8 sequence.
pub fn completePrefix(s: []const u8) []const u8 {
    var i = s.len;
    var back: usize = 0;
    while (i > 0 and back < 4) {
        i -= 1;
        back += 1;
        if (s[i] & 0xc0 != 0x80) {
            return if (seqLen(s[i]) > s.len - i) s[0..i] else s;
        }
    }
    return s;
}

/// Byte index of the character before `i`.
pub fn prev(s: []const u8, i: usize) usize {
    const end = @min(i, s.len);
    // from a plain letter on (nothing joins it to what is before) to the last one that begins earlier
    var j = end;
    while (j > 0) {
        j -= 1;
        if (s[j] < 0x80 or (end - j >= 256 and s[j] & 0xc0 != 0x80)) break;
    }
    while (true) {
        const n = next(s, j);
        if (n >= end) return j;
        j = n;
    }
}

test "widths and incomplete tails" {
    try std.testing.expectEqual(@as(usize, 5), width("héllo"));
    try std.testing.expectEqual(@as(usize, 4), width("日本"));
    try std.testing.expectEqual(@as(usize, 6), width("✅⚡❌"));
    try std.testing.expectEqual(@as(usize, 2), width("☺♥")); // text-presentation: narrow
    try std.testing.expectEqual(@as(usize, 1), width("e\u{301}"));
    try std.testing.expectEqual(@as(usize, 2), width("\u{10eeee}\u{305}\u{36f}\u{10eeee}\u{483}\u{59d}")); // cells of a picture (pictures.zig)
    for (0..256) |c| try std.testing.expectEqual(if (c < 0x80) cpWidth(@intCast(c)) else 1, seqWidth(&.{@intCast(c)}));
    try std.testing.expectEqualStrings("a", completePrefix("a\xe6\x97"));
    try std.testing.expectEqualStrings("a日", completePrefix("a日"));
    try std.testing.expectEqual(@as(usize, 1), prev("a日", 4));
    try std.testing.expectEqual(@as(usize, 4), next("a日", 1));
    try std.testing.expectEqual(@as(usize, 0), prev("ab", 0));
}

test "a character is what a reader takes for one, and has the columns it is drawn in" {
    for ([_]struct { []const u8, usize }{ // (as kitty 0.51 draws them)
        .{ "👨‍👩‍👧", 2 },
        .{ "👍🏽", 2 },
        .{ "👩🏽‍💻", 2 },
        .{ "🇩🇪", 2 },
        .{ "🏴󠁧󠁢󠁥󠁮󠁧󠁿", 2 },
        .{ "🏳️‍🌈", 2 },
        .{ "⚠️", 2 },
        .{ "❤️", 2 },
        .{ "1️⃣", 2 },
        .{ "©\u{fe0f}", 2 },
        .{ "a\u{fe0f}", 1 },
        .{ "⚠", 1 },
        .{ "⌚\u{fe0e}", 1 },
        .{ "🀄", 2 },
        .{ "🆗", 2 },
        .{ "e\u{301}", 1 },
        .{ "ש\u{5c1}\u{5b8}", 1 },
        .{ "م\u{64e}", 1 },
        .{ "क\u{94d}ष", 1 },
        .{ "नि", 1 },
        .{ "ที\u{e48}", 1 },
        .{ "\u{1112}\u{1161}\u{11ab}", 2 },
        .{ "、", 2 },
        .{ "—", 1 },
    }) |x| {
        errdefer std.debug.print("{s} ({f})\n", .{ x[0], std.ascii.hexEscape(x[0], .lower) });
        var b: [256]u8 = undefined;
        const s = try std.fmt.bufPrint(&b, "a{s}b{s}{s}", .{ x[0], x[0], x[0] });
        try std.testing.expectEqual(1 + x[0].len, next(s, 1));
        try std.testing.expectEqual(x[1], seqWidth(x[0]));
        try std.testing.expectEqual(2 + 3 * x[1], width(s));
        try std.testing.expectEqual(s.len - x[0].len, prev(s, s.len)); // (two flags in a row are two)
        try std.testing.expectEqual(2 + x[0].len, prev(s, s.len - x[0].len));
    }
    for ([_][]const u8{ "ab", "日本", "a日", "\n\u{301}", "a\u{200d}b", "👍👍", "\xff\xfe", "\xe6\x97" }) |s| try std.testing.expect(next(s, 0) < s.len or s.len == 2);
}

test "safe drops terminal controls and keeps UTF-8" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const keep = "a\tb\n héllo 日本 ✅ 👍 e\u{301} \u{200d}";
    try out.writer.print("{f}", .{safe(keep)});
    try std.testing.expectEqualStrings(keep, out.written());
    out.clearRetainingCapacity();
    try out.writer.print("{f}", .{safe("x\x1b]52;c;QUJD\x07y\r\x7f\xc2\x9b2Jz\x9b\xff\xe6\x97")});
    try std.testing.expectEqualStrings("xyz", out.written());
}

test "utf8Clean replaces invalid bytes and leaves valid text alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("héllo 日本", try utf8Clean(a, "héllo 日本"));
    const got = try utf8Clean(a, "a\xffb\xe6\x97");
    try std.testing.expectEqualStrings("a\u{fffd}b\u{fffd}\u{fffd}", got);
}

test "safe drops whole colour, cursor and OSC sequences and bidi controls" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try out.writer.print("{f}", .{safe("\x1b[31mred\x1b[0m \x1b[1;32mgreen\x1b[m \x1b[2K\x1b]0;title\x1b\\ok \x1b]52;c;QQ==\x07done \x1bc\x1b(B end")});
    try std.testing.expectEqualStrings("red green ok done  end", out.written());
    out.clearRetainingCapacity();
    // the bidi override that makes "ls evil" read as something else is gone; Hebrew stays
    try out.writer.print("{f}", .{safe("rm \u{202e}txt.sh \u{2066}x\u{2069} שלום")});
    try std.testing.expectEqualStrings("rm txt.sh x שלום", out.written());
    out.clearRetainingCapacity();
    try out.writer.print("{f}", .{safe("a\x1b]52;c;never ends")});
    try std.testing.expectEqualStrings("a", out.written());
}

test "width and navigation at the boundaries" {
    // empty and invalid bytes: width 0, invalid bytes count 1 each
    try std.testing.expectEqual(@as(usize, 0), width(""));
    try std.testing.expectEqual(@as(usize, 2), width("\xff\x80"));
    try std.testing.expectEqual(@as(usize, 1), seqWidth("\xff"));
    // sequence lengths, stray continuations and bad leads are 1
    for ([_]struct { b: u8, n: usize }{ .{ .b = 0x00, .n = 1 }, .{ .b = 0x7f, .n = 1 }, .{ .b = 0xc2, .n = 2 }, .{ .b = 0xe0, .n = 3 }, .{ .b = 0xf0, .n = 4 }, .{ .b = 0x80, .n = 1 }, .{ .b = 0xff, .n = 1 } }) |c|
        try std.testing.expectEqual(c.n, seqLen(c.b));
    // C1 second bytes are exactly U+0080..U+009F
    try std.testing.expect(!c1(0x7f) and c1(0x80) and c1(0x9f) and !c1(0xa0));
    // codepoint widths at the range edges
    try std.testing.expectEqual(@as(usize, 0), cpWidth(0x1f));
    try std.testing.expectEqual(@as(usize, 1), cpWidth(0x20));
    try std.testing.expectEqual(@as(usize, 0), cpWidth(0x7f));
    try std.testing.expectEqual(@as(usize, 0), cpWidth(0x300));
    try std.testing.expectEqual(@as(usize, 0), cpWidth(0x36f));
    try std.testing.expectEqual(@as(usize, 1), cpWidth(0x370));
    try std.testing.expectEqual(@as(usize, 0), cpWidth(0x200b));
    try std.testing.expectEqual(@as(usize, 0), cpWidth(0xfe0f));
    try std.testing.expectEqual(@as(usize, 2), cpWidth(0x1100));
    try std.testing.expectEqual(@as(usize, 2), cpWidth(0x115f));
    try std.testing.expectEqual(@as(usize, 2), cpWidth(0x1f600));
    try std.testing.expectEqual(@as(usize, 2), cpWidth(0x20000));
    // incomplete tails: empty, all-incomplete, a complete 4-byte emoji
    try std.testing.expectEqualStrings("", completePrefix(""));
    try std.testing.expectEqualStrings("", completePrefix("\xf0\x9f\x99"));
    try std.testing.expectEqualStrings("ab", completePrefix("ab\xf0\x9f"));
    try std.testing.expectEqualStrings("ab\xf0\x9f\x99\x82", completePrefix("ab\xf0\x9f\x99\x82"));
    // prev/next at the ends and mid-sequence
    try std.testing.expectEqual(@as(usize, 0), prev("abc", 0));
    try std.testing.expectEqual(@as(usize, 0), prev("", 0));
    try std.testing.expectEqual(@as(usize, 0), next("", 0));
    try std.testing.expectEqual(@as(usize, 1), next("a", 1));
    try std.testing.expectEqual(@as(usize, 1), next("\xffa", 0));
    try std.testing.expectEqual(@as(usize, 2), prev("\xc3\xa9\xc3\xa9", 3));
}
