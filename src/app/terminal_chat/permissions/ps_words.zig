//! A PowerShell text as the commands and words in it, for ps_rules.zig: also those in blocks,
//! brackets and "$(...)". Not a shell: `plain` says that nothing stood in it that PowerShell
//! works out first, so that what runs is what can be read here.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Cmd = struct {
    words: []const []const u8, // without quotes and backticks
    fed: bool = false, // its input is a pipe
};
pub const Script = struct { cmds: []const Cmd, plain: bool };

const max_depth = 20;

pub fn parse(a: Allocator, text: []const u8) Allocator.Error!Script {
    var p: Parser = .{ .a = a, .s = try straight(a, text) };
    p.plain = std.mem.eql(u8, p.s, text);
    for (p.s) |c| if ((c < 0x20 and c != '\n' and c != '\r' and c != '\t') or c >= 0x7f) {
        p.plain = false;
    };
    try p.run(0);
    return .{ .cmds = p.out.items, .plain = p.plain };
}

/// PowerShell takes typographic quotes and dashes for the plain ones.
fn straight(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    next: while (i < s.len) {
        for ([_][2][]const u8{ .{ "‘", "'" }, .{ "’", "'" }, .{ "‚", "'" }, .{ "‛", "'" }, .{ "“", "\"" }, .{ "”", "\"" }, .{ "„", "\"" }, .{ "\u{2013}", "-" }, .{ "\u{2014}", "-" }, .{ "\u{2015}", "-" }, .{ "\u{a0}", " " }, .{ "\u{85}", "\n" } }) |x| if (std.mem.startsWith(u8, s[i..], x[0])) {
            try out.appendSlice(a, x[1]);
            i += x[0].len;
            continue :next;
        };
        try out.append(a, s[i]);
        i += 1;
    }
    return out.items;
}

