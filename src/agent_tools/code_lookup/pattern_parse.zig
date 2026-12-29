//! A regular expression to a syntax tree. A useful subset: literals, . * + ? {m,n}, [] with
//! ranges and [:alpha:], ^ $, |, groups, \d \w \s \b and their opposites, \n \t \xHH and
//! escaped punctuation. No look-around and no back-references, so a search takes time in
//! proportion to the text. Letters are ASCII; a "." or [^x] takes a whole UTF-8 character.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Set = std.StaticBitSet(256);
pub const Assert = enum { bol, eol, word, nonword };
pub const inf = std.math.maxInt(u32);

pub const Node = union(enum) {
    empty,
    byte: u8,
    set: *const Set,
    cat: []const *const Node,
    alt: []const *const Node,
    rep: struct { sub: *const Node, min: u32, max: u32 },
    assert: Assert,
};

pub const Error = error{ Syntax, OutOfMemory };

const max_len = 4000;
const max_depth = 64;
const max_count = 1000;

/// `a` keeps the tree (an arena). `fold`: letters in classes match in both cases.
pub fn parse(a: Allocator, src: []const u8, fold: bool) Error!*const Node {
    if (src.len > max_len) return error.Syntax;
    var p: P = .{ .a = a, .s = src, .fold = fold };
    const n = try p.alt();
    if (p.i != src.len) return error.Syntax; // a ")" nobody opened
    return n;
}

