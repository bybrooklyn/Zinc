//! The clipboard through the terminal: what is asked, and what of the answers counts.
const std = @import("std");
const far_clip = @import("far_clip.zig");
const Clips = far_clip.Clips;
const keys = @import("keys.zig");
const t = std.testing;

/// A terminal's side of it: packets as kitty and Ghostty write them, through the keys' parser.
const Term = struct {
    c: Clips = .{ .gpa = t.allocator, .on = true, .events = true },
    p: keys.Parser = .{},
    typed: std.ArrayList(u8) = .empty,
    last: far_clip.Got = .nothing,

    fn deinit(x: *Term) void {
        x.c.deinit();
        x.typed.deinit(t.allocator);
    }

    fn raw(x: *Term, s: []const u8) !void {
        x.p.clips = &x.c;
        for (s) |b| if (x.p.feed(b)) |k| switch (k) {
            .clip => {
                x.last = x.c.take(1000);
                if (x.last != .nothing) return;
            },
            .char => try x.typed.appendSlice(t.allocator, k.bytes()),
            else => try x.typed.append(t.allocator, '?'),
        };
    }

    fn says(x: *Term, comptime meta: []const u8, args: anytype, load: []const u8) !far_clip.Got {
        x.last = .nothing;
        var w: std.Io.Writer.Allocating = .init(t.allocator);
        defer w.deinit();
        try w.writer.print("\x1b]5522;type=read:" ++ meta, args);
        if (load.len > 0) try w.writer.print(";{b64}", .{load});
        try w.writer.writeAll("\x1b\\");
        try x.raw(w.written());
        return x.last;
    }

    /// The id in a question of ours, and what it asks for.
    fn asked(s: []const u8, want: []const u8) ![]const u8 {
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(s, .lower)});
        try t.expect(std.mem.startsWith(u8, s, "\x1b]5522;type=read:id=z") and std.mem.endsWith(u8, s, "\x1b\\"));
        var b: [64]u8 = undefined;
        const load = s[std.mem.lastIndexOfScalar(u8, s, ';').? + 1 .. s.len - 2];
        try std.base64.standard.Decoder.decode(b[0..try std.base64.standard.Decoder.calcSizeForSlice(load)], load);
        try t.expectEqualStrings(want, b[0..try std.base64.standard.Decoder.calcSizeForSlice(load)]);
        const from = "\x1b]5522;type=read:id=".len;
        return s[from..std.mem.indexOfAnyPos(u8, s, from, ":;").?];
    }
};

test "Ctrl+V asks the terminal what there is, then for the picture, and takes no other answer for it" {
    var x: Term = .{};
    defer x.deinit();
    var b: [16]u8 = undefined;
    const id = try std.fmt.bufPrint(&b, "{s}", .{try Term.asked(x.c.look(0), ".")});
    try t.expect(try x.says("status=OK:id={s}", .{id}, "") == .nothing);
    try t.expect(try x.says("status=DATA:id={s}:mime=Lg==", .{id}, "text/plain text/html image/png\n") == .nothing);
    const q = (try x.says("status=DONE:id={s}", .{id}, "")).send;
    var b2: [16]u8 = undefined;
    const id2 = try std.fmt.bufPrint(&b2, "{s}", .{try Term.asked(q, "image/png")});
    try t.expect(!std.mem.eql(u8, id, id2));
    try t.expect(std.mem.indexOf(u8, q, ":name=WmluYw==;") != null); // "Zinc": the terminal says who asks
    // an old answer, and one before the terminal said yes, are not it
    try t.expect(try x.says("status=DATA:id={s}:mime=aW1hZ2UvcG5n", .{id}, "old") == .nothing);
    try t.expect(try x.says("status=DATA:id={s}:mime=aW1hZ2UvcG5n", .{id2}, "early") == .nothing);
    try t.expect(try x.says("status=OK:id={s}", .{id2}, "") == .nothing);
    // each packet is padded by itself
    try t.expect(try x.says("status=DATA:id={s}:mime=aW1hZ2UvcG5n", .{id2}, "\x89PNG") == .nothing);
    try t.expect(try x.says("status=DATA:id={s}:mime=aW1hZ2UvcG5n", .{id2}, "\r\n\x1a\n!") == .nothing);
    try t.expectEqualStrings("\x89PNG\r\n\x1a\n!", (try x.says("status=DONE:id={s}", .{id2}, "")).picture);
    { // a model that sees none: the terminal is not asked for it
        var y: Term = .{};
        defer y.deinit();
        y.c.sees = false;
        for ([_][]const u8{ "image/png text/plain", "image/png" }, 0..) |k, n| {
            const i = try std.fmt.bufPrint(&b, "{s}", .{try Term.asked(y.c.look(0), ".")});
            _ = try y.says("status=OK:id={s}", .{i}, "");
            _ = try y.says("status=DATA:id={s}:mime=Lg==", .{i}, k);
            const got = try y.says("status=DONE:id={s}", .{i}, "");
            if (n == 0) _ = try Term.asked(got.send, "text/plain") else try t.expect(std.mem.indexOf(u8, got.no, "cannot look at pictures") != null);
        }
    }
    x.c.clear();
    try t.expect(x.c.data.capacity == 0 and x.c.packet.capacity == 0); // nothing of it stays
    try t.expect(try x.says("status=DONE:id={s}", .{id2}, "") == .nothing);
    try t.expectEqualStrings("", x.typed.items);
}