const Parser = struct {
    a: Allocator,
    s: []const u8,
    i: usize = 0,
    plain: bool = true,
    out: std.ArrayList(Cmd) = .empty,
    words: std.ArrayList([]const u8) = .empty,
    w: std.ArrayList(u8) = .empty,
    any: bool = false, // a word has begun, be it an empty one
    fed: bool = false,
    depth: usize = 0,

    fn endWord(p: *Parser) !void {
        if (p.any) try p.words.append(p.a, try p.w.toOwnedSlice(p.a));
        p.any = false;
    }

    fn endCmd(p: *Parser, pipe: bool) !void {
        try p.endWord();
        if (p.words.items.len > 0) try p.out.append(p.a, .{ .words = try p.words.toOwnedSlice(p.a), .fed = p.fed });
        p.fed = pipe;
    }

    fn put(p: *Parser, c: u8) !void {
        p.any = true;
        try p.w.append(p.a, c);
    }

    fn at(p: *const Parser, s: []const u8) bool {
        return std.mem.startsWith(u8, p.s[p.i..], s);
    }

    /// To the end, or to the bracket that closes this one. What stands in brackets is a command of
    /// its own; the one around it goes on after them.
    fn run(p: *Parser, close: u8) Allocator.Error!void {
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            p.i += 1;
            switch (c) {
                ' ', '\t', ',' => try p.endWord(),
                '\n', '\r', ';' => try p.endCmd(false), // (a CR alone ends a line there, too)
                '|' => {
                    const or_ = p.at("|");
                    p.i += @intFromBool(or_);
                    try p.endCmd(!or_);
                },
                '&' => if (p.at("&")) {
                    p.i += 1;
                    try p.endCmd(false);
                } else if (p.any and p.w.items.len > 0 and p.w.items[p.w.items.len - 1] == '>') {
                    try p.put(c); // 2>&1
                } else { // "run this", or "in the background"
                    p.plain = false;
                    try p.endCmd(false);
                },
                '#' => if (!p.any) {
                    p.i = std.mem.indexOfAnyPos(u8, p.s, p.i, "\r\n") orelse p.s.len;
                } else try p.put(c),
                '<' => if (p.at("#")) {
                    p.plain = false;
                    p.i = if (std.mem.indexOfPos(u8, p.s, p.i, "#>")) |e| e + 2 else p.s.len;
                } else try p.put(c),
                '>' => { // (a word of its own, with the number before it and the & behind)
                    if (p.any and std.mem.indexOfNone(u8, p.w.items, "0123456789*>") != null) try p.endWord();
                    p.plain = false;
                    try p.put(c);
                    if (p.at("&1") or p.at("&2")) {
                        p.i += 2;
                        try p.w.appendSlice(p.a, p.s[p.i - 2 .. p.i]);
                        try p.endWord();
                    } else if (!p.at(">")) try p.endWord();
                },
                '`' => {
                    p.plain = false;
                    if (p.i >= p.s.len) continue;
                    const n = p.s[p.i];
                    p.i += 1;
                    if (n == '\r' and p.at("\n")) p.i += 1;
                    if (n != '\n' and n != '\r') try p.put(n);
                },
                '\'' => try p.single(),
                '"' => try p.double(),
                '@' => {
                    if (p.at("'") or p.at("\"")) {
                        try p.here();
                        continue;
                    }
                    p.plain = false;
                    if (!p.at("(") and !p.at("{")) try p.put(c);
                },
                '(', '{' => {
                    p.plain = false;
                    if (p.w.items.len > 0 and std.mem.eql(u8, p.w.items, "$")) p.w.clearRetainingCapacity();
                    if (p.depthOver()) return;
                    try p.inner(if (c == '(') ')' else '}');
                    p.any = p.any or c == '(';
                },
                ')', '}' => {
                    p.plain = false;
                    if (c == close) break;
                    try p.endCmd(false);
                },
                '$' => {
                    p.plain = false;
                    try p.put(c);
                },
                '-' => {
                    if (p.at("-%") and !p.any) { // the rest of the line as it stands
                        p.plain = false;
                        p.i += 2;
                        const e = std.mem.indexOfAnyPos(u8, p.s, p.i, "\r\n") orelse p.s.len;
                        var it = std.mem.tokenizeAny(u8, p.s[p.i..e], " \t\r\"");
                        while (it.next()) |x| try p.words.append(p.a, try p.a.dupe(u8, x));
                        p.i = e;
                    } else try p.put(c);
                },
                else => try p.put(c),
            }
        }
        try p.endCmd(false);
    }

    fn depthOver(p: *Parser) bool {
        if (p.depth < max_depth) return false;
        p.plain = false;
        p.i = p.s.len;
        return true;
    }

    /// What stands in brackets, as commands of its own.
    fn inner(p: *Parser, close: u8) !void {
        var q: Parser = .{ .a = p.a, .s = p.s, .i = p.i, .plain = false, .depth = p.depth + 1 };
        try q.run(close);
        try p.out.appendSlice(p.a, q.out.items);
        p.i = q.i;
    }

    fn single(p: *Parser) !void {
        p.any = true;
        while (p.i < p.s.len) : (p.i += 1) {
            if (p.s[p.i] != '\'') {
                try p.w.append(p.a, p.s[p.i]);
            } else if (p.i + 1 < p.s.len and p.s[p.i + 1] == '\'') {
                p.i += 1;
                try p.w.append(p.a, '\'');
            } else {
                p.i += 1;
                return;
            }
        }
        p.plain = false; // it never ends
    }

    fn double(p: *Parser) !void {
        p.any = true;
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            p.i += 1;
            switch (c) {
                '"' => if (p.at("\"")) {
                    p.i += 1;
                    try p.w.append(p.a, '"');
                } else return,
                '`' => {
                    p.plain = false;
                    if (p.i < p.s.len) try p.w.append(p.a, p.s[p.i]);
                    p.i += 1;
                },
                '$' => {
                    p.plain = false;
                    if (p.at("(")) {
                        p.i += 1;
                        if (p.depthOver()) return;
                        try p.inner(')');
                    } else try p.w.append(p.a, c);
                },
                else => try p.w.append(p.a, c),
            }
        }
        p.plain = false;
    }

    /// @'...'@ and @"..."@: over lines, and ended only by the same at a line's start.
    fn here(p: *Parser) !void {
        p.plain = false;
        p.any = true;
        const q = p.s[p.i];
        p.i += 1;
        const end = [_]u8{ '\n', q, '@' };
        const e = std.mem.indexOfPos(u8, p.s, p.i, &end) orelse p.s.len;
        const body = p.s[p.i..e];
        try p.w.appendSlice(p.a, std.mem.trimStart(u8, body, "\r\n"));
        if (q == '"') {
            var i: usize = 0;
            while (std.mem.indexOfPos(u8, body, i, "$(")) |x| {
                if (p.depthOver()) return;
                var r: Parser = .{ .a = p.a, .s = body, .i = x + 2, .plain = false, .depth = p.depth + 1 };
                try r.run(')');
                try p.out.appendSlice(p.a, r.out.items);
                i = @max(r.i, x + 2);
            }
        }
        p.i = @min(p.s.len, e + end.len);
    }
};