const P = struct {
    a: Allocator,
    s: []const u8,
    i: usize = 0,
    fold: bool,
    depth: usize = 0,

    fn node(p: *P, n: Node) !*const Node {
        const x = try p.a.create(Node);
        x.* = n;
        return x;
    }

    fn peek(p: *P) ?u8 {
        return if (p.i < p.s.len) p.s[p.i] else null;
    }

    fn alt(p: *P) Error!*const Node {
        var l: std.ArrayList(*const Node) = .empty;
        try l.append(p.a, try p.cat());
        while (p.peek() == '|') {
            p.i += 1;
            try l.append(p.a, try p.cat());
        }
        return if (l.items.len == 1) l.items[0] else p.node(.{ .alt = l.items });
    }

    fn cat(p: *P) Error!*const Node {
        var l: std.ArrayList(*const Node) = .empty;
        while (p.peek()) |c| {
            if (c == '|' or c == ')') break;
            const x = try p.rep();
            if (x.* == .cat) try l.appendSlice(p.a, x.cat) else try l.append(p.a, x);
        }
        return switch (l.items.len) {
            0 => p.node(.empty),
            1 => l.items[0],
            else => p.node(.{ .cat = l.items }),
        };
    }

    fn rep(p: *P) Error!*const Node {
        var x = try p.atom();
        while (p.peek()) |c| {
            var min: u32 = undefined;
            var max: u32 = undefined;
            switch (c) {
                '*' => {
                    min = 0;
                    max = inf;
                },
                '+' => {
                    min = 1;
                    max = inf;
                },
                '?' => {
                    min = 0;
                    max = 1;
                },
                '{' => {
                    const q = p.braces() orelse break;
                    min = q[0];
                    max = q[1];
                },
                else => break,
            }
            p.i += 1;
            if (p.peek() == '?') p.i += 1; // lazy: the same lines match
            x = try p.node(.{ .rep = .{ .sub = x, .min = min, .max = max } });
        }
        return x;
    }

    /// "{m}", "{m,}" or "{m,n}" at i: its bounds, and i is on its "}". Null: it is not one.
    fn braces(p: *P) ?[2]u32 {
        var j = p.i + 1;
        const m = number(p.s, &j) orelse return null;
        var n = m;
        if (j < p.s.len and p.s[j] == ',') {
            j += 1;
            n = number(p.s, &j) orelse inf;
        }
        if (j >= p.s.len or p.s[j] != '}' or m > max_count or (n != inf and (n > max_count or n < m))) return null;
        p.i = j;
        return .{ m, n };
    }

    fn atom(p: *P) Error!*const Node {
        const c = p.s[p.i];
        p.i += 1;
        switch (c) {
            '(' => {
                if (p.peek() == '?') {
                    if (!std.mem.startsWith(u8, p.s[p.i..], "?:")) return error.Syntax;
                    p.i += 2;
                }
                p.depth += 1;
                if (p.depth > max_depth) return error.Syntax;
                const n = try p.alt();
                if (p.peek() != ')') return error.Syntax;
                p.i += 1;
                p.depth -= 1;
                return n;
            },
            '[' => return p.class(),
            '.' => return p.chars(.empty),
            '^' => return p.node(.{ .assert = .bol }),
            '$' => return p.node(.{ .assert = .eol }),
            '*', '+', '?' => return error.Syntax,
            '\\' => return p.escape(),
            else => return p.literal(c),
        }
    }

    /// A byte, or the bytes of one UTF-8 character together (so "é*" repeats the letter).
    fn literal(p: *P, c: u8) !*const Node {
        const n: usize = if (c >= 0xF0) 4 else if (c >= 0xE0) 3 else if (c >= 0xC0) 2 else 1;
        if (n == 1 or p.i + n - 1 > p.s.len) return p.node(.{ .byte = c });
        var l: std.ArrayList(*const Node) = .empty;
        for (p.s[p.i - 1 ..][0..n]) |b| try l.append(p.a, try p.node(.{ .byte = b }));
        p.i += n - 1;
        return p.node(.{ .cat = l.items });
    }

    fn setNode(p: *P, s: Set) !*const Node {
        const x = try p.a.create(Set);
        x.* = s;
        return p.node(.{ .set = x });
    }

    /// One character that is not in `out`: an ASCII one, or a whole multi-byte one.
    fn chars(p: *P, out: Set) !*const Node {
        var s: Set = .empty;
        var b: usize = 0;
        while (b < 0x80) : (b += 1) if (!out.isSet(b) and b != '\n') s.set(b);
        var lead: Set = .empty;
        lead.setRangeValue(.{ .start = 0xC0, .end = 0x100 }, true);
        var cont: Set = .empty;
        cont.setRangeValue(.{ .start = 0x80, .end = 0xC0 }, true);
        const tail = try p.node(.{ .rep = .{ .sub = try p.setNode(cont), .min = 0, .max = 3 } });
        const multi = try p.node(.{ .cat = try p.a.dupe(*const Node, &.{ try p.setNode(lead), tail }) });
        return p.node(.{ .alt = try p.a.dupe(*const Node, &.{ try p.setNode(s), multi }) });
    }

    fn escape(p: *P) Error!*const Node {
        const c = p.peek() orelse return error.Syntax;
        p.i += 1;
        var s: Set = .empty;
        switch (c) {
            'd', 'w', 's' => {
                addClass(&s, c);
                return p.setNode(s);
            },
            'D', 'W', 'S' => {
                addClass(&s, std.ascii.toLower(c));
                return p.chars(s);
            },
            'b' => return p.node(.{ .assert = .word }),
            'B' => return p.node(.{ .assert = .nonword }),
            'A' => return p.node(.{ .assert = .bol }),
            'z' => return p.node(.{ .assert = .eol }),
            'x' => {
                if (p.i + 2 > p.s.len) return error.Syntax;
                const v = std.fmt.parseInt(u8, p.s[p.i..][0..2], 16) catch return error.Syntax;
                p.i += 2;
                return p.node(.{ .byte = v });
            },
            else => if (control(c)) |v| return p.node(.{ .byte = v }),
        }
        if (std.ascii.isAlphanumeric(c)) return error.Syntax;
        return p.literal(c);
    }

    fn class(p: *P) Error!*const Node {
        var s: Set = .empty;
        const neg = p.peek() == '^';
        if (neg) p.i += 1;
        var first = true;
        while (true) : (first = false) {
            const c = p.peek() orelse return error.Syntax;
            p.i += 1;
            if (c == ']' and !first) break;
            var lo = c;
            if (c == '[' and p.peek() == ':') {
                const e = std.mem.indexOfPos(u8, p.s, p.i + 1, ":]") orelse return error.Syntax; // ("[[:]" has none)
                try named(&s, p.s[p.i + 1 .. e]);
                p.i = e + 2;
                continue;
            }
            if (c == '\\') {
                const e = p.peek() orelse return error.Syntax;
                p.i += 1;
                if (std.mem.indexOfScalar(u8, "dws", e) != null) {
                    addClass(&s, e);
                    continue;
                }
                if (std.mem.indexOfScalar(u8, "DWS", e) != null) {
                    var t: Set = .empty;
                    addClass(&t, std.ascii.toLower(e));
                    var b: usize = 0;
                    while (b < 0x80) : (b += 1) if (!t.isSet(b)) s.set(b);
                    continue;
                }
                if (std.ascii.isAlphanumeric(e) and control(e) == null) return error.Syntax;
                lo = control(e) orelse e;
            }
            var hi = lo;
            if (p.peek() == '-' and p.i + 1 < p.s.len and p.s[p.i + 1] != ']') {
                p.i += 1;
                hi = p.s[p.i];
                p.i += 1;
                if (hi == '\\') {
                    const e = p.peek() orelse return error.Syntax;
                    p.i += 1;
                    hi = control(e) orelse e;
                }
                if (hi < lo) return error.Syntax;
            }
            s.setRangeValue(.{ .start = lo, .end = @as(usize, hi) + 1 }, true);
        }
        if (p.fold) {
            var b: u8 = 'a';
            while (b <= 'z') : (b += 1) if (s.isSet(b) or s.isSet(b - 32)) {
                s.set(b);
                s.set(b - 32);
            };
        }
        return if (neg) p.chars(s) else p.setNode(s);
    }
};

