//! A bash command as the commands and words in it, for rules.zig: also those inside quotes,
//! $(...), brackets, here-documents and loops. Not a shell: what it cannot follow it says
//! (`odd`), and goes on as well as it can.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Word = struct {
    text: []const u8, // without its quotes; each unknown part is a 0 byte
    unknown: bool = false, // $x, $(...): only the shell will know
    loose: bool = false, // an unknown part or a pattern outside quotes: no word, one or many
    glob: bool = false,
    quoted: bool = false,
    name: []const u8 = "", // all of it is this one variable
    env: bool = false, // a named variable is in it: a login can be in one
};
pub const Set = struct { name: []const u8, value: Word };
pub const File = struct { write: bool, to: Word, add: bool = false }; // add: what is in it stays
pub const Cmd = struct {
    words: []const Word,
    sets: []const Set = &.{}, // X=1 before it, or alone
    files: []const File = &.{}, // < and >
    fed: bool = false, // its input is a pipe, a file or text
    texts: []const []const u8 = &.{}, // the here-documents and <<< texts among that
};
pub const Script = struct { cmds: []const Cmd, odd: ?[]const u8, hidden: bool = false }; // hidden: letters that do not show

pub fn parse(a: Allocator, s: []const u8, home: []const u8) Allocator.Error!Script {
    var out: std.ArrayList(Cmd) = .empty;
    var p: Parser = .{ .a = a, .s = s, .home = home, .out = &out };
    const hidden = for (s, 0..) |ch, i| {
        if ((ch < 0x20 and ch != '\n' and ch != '\t') or ch == 0x7f or (ch == 0xc2 and i + 1 < s.len and @import("../screen/text.zig").c1(s[i + 1]))) break true;
    } else false;
    try p.list(0); // (to bash they are letters like others)
    return .{ .cmds = out.items, .odd = if (hidden) "It holds characters that do not show." else p.odd, .hidden = hidden };
}

const block = "It has a loop, a condition or a block, which this check does not follow.";
const max_depth = 20;
const too_deep = "It is nested too deep to follow.";