test "ps words: quotes, backticks, blocks, brackets and here-strings" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    // each command's words with "|" between them, the commands with " / "
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "Get-Content src\\a.zig -Tail 40", "Get-Content|src\\a.zig|-Tail|40", true },
        .{ "gc 'a b.txt', \"c d\" | sls 'it''s'; dir", "gc|a b.txt|c d / sls|it's / dir", true },
        .{ "R`emove-It`em `\n x", "Remove-Item|x", false },
        .{ "rm “a b” –Recurse", "rm|a b|-Recurse", false },
        .{ "gci | % { rm $_ -Force }; ls", "gci / rm|$_|-Force / % / ls", false },
        .{ "& \"C:\\W S\\format.com\" D:", "C:\\W S\\format.com|D:", false },
        .{ "echo \"a $(del x) b\" 'c $(del y)'", "del|x / echo|a  b|c $(del y)", false },
        .{ "echo ('r'+'m') x", "r+m / echo||x", false },
        .{ "npm test 2>&1 > out.txt", "npm|test|2>&1|>|out.txt", false },
        .{ "a && b || c", "a / b / c", true },
        .{ "echo a#b # rm x\nls <# rm y #> z", "echo|a#b / ls|z", false },
        .{ "echo a # b\rrm x", "echo|a / rm|x", true },
        .{ "$x = @'\nrm z\n'@\necho $x", "$x|=|rm z / echo|$x", false },
        .{ "icacls --% x /grant \"a b\"", "icacls|x|/grant|a|b", false },
        .{ "if (Test-Path x) { del x } else { ls }", "Test-Path|x / del|x / ls / if||else", false },
        .{ "@\"\n$(del q)\n\"@", "del|q / $(del q)", false },
        .{ "echo 'open", "echo|open", false },
        .{ "", "", true },
    }) |t| {
        const s = try parse(a, t[0]);
        var out: std.ArrayList(u8) = .empty;
        for (s.cmds, 0..) |c, i| {
            if (i > 0) try out.appendSlice(a, " / ");
            try out.appendSlice(a, try std.mem.join(a, "|", c.words));
        }
        std.testing.expectEqualStrings(t[1], out.items) catch |e| {
            std.debug.print("{s}\n", .{t[0]});
            return e;
        };
        try std.testing.expectEqual(t[2], s.plain);
    }
}

test "ps words: nothing makes it hang or crash" {
    var r: std.Random.DefaultPrng = .init(7);
    const bits = [_][]const u8{ "(", ")", "{", "}", "$(", "\"", "'", "@'", "@\"", "`", "\n", "\n'@", "\n\"@", "rm", " ", "|", "&", ";", ">", "2>&1", "--%", "<#", "#>", "#", "\u{201c}", "\u{2019}", "\u{2013}", "$x", "," };
    for (0..3000) |_| {
        var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer ar.deinit();
        var s: std.ArrayList(u8) = .empty;
        for (0..r.random().uintLessThan(usize, 60)) |_| try s.appendSlice(ar.allocator(), bits[r.random().uintLessThan(usize, bits.len)]);
        _ = try parse(ar.allocator(), s.items);
    }
}