fn control(c: u8) ?u8 {
    return switch (c) {
        'n' => '\n',
        't' => '\t',
        'r' => '\r',
        'f' => 0x0c,
        'v' => 0x0b,
        '0' => 0,
        else => null,
    };
}

fn number(s: []const u8, j: *usize) ?u32 {
    const from = j.*;
    while (j.* < s.len and std.ascii.isDigit(s[j.*])) j.* += 1;
    if (j.* == from or j.* - from > 5) return null;
    return std.fmt.parseInt(u32, s[from..j.*], 10) catch null;
}

fn addClass(s: *Set, c: u8) void {
    var b: usize = 0;
    while (b < 0x80) : (b += 1) {
        const x: u8 = @intCast(b);
        const in = switch (c) {
            'd' => std.ascii.isDigit(x),
            'w' => std.ascii.isAlphanumeric(x) or x == '_',
            else => x == ' ' or (x >= 9 and x <= 13),
        };
        if (in) s.set(b);
    }
}

fn named(s: *Set, name: []const u8) !void {
    const Is = enum { alpha, digit, alnum, upper, lower, space, xdigit, punct, word };
    const is = std.meta.stringToEnum(Is, name) orelse return error.Syntax;
    var b: usize = 0;
    while (b < 0x80) : (b += 1) {
        const c: u8 = @intCast(b);
        const in = switch (is) {
            .alpha => std.ascii.isAlphabetic(c),
            .digit => std.ascii.isDigit(c),
            .alnum => std.ascii.isAlphanumeric(c),
            .upper => std.ascii.isUpper(c),
            .lower => std.ascii.isLower(c),
            .space => c == ' ' or (c >= 9 and c <= 13),
            .xdigit => std.ascii.isHex(c),
            .punct => std.ascii.isPrint(c) and !std.ascii.isAlphanumeric(c) and c != ' ',
            .word => std.ascii.isAlphanumeric(c) or c == '_',
        };
        if (in) s.set(b);
    }
}