const Parser = struct {
    a: Allocator,
    s: []const u8,
    i: usize = 0,
    home: []const u8,
    out: *std.ArrayList(Cmd),
    odd: ?[]const u8 = null,
    depth: usize = 0,
    dollars: usize = 0, // the same for ${...} in ${...}
    docs: std.ArrayList(Doc) = .empty, // here-documents: their text follows the line

    const Doc = struct { end: []const u8, plain: bool, tabs: bool, cmd: ?usize = null }; // cmd: whose input it is
    const Open = struct {
        words: std.ArrayList(Word) = .empty,
        sets: std.ArrayList(Set) = .empty,
        files: std.ArrayList(File) = .empty,
        texts: std.ArrayList([]const u8) = .empty,
        fed: bool = false,
    };

    fn strange(p: *Parser, why: []const u8) void {
        if (p.odd == null) p.odd = why;
    }

    fn peek(p: *const Parser, n: usize) u8 {
        return if (p.i + n < p.s.len) p.s[p.i + n] else 0;
    }

    fn blanks(p: *Parser) void {
        while (p.i < p.s.len) switch (p.s[p.i]) {
            ' ', '\t' => p.i += 1,
            '\\' => if (p.peek(1) == '\n') {
                p.i += 2;
            } else return,
            else => return,
        };
    }

    fn close(p: *Parser, c: *Open, piped: bool) !void {
        if (c.words.items.len + c.sets.items.len + c.files.items.len > 0) {
            for (p.docs.items) |*d| if (d.cmd == null) {
                d.cmd = p.out.items.len;
            };
            try p.out.append(p.a, .{ .words = c.words.items, .sets = c.sets.items, .files = c.files.items, .fed = c.fed, .texts = c.texts.items });
        }
        c.* = .{ .fed = piped };
    }

    /// Commands up to `end` (0: all of the text).
    fn list(p: *Parser, end: u8) Allocator.Error!void {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > max_depth) {
            p.strange(too_deep);
            p.i = p.s.len;
            return;
        }
        const outer = p.docs;
        p.docs = .empty;
        defer p.docs = outer;
        var c: Open = .{};
        while (true) {
            p.blanks();
            if (p.i >= p.s.len) {
                if (end != 0 or p.docs.items.len > 0) p.strange("A bracket or a text in it does not end.");
                return p.close(&c, false);
            }
            switch (p.s[p.i]) {
                '\n' => {
                    p.i += 1;
                    try p.close(&c, false);
                    try p.bodies();
                },
                ';' => {
                    p.i += 1;
                    try p.close(&c, false);
                },
                '&' => if (p.peek(1) == '>') {
                    p.i += 1;
                    try p.redirect(&c);
                } else {
                    p.i += if (p.peek(1) == '&') @as(usize, 2) else 1;
                    try p.close(&c, false);
                },
                '|' => {
                    const two = p.peek(1) == '|';
                    p.i += if (two or p.peek(1) == '&') @as(usize, 2) else 1;
                    try p.close(&c, !two);
                },
                '(' => {
                    p.i += 1;
                    if (c.words.items.len > 0) { // f() {...}
                        p.strange(block);
                        try p.close(&c, false);
                    } else try p.list(')');
                },
                ')' => {
                    p.i += 1;
                    try p.close(&c, false);
                    if (end == ')') {
                        if (p.docs.items.len > 0) p.strange("A text in it does not end.");
                        return;
                    }
                    p.strange(block); // case x in a)
                },
                '#' => while (p.i < p.s.len and p.s[p.i] != '\n') : (p.i += 1) {},
                '<', '>' => try p.redirect(&c),
                else => try p.piece(&c),
            }
        }
    }

    /// One word of a command: a keyword, X=1, or a plain one.
    fn piece(p: *Parser, c: *Open) !void {
        var n = p.i;
        while (n < p.s.len and std.ascii.isDigit(p.s[n])) n += 1;
        if (n > p.i and n < p.s.len and (p.s[n] == '<' or p.s[n] == '>')) { // 2>file
            p.i = n;
            return p.redirect(c);
        }
        const from = p.i;
        if (c.words.items.len == 0) if (p.assigned()) |eq| {
            p.i = eq + 1;
            if (p.peek(0) == '(') p.strange("It fills a list, which this check does not follow.");
            const w: Word = if (p.i < p.s.len and std.mem.indexOfScalar(u8, " \t\n;&|()<>", p.s[p.i]) == null) try p.word() else .{ .text = "" };
            return c.sets.append(p.a, .{ .name = std.mem.trimEnd(u8, std.mem.sliceTo(p.s[from..eq], '['), "+"), .value = w });
        };
        const w = try p.word();
        if (p.i == from) { // nothing it knows
            p.strange("It has a character this check does not follow.");
            p.i += 1;
            return;
        }
        if (c.words.items.len == 0 and !w.quoted and !w.unknown) {
            if (std.mem.eql(u8, w.text, "!")) return;
            for ([_][]const u8{ "if", "then", "elif", "else", "fi", "while", "until", "do", "done", "esac", "{", "}" }) |k| if (std.mem.eql(u8, w.text, k)) return p.strange(block);
            for ([_][]const u8{ "for", "select", "case", "function", "coproc" }) |k| if (std.mem.eql(u8, w.text, k)) p.strange(block);
            if (std.mem.eql(u8, w.text, "[[")) return p.condition();
        }
        try c.words.append(p.a, w);
    }

    /// `[[ ... ]]`: only what runs inside it matters.
    fn condition(p: *Parser) !void {
        p.strange(block);
        while (p.i < p.s.len) {
            if (std.mem.startsWith(u8, p.s[p.i..], "]]")) {
                p.i += 2;
                return;
            }
            const from = p.i;
            _ = try p.word();
            if (p.i == from) p.i += 1;
        }
    }

    /// Where the `=` of NAME=, NAME+= or NAME[x]= stands, if the text here is one.
    fn assigned(p: *const Parser) ?usize {
        var i = p.i;
        if (i >= p.s.len or !(std.ascii.isAlphabetic(p.s[i]) or p.s[i] == '_')) return null;
        while (i < p.s.len and (std.ascii.isAlphanumeric(p.s[i]) or p.s[i] == '_')) i += 1;
        if (i < p.s.len and p.s[i] == '[') {
            while (i < p.s.len and p.s[i] != ']' and p.s[i] != '\n') i += 1;
            i += 1;
        }
        if (i < p.s.len and p.s[i] == '+') i += 1;
        return if (i < p.s.len and p.s[i] == '=') i else null;
    }

    fn redirect(p: *Parser, c: *Open) !void {
        const rest = p.s[p.i..];
        if (std.mem.startsWith(u8, rest, "<(") or std.mem.startsWith(u8, rest, ">(")) {
            p.strange("It hands one command's output to another as a file.");
            p.i += 2;
            try p.list(')');
            return c.words.append(p.a, .{ .text = "\x00", .unknown = true });
        }
        const write = rest[0] == '>';
        var both = false;
        for ([_][]const u8{ "<<<", "<<-", "<<", "<&", "<>", "<", ">>", ">|", ">&", ">" }) |op| if (std.mem.startsWith(u8, rest, op)) {
            p.i += op.len;
            both = op.len == 2 and op[1] == '&';
            if (!write) c.fed = true;
            p.blanks();
            const w = try p.word();
            if (std.mem.eql(u8, op, "<<<")) return c.texts.append(p.a, w.text);
            if (std.mem.startsWith(u8, op, "<<")) return p.docs.append(p.a, .{ .end = w.text, .plain = !w.quoted, .tabs = op.len == 3 });
            if (both and std.mem.trimEnd(u8, w.text, "0123456789-").len == 0) return; // 2>&1
            return c.files.append(p.a, .{ .write = write or op.len == 2, .to = w, .add = std.mem.eql(u8, op, ">>") or std.mem.eql(u8, op, "<>") });
        };
    }

    /// The texts of the here-documents announced on the line that just ended.
    fn bodies(p: *Parser) !void {
        for (p.docs.items) |d| {
            const from = p.i;
            var till = p.s.len;
            while (true) {
                if (p.i >= p.s.len) {
                    p.strange("A text in it does not end.");
                    break;
                }
                const at = p.i;
                const nl = std.mem.indexOfScalarPos(u8, p.s, at, '\n') orelse p.s.len;
                p.i = @min(nl + 1, p.s.len);
                const l = if (d.tabs) std.mem.trimStart(u8, p.s[at..nl], "\t") else p.s[at..nl];
                if (!std.mem.eql(u8, l, d.end)) continue;
                till = at;
                if (d.plain) try p.inner(p.s[from..at], .text);
                break;
            }
            if (d.cmd) |i| p.out.items[i].texts = try std.mem.concat(p.a, []const u8, &.{ p.out.items[i].texts, &.{p.s[from..till]} });
        }
        p.docs.clearRetainingCapacity();
    }

    /// Another text with commands in it: `...`, or a here-document.
    fn inner(p: *Parser, s: []const u8, kind: enum { commands, text }) Allocator.Error!void {
        var q: Parser = .{ .a = p.a, .s = s, .home = p.home, .out = p.out, .depth = p.depth, .dollars = p.dollars };
        if (kind == .commands) try q.list(0) else {
            var t: std.ArrayList(u8) = .empty;
            var w: Word = .{ .text = "" };
            while (q.i < s.len) switch (s[q.i]) {
                '\\' => q.i = @min(q.i + 2, s.len),
                '$' => try q.dollar(&t, &w, true),
                '`' => try q.tick(&t, &w, true),
                else => q.i += 1,
            };
        }
        if (q.odd) |o| p.strange(o);
    }

    fn word(p: *Parser) Allocator.Error!Word {
        var t: std.ArrayList(u8) = .empty;
        var w: Word = .{ .text = "" };
        var open: usize = 0; // braces, outside quotes
        var brace = false; // there was one: bash takes {a},b} as two words
        const from = p.i;
        while (p.i < p.s.len) {
            const ch = p.s[p.i];
            switch (ch) {
                ' ', '\t', '\n', ';', '&', '|', '<', '>', ')' => break,
                '(' => {
                    if (p.i > from and p.s[p.i - 1] != '=') p.strange(block);
                    break;
                },
                '\'' => {
                    const e = std.mem.indexOfScalarPos(u8, p.s, p.i + 1, '\'') orelse {
                        p.strange("A quote in it does not end.");
                        p.i = p.s.len;
                        break;
                    };
                    try t.appendSlice(p.a, p.s[p.i + 1 .. e]);
                    w.quoted = true;
                    p.i = e + 1;
                },
                '"' => {
                    w.quoted = true;
                    try p.double(&t, &w);
                },
                '\\' => {
                    if (p.peek(1) != '\n') {
                        if (p.i + 1 < p.s.len) try t.append(p.a, p.s[p.i + 1]);
                        w.quoted = true;
                    }
                    p.i = @min(p.i + 2, p.s.len);
                },
                '$' => try p.dollar(&t, &w, false),
                '`' => try p.tick(&t, &w, false),
                '~' => if (p.i == from) {
                    p.i += 1;
                    const e = std.mem.indexOfAnyPos(u8, p.s, p.i, "/ \t\n;&|<>()\"'$`\\") orelse p.s.len;
                    if (e == p.i and p.home.len > 0) try t.appendSlice(p.a, p.home) else {
                        try t.append(p.a, 0); // ~somebody
                        w.unknown = true;
                        w.loose = true;
                        p.i = e;
                    }
                } else {
                    try t.append(p.a, ch);
                    p.i += 1;
                },
                '{', '}', ',', '.' => { // {a,b} and {1..9}: many words, also with quoted spaces in them
                    brace = brace or ch == '{';
                    if (ch == '{') open += 1 else if (ch == '}') open -|= 1 else if (if (ch == ',') brace else open > 0 and p.peek(1) == '.') {
                        w.unknown = true;
                        w.loose = true;
                    }
                    try t.append(p.a, ch);
                    p.i += 1;
                },
                '*', '?', '[' => {
                    w.glob = true;
                    w.loose = true;
                    try t.append(p.a, ch);
                    p.i += 1;
                },
                else => {
                    try t.append(p.a, ch);
                    p.i += 1;
                },
            }
        }
        if (!std.mem.eql(u8, t.items, "\x00")) w.name = "";
        w.text = t.items;
        return w;
    }

    fn double(p: *Parser, t: *std.ArrayList(u8), w: *Word) !void {
        p.i += 1;
        while (p.i < p.s.len) switch (p.s[p.i]) {
            '"' => {
                p.i += 1;
                return;
            },
            '\\' => {
                const n = p.peek(1);
                if (std.mem.indexOfScalar(u8, "$`\"\\", n) != null and n != 0) try t.append(p.a, n) else if (n != '\n') try t.appendSlice(p.a, p.s[p.i..@min(p.i + 2, p.s.len)]);
                p.i = @min(p.i + 2, p.s.len);
            },
            '$' => try p.dollar(t, w, true),
            '`' => try p.tick(t, w, true),
            else => |ch| {
                try t.append(p.a, ch);
                p.i += 1;
            },
        };
        p.strange("A quote in it does not end.");
    }

    fn unknown(p: *Parser, t: *std.ArrayList(u8), w: *Word, quoted: bool) !void {
        try t.append(p.a, 0);
        w.unknown = true;
        if (!quoted) w.loose = true;
    }

    fn tick(p: *Parser, t: *std.ArrayList(u8), w: *Word, quoted: bool) !void {
        var in: std.ArrayList(u8) = .empty;
        p.i += 1;
        while (p.i < p.s.len and p.s[p.i] != '`') : (p.i += 1) {
            if (p.s[p.i] == '\\') {
                p.strange("It has quotes inside quotes that this check does not follow.");
                p.i += 1;
            }
            if (p.i < p.s.len) try in.append(p.a, p.s[p.i]);
        }
        if (p.i >= p.s.len) p.strange("A quote in it does not end.");
        p.i = @min(p.i + 1, p.s.len);
        try p.inner(in.items, .commands);
        try p.unknown(t, w, quoted);
    }

    /// $x, ${x...}, $(...), $((...)), $'...'
    fn dollar(p: *Parser, t: *std.ArrayList(u8), w: *Word, quoted: bool) Allocator.Error!void {
        p.dollars += 1; // (${x:-${y:-...}}, and quotes in them)
        defer p.dollars -= 1;
        if (p.dollars > 2 * max_depth) {
            p.strange(too_deep);
            p.i = p.s.len;
            return p.unknown(t, w, quoted);
        }
        const n = p.peek(1);
        p.i += 1;
        if (n == '(') {
            if (p.peek(1) == '(') p.strange("It works out a number, which this check does not follow.");
            p.i += 1;
            try p.list(')');
            return p.unknown(t, w, quoted);
        }
        if (n == '{') {
            p.i += 1;
            const from = p.i;
            while (p.i < p.s.len and p.s[p.i] != '}') switch (p.s[p.i]) {
                '\\' => p.i = @min(p.i + 2, p.s.len),
                '$' => try p.dollar(t, w, quoted),
                '`' => try p.tick(t, w, quoted),
                '"' => try p.double(t, w),
                else => p.i += 1,
            };
            if (p.i >= p.s.len) p.strange("A bracket in it does not end.");
            const in = p.s[from..p.i];
            p.i = @min(p.i + 1, p.s.len);
            return p.variable(t, w, quoted, in);
        }
        if (n == '\'' and !quoted) {
            p.strange("It writes a text in a way this check does not read ($'...').");
            p.i += 1;
            while (p.i < p.s.len and p.s[p.i] != '\'') p.i += if (p.s[p.i] == '\\') @as(usize, 2) else 1;
            p.i = @min(p.i + 1, p.s.len);
            return p.unknown(t, w, false);
        }
        if (n == '"' and !quoted) return; // $"...": a plain one
        if (n != 0 and std.mem.indexOfScalar(u8, "@*#?!$-0123456789", n) != null) {
            p.i += 1;
            return p.variable(t, w, quoted, p.s[p.i - 1 .. p.i]);
        }
        const from = p.i;
        while (p.i < p.s.len and (std.ascii.isAlphanumeric(p.s[p.i]) or p.s[p.i] == '_')) p.i += 1;
        if (p.i == from) return t.append(p.a, '$');
        return p.variable(t, w, quoted, p.s[from..p.i]);
    }

    fn variable(p: *Parser, t: *std.ArrayList(u8), w: *Word, quoted: bool, name: []const u8) !void {
        if (std.mem.eql(u8, name, "HOME") and p.home.len > 0) return t.appendSlice(p.a, p.home);
        if (name.len == 1 and std.mem.indexOfScalar(u8, "?!$#", name[0]) != null) return t.append(p.a, '0'); // a number
        w.env = true;
        if (t.items.len == 0) w.name = name;
        try p.unknown(t, w, quoted and std.mem.indexOfAny(u8, name, "@*") == null); // "$@" is many words
    }
};