test "a paste of the terminal's own is read with the word that came with it, text before a picture" {
    for ([_]struct { []const u8, []const u8 }{
        .{ "image/png text/plain", "text/plain" }, // (a spreadsheet gives both)
        .{ "text/html image/tiff image/jpeg", "image/jpeg" },
        .{ "text/plain;charset=utf-8 STRING", "text/plain;charset=utf-8" },
    }) |k| {
        var x: Term = .{};
        defer x.deinit();
        try t.expect(try x.says("status=OK:loc=primary:pw=b25jZQ==", .{}, "") == .nothing);
        try t.expect(try x.says("status=DATA:mime=Lg==:pw=b25jZQ==", .{}, k[0]) == .nothing);
        const q = (try x.says("status=DONE:pw=b25jZQ==", .{}, "")).send;
        const id = try Term.asked(q, k[1]);
        try t.expect(std.mem.indexOf(u8, q, ":loc=primary:pw=b25jZQ==:name=UGFzdGUgZXZlbnQ=;") != null); // "Paste event"
        try t.expect(try x.says("status=OK:id={s}", .{id}, "") == .nothing);
        try t.expect(try x.says("status=DATA:id={s}:mime=eA==", .{id}, "hello") == .nothing);
        const got = try x.says("status=DONE:id={s}", .{id}, "");
        try t.expectEqualStrings("hello", if (got == .text) got.text else got.picture);
        try t.expect((got == .text) == std.mem.startsWith(u8, k[1], "text"));
    }
}

test "a clipboard that is refused, empty, broken, too large or silent says so, and a paste comes the old way from then on" {
    const T = struct {
        fn open(x: *Term, pasted: bool) ![]const u8 {
            if (pasted) {
                _ = try x.says("status=OK:pw=b25jZQ==", .{}, "");
                _ = try x.says("status=DATA:mime=Lg==", .{}, "text/plain");
                return Term.asked((try x.says("status=DONE", .{}, "")).send, "text/plain");
            }
            const id = try Term.asked(x.c.look(0), ".");
            var b: [16]u8 = undefined;
            const i = try std.fmt.bufPrint(&b, "{s}", .{id});
            _ = try x.says("status=OK:id={s}", .{i}, "");
            _ = try x.says("status=DATA:id={s}:mime=Lg==", .{i}, "text/plain");
            return Term.asked((try x.says("status=DONE:id={s}", .{i}, "")).send, "text/plain");
        }
        fn no(x: *Term, got: far_clip.Got, word: []const u8) !void {
            try t.expect(got == .no and std.mem.indexOf(u8, got.no, word) != null and x.c.state == .idle and x.c.data.capacity == 0);
        }
    };
    for ([_]bool{ false, true }) |pasted| {
        var x: Term = .{};
        defer x.deinit();
        const again = if (pasted) "once more" else null;
        try T.no(&x, try x.says("status=EPERM:id={s}", .{try T.open(&x, pasted)}, ""), again orelse "does not let");
        try t.expectEqual(!pasted, x.c.events);
        x.c.events = true;
        { // no base64
            const id = try T.open(&x, pasted);
            _ = try x.says("status=OK:id={s}", .{id}, "");
            var b: [120]u8 = undefined;
            x.last = .nothing;
            try x.raw(try std.fmt.bufPrint(&b, "\x1b]5522;type=read:status=DATA:id={s};a$b\x1b\\", .{id}));
            try T.no(&x, x.last, again orelse "cannot be read");
        }
        x.c.events = true;
        { // nothing in it: that is no fault of the terminal
            const id = try T.open(&x, pasted);
            _ = try x.says("status=OK:id={s}", .{id}, "");
            try T.no(&x, try x.says("status=DONE:id={s}", .{id}, ""), "no picture and no text");
            try t.expect(x.c.events);
        }
        _ = try T.open(&x, pasted);
        try t.expect(x.c.late(5_500) == null);
        if (!pasted) try t.expect(x.c.late(100_000) == null); // (the user reads the terminal's question)
        try t.expect(std.mem.indexOf(u8, x.c.late(200_000).?, again orelse "did not send") != null and x.c.state == .idle);
        x.c.events = true;
        { // too large
            const id = try T.open(&x, pasted);
            _ = try x.says("status=OK:id={s}", .{id}, "");
            const load = try t.allocator.alloc(u8, 48_000);
            defer t.allocator.free(load);
            @memset(load, 'x');
            const got = for (0..800) |_| {
                const g = try x.says("status=DATA:id={s}", .{id}, load);
                if (g != .nothing) break g;
            } else return error.TestNoEnd;
            try T.no(&x, got, "at most 32 MB");
            try t.expect(x.c.events);
        }
    }
    // one packet without an end
    var x: Term = .{};
    defer x.deinit();
    _ = x.c.look(0);
    try x.raw("\x1b]5522;type=read:");
    for (0..200_000) |_| try x.raw("a");
    try t.expect(x.c.packet.items.len < 70_000);
    try x.raw("\x1b\\");
    try t.expect(x.last == .no);
}

test "a packet that breaks off takes no key with it, and one that nobody asked for is no text" {
    var x: Term = .{};
    defer x.deinit();
    try x.raw("a\x1b]5522;type=read:status=OK:id=z9\x1b\\b\x1b]5522;type=read:status=DATA:id=z9;aGVsbG8=\x1b\\c");
    try x.raw("\x1b]5522;type=read:status=DA\rd"); // (the line was cut: Enter is Enter)
    try t.expectEqualStrings("abc?d", x.typed.items);
    try t.expect(x.c.state == .idle);
}
