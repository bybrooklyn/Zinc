//! The window's (or tab's) title: what goes on, then what it is about: "working: audit the website".
//! With many tabs it says which one waits. It is written only when it changes, and the title from
//! before comes back at the end.
const std = @import("std");
const text = @import("text.zig");
const wrap = @import("wrap.zig");

pub const State = enum { start, working, waiting, done, stopped, failed };

/// The title that is there is kept in the terminal's own stack (XTWINOPS 22 and 23). Where it has
/// none, an empty title is its usual one again.
pub const enter = "\x1b[22;2t";
pub const leave = "\x1b]2;\x07\x1b[23;2t";

const most = 60; // columns of what it is about

pub const Title = struct {
    on: bool = false, // there is a terminal that is ours
    state: State = .start,
    folder: [64]u8 = undefined,
    folder_n: usize = 0,
    topic: [256]u8 = undefined, // of the message that is worked on
    topic_n: usize = 0,
    next: [256]u8 = undefined, // of the one that was sent just now: it can be a command that starts no work
    next_n: usize = 0,
    is: [400]u8 = undefined, // as it stands in the terminal
    is_n: usize = 0,

    pub fn in(t: *Title, folder: []const u8) void {
        t.folder_n = clean(&t.folder, folder, 40).len;
    }

    /// The chat that goes on, before it has another message.
    pub fn about(t: *Title, s: []const u8) void {
        t.topic_n = clean(&t.topic, s, most).len;
    }

    /// A message of the user's, as it was typed.
    pub fn heard(t: *Title, s: []const u8) void {
        const l = std.mem.trim(u8, s, " \t\r\n");
        t.next_n = clean(&t.next, std.mem.trimStart(u8, l[0 .. std.mem.indexOfScalar(u8, l, '\n') orelse l.len], "/#* "), most).len;
    }

    pub fn to(t: *Title, s: State) void {
        t.state = s;
        if (s != .working or t.next_n == 0) return;
        const n = t.next[0..t.next_n];
        // ("yes", "go on": it is about the same still)
        if (t.topic_n == 0 or n.len >= 12 or std.mem.count(u8, n, " ") >= 2) {
            @memcpy(t.topic[0..n.len], n);
            t.topic_n = n.len;
        }
        t.next_n = 0;
    }

    /// The conversation is gone: as at the start.
    pub fn over(t: *Title) void {
        t.state = .start;
        t.topic_n = 0;
        t.next_n = 0;
    }

    /// "audit the website", else the folder.
    pub fn what(t: *const Title) []const u8 {
        return if (t.topic_n > 0) t.topic[0..t.topic_n] else t.folder[0..t.folder_n];
    }

    /// What to write to the terminal; null: it stands there already.
    pub fn news(t: *Title, buf: *[420]u8) ?[]const u8 {
        if (!t.on) return null;
        const w = switch (t.state) {
            .start => "zinc",
            .waiting => "waiting for you",
            else => @tagName(t.state),
        };
        const s = std.fmt.bufPrint(buf, "\x1b]2;{s}{s}{s}\x07", .{ w, if (t.what().len > 0) ": " else "", t.what() }) catch return null;
        if (std.mem.eql(u8, s, t.is[0..t.is_n])) return null;
        @memcpy(t.is[0..s.len], s);
        t.is_n = s.len;
        return s;
    }

    /// Another program had the terminal: it is written anew.
    pub fn lost(t: *Title) void {
        t.is_n = 0;
    }
};

/// One line of plain words: whatever a file, a folder or a page put into it, no byte of it ends the
/// title or begins anything else.
pub fn clean(buf: []u8, s: []const u8, width: usize) []const u8 {
    var b: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&b);
    w.print("{f}", .{text.safe(text.completePrefix(s[0..@min(s.len, 900)]))}) catch {};
    var n: usize = 0;
    var o: [1024]u8 = undefined;
    for (text.completePrefix(w.buffered())) |c| {
        const x = if (c < 0x20 or c == 0x7f) ' ' else c;
        if (x == ' ' and (n == 0 or o[n - 1] == ' ')) continue;
        o[n] = x;
        n += 1;
    }
    while (n > 0 and o[n - 1] == ' ') n -= 1;
    var c: [1024]u8 = undefined;
    const r = wrap.truncate(c[0..@min(c.len, buf.len)], o[0..n], width);
    const k = text.completePrefix(r[0..@min(r.len, buf.len)]).len;
    @memcpy(buf[0..k], r[0..k]);
    return buf[0..k];
}

test "title: what goes on and what it is about; short words change nothing, and the same is not written twice" {
    var t: Title = .{ .on = true };
    var b: [420]u8 = undefined;
    const is = std.testing.expectEqualStrings;
    t.in("website");
    try is("\x1b]2;zinc: website\x07", t.news(&b).?);
    t.heard("audit the website\nand be quick");
    try std.testing.expect(t.news(&b) == null); // (nothing began yet)
    t.to(.working);
    try is("\x1b]2;working: audit the website\x07", t.news(&b).?);
    t.to(.working);
    try std.testing.expect(t.news(&b) == null);
    t.to(.waiting);
    try is("\x1b]2;waiting for you: audit the website\x07", t.news(&b).?);
    t.to(.done);
    try is("\x1b]2;done: audit the website\x07", t.news(&b).?);
    t.heard("yes");
    t.to(.working);
    try is("\x1b]2;working: audit the website\x07", t.news(&b).?);
    t.heard("/review the parser");
    t.to(.working);
    t.to(.failed);
    try is("\x1b]2;failed: review the parser\x07", t.news(&b).?);
    t.lost();
    try is("\x1b]2;failed: review the parser\x07", t.news(&b).?);
    t.over();
    try is("\x1b]2;zinc: website\x07", t.news(&b).?);
    t = .{};
    t.to(.working);
    try std.testing.expect(t.news(&b) == null);
}

test "title: no byte of a name or a message ends it or begins another sequence" {
    var t: Title = .{ .on = true };
    var b: [420]u8 = undefined;
    t.in("a\x07b\x1b]0;evil\x07c\x1b[31md\n\te\xff\xc2\x9dx\u{202e}y");
    for ([_][]const u8{ "x\x1b\\\x1b]52;c;ZXZpbA==\x07 run it now", "\x9c\x9d2;odd\x07 more words here", "one\rtwo\x00three\x7f four", &@as([5000]u8, @splat('w')), "日本語日本語日本語日本語日本語日本語日本語日本語日本語日本語日本語日本語日本語日本語日本語日本語日本語日本語日本語日本語日本語日本語", "\u{85}\u{9c} next line, and more" }) |s| {
        t.heard(s);
        t.to(.working);
        const got = t.news(&b).?;
        try std.testing.expect(std.mem.startsWith(u8, got, "\x1b]2;working: ") and got[got.len - 1] == 7);
        const in = got[4 .. got.len - 1];
        try std.testing.expect(std.unicode.utf8ValidateSlice(in) and text.width(in) <= most + "working: ".len);
        for (in, 0..) |c, i| try std.testing.expect(c >= 0x20 and c != 0x7f and !(c == 0xc2 and in[i + 1] < 0xa0));
        try std.testing.expect(std.mem.indexOf(u8, in, "evil") == null);
        t.over();
    }
    const f = t.news(&b).?;
    try std.testing.expect(std.mem.indexOfScalar(u8, f[1 .. f.len - 1], 0x1b) == null and std.mem.indexOfScalar(u8, f[0 .. f.len - 1], 7) == null and std.mem.indexOf(u8, f, "\u{202e}") == null);
}