test "words: a text stands with the command that gets it" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const s = try parse(ar.allocator(), "cat <<A | sh -s <<-'B' && ls\none $(id)\nA\n\ttwo\n\tB\ntr a b <<< 'three x'\ncat <<C\nfour", "/h");
    var out: std.Io.Writer.Allocating = .init(ar.allocator());
    for (s.cmds) |c| {
        try out.writer.writeAll(c.words[0].text);
        for (c.texts) |t| try out.writer.print("[{s}]", .{t});
        try out.writer.writeByte(' ');
    }
    try std.testing.expectEqualStrings("cat[one $(id)\n] sh[\ttwo\n] ls id tr[three x] cat[four] ", out.written());
}

test "words: commands inside commands, quotes, here-documents" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const T = struct { []const u8, []const u8, bool }; // the text, its commands as "a b;c", odd
    for ([_]T{
        .{ "git push && echo 'a;b' | cat", "git push;echo a;b;cat;", false },
        .{ "r\\m -r\"f\" x # no\nls", "rm -rf x;ls;", false },
        .{ "echo \"$(git reset --hard)\" `rm x`", "git reset --hard;rm x;echo ? ?;", false },
        .{ "(cd a; b) & c", "cd a;b;c;", false },
        .{ "X=1 Y=$(id) make 2>&1 >out", "id;make;", false },
        .{ "cat <<'E' | sh\n$(no)\nE\nls", "cat;sh;ls;", false },
        .{ "cat <<E\n$(yes) it's\nE\nls", "cat;yes;ls;", false },
        .{ "git commit -m \"$(cat <<'E'\na) \"b\nE\n)\"; ls", "cat;git commit -m ?;ls;", false },
        .{ "for f in *.o; do rm $f; done", "for f in *.o;rm ?;", true },
        .{ "f() { rm x; }; f", "f;rm x;f;", true },
        .{ "[[ -n $(rm x) && a > b ]] && ls", "rm x;ls;", true },
        .{ "echo ${x:-$(rm y)} $((1+2))", "rm y;1+2;echo ?? ?;", true },
        .{ "case $x in a) rm b;; esac", "case ? in a;rm b;", true },
        .{ "cd ~/a ~ $HOME/b", "cd /h/a /h /h/b;", false },
        .{ "a 'b", "a ;", true },
        .{ "a $'\\x72m'", "a ?;", true },
        .{ "diff <(rm a) b", "rm a;diff ? b;", true },
        .{ "ls stash@{0} {} {a,b}", "ls stash@{0} {} {a,b};", false },
        .{ "rg {-e\\ a,--pre=x}", "rg {-e a,--pre=x};", false },
    }) |t| {
        const s = try parse(a, t[0], "/h");
        var got: std.ArrayList(u8) = .empty;
        for (s.cmds) |c| {
            if (c.words.len == 0) continue;
            for (c.words, 0..) |w, i| {
                if (i > 0) try got.append(a, ' ');
                for (w.text) |ch| try got.append(a, if (ch == 0) '?' else ch);
            }
            try got.append(a, ';');
        }
        std.testing.expectEqualStrings(t[1], got.items) catch |e| {
            std.debug.print("in: {s}\n", .{t[0]});
            return e;
        };
        try std.testing.expectEqual(t[2], s.odd != null);
    }
    for ([_]struct { []const u8, bool }{ .{ "{a,b}", true }, .{ "{-e\\ a,b}", true }, .{ "{' ',b}", true }, .{ "{1..3}", true }, .{ "{{a},b}", true }, .{ "{a},b}", true }, .{ "x@{0}..x@{1}", false }, .{ "{'a,b'}", false }, .{ "@{0}", false }, .{ "HEAD@{1.day.ago}", false }, .{ "a,b..c", false }, .{ "{}", false } }) |t|
        std.testing.expectEqual(t[1], (try parse(a, t[0], "")).cmds[0].words[0].loose) catch |e| {
            std.debug.print("in: {s}\n", .{t[0]});
            return e;
        };
    const r = try parse(a, "a >x 2>>'y' <z &>w >&v", "");
    try std.testing.expectEqual(@as(usize, 5), r.cmds[0].files.len);
    try std.testing.expect(r.cmds[0].fed and !r.cmds[0].files[2].write and r.cmds[0].files[4].write);
}

test "a command nested without end is told, and does not end the program" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    for ([_][]const u8{ "${x:-", "${x:-\"", "$(", "\"$(", "(", "<(", "[[ " }) |open| {
        _ = ar.reset(.retain_capacity);
        const s = try ar.allocator().alloc(u8, open.len * 50_000);
        for (s, 0..) |*c, i| c.* = open[i % open.len];
        const x = try parse(ar.allocator(), s, "/h");
        errdefer std.debug.print("{s}\n", .{open});
        try std.testing.expect(x.odd != null);
    }
}
