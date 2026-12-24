//! JSON text in both directions, a vector of bytes at a time: a long chat is nearly all strings,
//! and std.json looks at each of their bytes alone. What comes out is std.json's, byte for byte
//! and value for value (the tests compare them); what this does not take, std.json gets.
const std = @import("std");
const Value = std.json.Value;
const Writer = std.Io.Writer;

const N = @max(16, std.simd.suggestVectorLength(u8) orelse 16);
const V = @Vector(N, u8);
const Bits = @Int(.unsigned, N);

/// Which bytes of a string end a plain run: a quote, a backslash, or below a space.
inline fn stops(v: V) Bits {
    const q: Bits = @bitCast(v == @as(V, @splat('"')));
    const b: Bits = @bitCast(v == @as(V, @splat('\\')));
    const c: Bits = @bitCast(v < @as(V, @splat(0x20)));
    return q | b | c;
}

fn stop(c: u8) bool {
    return c == '"' or c == '\\' or c < 0x20;
}

/// The escape of each byte that needs one: its text, and how long that is.
const esc: struct { text: [256][8]u8, len: [256]u8 } = blk: {
    var t: [256][8]u8 = @splat(@splat(0));
    var n: [256]u8 = @splat(0);
    const hex = "0123456789abcdef";
    for (0..0x20) |c| {
        t[c] = "\\u00".* ++ [4]u8{ hex[c >> 4], hex[c & 15], 0, 0 };
        n[c] = 6;
    }
    for ([_][2]u8{ .{ '"', '"' }, .{ '\\', '\\' }, .{ 8, 'b' }, .{ 12, 'f' }, .{ '\n', 'n' }, .{ '\r', 'r' }, .{ '\t', 't' } }) |x| {
        t[x[0]] = [2]u8{ '\\', x[1] } ++ @as([6]u8, @splat(0));
        n[x[0]] = 2;
    }
    break :blk .{ .text = t, .len = n };
};

/// The buffer that a writer has to have here, or grow.
pub const min_buffer = 8 * N;

/// `s`, whole UTF-8, with its escapes and without the quotes.
pub fn chars(w: *Writer, s: []const u8) Writer.Error!void {
    var i: usize = 0;
    while (i < s.len) {
        const out = try w.writableSliceGreedy(min_buffer);
        var o: usize = 0;
        // whole vectors are copied, also where only a part of one counts: what follows writes over the rest
        while (i + 2 * N <= s.len and out.len - o >= min_buffer) : (i += N) {
            const v: V = s[i..][0..N].*;
            var m = stops(v);
            var at: usize = 0;
            while (m != 0) : (m &= m - 1) {
                const k = @ctz(m);
                out[o..][0..N].* = s[i + at ..][0..N].*;
                o += k - at;
                const c = s[i + k];
                out[o..][0..8].* = esc.text[c];
                o += esc.len[c];
                at = k + 1;
            }
            out[o..][0..N].* = s[i + at ..][0..N].*;
            o += N - at;
        }
        if (i + 2 * N > s.len) while (i < s.len and out.len - o >= 8) : (i += 1) {
            const c = s[i];
            if (stop(c)) {
                out[o..][0..8].* = esc.text[c];
                o += esc.len[c];
            } else {
                out[o] = c;
                o += 1;
            }
        };
        w.advance(o);
    }
}

/// `s` as a JSON string (no UTF-8: as std.json has it, a list of numbers).
pub fn string(w: *Writer, s: []const u8) Writer.Error!void {
    if (!std.unicode.utf8ValidateSlice(s)) return std.json.Stringify.value(s, .{}, w);
    try w.writeByte('"');
    try chars(w, s);
    try w.writeByte('"');
}

/// A value as std.json.Stringify.value(v, .{}, w) writes it.
pub fn value(w: *Writer, v: Value) Writer.Error!void {
    switch (v) {
        .string => |s| try string(w, s),
        .array => |l| {
            for (l.items, 0..) |x, i| {
                try w.writeByte(if (i == 0) '[' else ',');
                try value(w, x);
            }
            try w.writeAll(if (l.items.len == 0) "[]" else "]");
        },
        .object => |o| {
            for (o.keys(), o.values(), 0..) |k, x, i| {
                try w.writeByte(if (i == 0) '{' else ',');
                try string(w, k);
                try w.writeByte(':');
                try value(w, x);
            }
            try w.writeAll(if (o.count() == 0) "{}" else "}");
        },
        else => try std.json.Stringify.value(v, .{}, w),
    }
}

/// `value` as a text of its own.
pub fn text(a: std.mem.Allocator, v: Value) error{OutOfMemory}![]const u8 {
    var out: Writer.Allocating = .init(a);
    errdefer out.deinit();
    value(&out.writer, v) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// What std.json.parseFromSliceLeaky(Value, a, s, .{}) gives: nothing of it points into `s`.
pub fn parse(a: std.mem.Allocator, s: []const u8) !Value {
    return read(a, s, false);
}

/// The same for as long as `s` stands: strings without escapes are parts of it.
pub fn view(a: std.mem.Allocator, s: []const u8) !Value {
    return read(a, s, true);
}

fn read(a: std.mem.Allocator, s: []const u8, lent: bool) !Value {
    var p: Parser = .{ .a = a, .s = s, .lent = lent };
    if (p.all()) |v| return v else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    return std.json.parseFromSliceLeaky(Value, a, s, .{});
}

/// Takes only what it is sure of; any doubt is `error.Other`, and std.json reads it again.
const Parser = struct {
    a: std.mem.Allocator,
    s: []const u8,
    lent: bool = false, // strings may point into `s`
    i: usize = 0,
    depth: usize = 0,
    wide: bool = false, // the string being read is more than ASCII

    const Error = error{ Other, OutOfMemory };

    fn all(p: *Parser) Error!Value {
        const v = try p.value();
        p.space();
        return if (p.i == p.s.len) v else error.Other;
    }

    inline fn space(p: *Parser) void {
        while (p.i < p.s.len) : (p.i += 1) switch (p.s[p.i]) {
            ' ', '\t', '\r', '\n' => {},
            else => return,
        };
    }

    /// The next byte that is no space, and past it.
    inline fn next(p: *Parser) Error!u8 {
        p.space();
        if (p.i == p.s.len) return error.Other;
        defer p.i += 1;
        return p.s[p.i];
    }

    fn word(p: *Parser, w: []const u8, v: Value) Error!Value {
        if (!std.mem.startsWith(u8, p.s[p.i - 1 ..], w)) return error.Other;
        p.i += w.len - 1;
        return v;
    }

    fn value(p: *Parser) Error!Value {
        switch (try p.next()) {
            '"' => return .{ .string = try p.quoted() },
            '{' => {
                p.depth += 1;
                defer p.depth -= 1;
                if (p.depth > 200) return error.Other;
                var o: std.json.ObjectMap = .empty;
                var c = try p.next();
                if (c == '}') return .{ .object = o };
                while (true) : (c = try p.next()) {
                    if (c != '"') return error.Other;
                    const k = try p.quoted();
                    if (try p.next() != ':') return error.Other;
                    const v = try p.value();
                    const at = try o.getOrPut(p.a, k);
                    if (at.found_existing) return error.Other;
                    at.value_ptr.* = v;
                    c = try p.next();
                    if (c == '}') return .{ .object = o };
                    if (c != ',') return error.Other;
                }
            },
            '[' => {
                p.depth += 1;
                defer p.depth -= 1;
                if (p.depth > 200) return error.Other;
                var l: std.json.Array = .init(p.a);
                if (try p.next() == ']') return .{ .array = l };
                p.i -= 1;
                while (true) {
                    try l.append(try p.value());
                    const c = try p.next();
                    if (c == ']') return .{ .array = l };
                    if (c != ',') return error.Other;
                }
            },
            '-', '0'...'9' => return p.number(),
            't' => return p.word("true", .{ .bool = true }),
            'f' => return p.word("false", .{ .bool = false }),
            'n' => return p.word("null", .null),
            else => return error.Other,
        }
    }

    /// Whole numbers of up to 18 digits; the others are std.json's.
    fn number(p: *Parser) Error!Value {
        const from = p.i - 1;
        const neg = p.s[from] == '-';
        var i = from + @intFromBool(neg);
        const first = i;
        var n: i64 = 0;
        while (i < p.s.len and std.ascii.isDigit(p.s[i])) : (i += 1) {
            if (i - first == 18) return p.odd(from);
            n = n * 10 + (p.s[i] - '0');
        }
        if (i == first or (p.s[first] == '0' and (i - first > 1 or neg))) return p.odd(from);
        if (i < p.s.len and (p.s[i] == '.' or p.s[i] == 'e' or p.s[i] == 'E')) return p.odd(from);
        p.i = i;
        return .{ .integer = if (neg) -n else n };
    }

    /// A number with a fraction, an exponent, or many digits.
    fn odd(p: *Parser, from: usize) Error!Value {
        var i = from;
        while (i < p.s.len) : (i += 1) switch (p.s[i]) {
            '0'...'9', '-', '+', '.', 'e', 'E' => {},
            else => break,
        };
        const v = std.json.parseFromSliceLeaky(Value, p.a, p.s[from..i], .{}) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Other;
        p.i = i;
        return v;
    }

    /// The end of the plain run that starts at `from`, or the end of the text. A byte past ASCII
    /// in it is noted in `wide`.
    inline fn run(p: *Parser, from: usize) usize {
        var i = from;
        while (i + N <= p.s.len) : (i += N) {
            const v: V = p.s[i..][0..N].*;
            const m = stops(v);
            const high: Bits = @bitCast(v >= @as(V, @splat(0x80)));
            if (m != 0) {
                p.wide = p.wide or high & ((m & -%m) - 1) != 0; // before the stop
                return i + @ctz(m);
            }
            p.wide = p.wide or high != 0;
        }
        while (i < p.s.len and !stop(p.s[i])) : (i += 1) p.wide = p.wide or p.s[i] >= 0x80;
        return i;
    }

    /// A string, `i` behind its first quote. It is the allocator's.
    fn quoted(p: *Parser) Error![]const u8 {
        const from = p.i;
        p.wide = false;
        var i = p.run(from);
        if (i == p.s.len) return error.Other;
        if (p.s[i] == '"') {
            p.i = i + 1;
            const t = try p.whole(p.s[from..i]);
            return if (p.lent) t else p.a.dupe(u8, t);
        }
        // with escapes: it does not get longer than it stands here
        var end = i;
        while (p.s[end] != '"') { // to the quote that ends it
            if (p.s[end] != '\\' or end + 2 >= p.s.len) return error.Other;
            end = p.run(end + 2);
            if (end == p.s.len) return error.Other;
        }
        const out = try p.a.alloc(u8, end - from);
        @memcpy(out[0 .. i - from], p.s[from..i]);
        var o = i - from;
        while (i < end) {
            const c = p.s[i + 1];
            i += 2;
            const plain: u8 = switch (c) {
                '"', '\\', '/' => c,
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                'b' => 8,
                'f' => 12,
                'u' => {
                    const cp, i = try p.code(i, end);
                    o += std.unicode.utf8Encode(cp, out[o..]) catch return error.Other;
                    const to = p.run(i);
                    @memcpy(out[o..][0 .. to - i], p.s[i..to]);
                    o += to - i;
                    i = to;
                    continue;
                },
                else => return error.Other,
            };
            out[o] = plain;
            o += 1;
            const to = p.run(i);
            @memcpy(out[o..][0 .. to - i], p.s[i..to]);
            o += to - i;
            i = to;
        }
        p.i = end + 1;
        const s = try p.whole(out[0..o]);
        return if (p.a.resize(out, o)) s else s;
    }

    /// The character of a \u escape, `i` behind the u; two of them for one above U+FFFF.
    fn code(p: *const Parser, i: usize, end: usize) Error!struct { u21, usize } {
        const hi = try p.hex(i, end);
        if (hi & 0xf800 != 0xd800) return .{ hi, i + 4 };
        if (hi >= 0xdc00 or i + 10 > end or p.s[i + 4] != '\\' or p.s[i + 5] != 'u') return error.Other;
        const lo = try p.hex(i + 6, end);
        if (lo & 0xfc00 != 0xdc00) return error.Other;
        return .{ 0x10000 + ((@as(u21, hi) & 0x3ff) << 10 | (lo & 0x3ff)), i + 10 };
    }

    fn hex(p: *const Parser, i: usize, end: usize) Error!u16 {
        if (i + 4 > end) return error.Other;
        var n: u16 = 0;
        for (p.s[i..][0..4]) |c| n = n << 4 | (std.fmt.charToDigit(c, 16) catch return error.Other);
        return n;
    }

    fn whole(p: *const Parser, s: []const u8) Error![]const u8 {
        return if (!p.wide or std.unicode.utf8ValidateSlice(s)) s else error.Other;
    }
};

fn same(x: Value, y: Value) !void {
    try std.testing.expectEqual(std.meta.activeTag(x), std.meta.activeTag(y));
    switch (x) {
        .array => |l| {
            try std.testing.expectEqual(l.items.len, y.array.items.len);
            for (l.items, y.array.items) |a, b| try same(a, b);
        },
        .object => |o| {
            try std.testing.expectEqual(o.count(), y.object.count());
            for (o.keys(), o.values(), y.object.keys(), y.object.values()) |k, v, kk, vv| {
                try std.testing.expectEqualStrings(k, kk);
                try same(v, vv);
            }
        },
        .string => |s| try std.testing.expectEqualStrings(s, y.string),
        .number_string => |s| try std.testing.expectEqualStrings(s, y.number_string),
        .float => |f| try std.testing.expectEqual(f, y.float),
        inline else => |v, tag| try std.testing.expectEqual(v, @field(y, @tagName(tag))),
    }
}

/// Both read `s`: the same value, or an error from both.
fn both(a: std.mem.Allocator, s: []const u8) !void {
    const want = std.json.parseFromSliceLeaky(Value, a, s, .{});
    const got = (blk: {
        var p: Parser = .{ .a = a, .s = s };
        break :blk p.all();
    });
    if (got) |v| same(v, want catch return error.TookWhatStdRefuses) catch |e| {
        std.debug.print("differs on: {s}\n", .{s});
        return e;
    } else |_| {}
    const v = parse(a, s) catch |e| return std.testing.expectError(e, want);
    try same(v, try want);
    try same(try view(a, s), v);
    var out: Writer.Allocating = .init(a); // and written again
    try value(&out.writer, v);
    try std.testing.expectEqualStrings(try std.json.Stringify.valueAlloc(a, v, .{}), out.written());
}

test "json: strings are written as std.json writes them, at every length and place" {
    const gpa = std.testing.allocator;
    var r: std.Random.DefaultPrng = .init(1);
    const pick = "aZ \"\\\n\t\r\x08\x0c\x00\x1f\x7f/{é日😀";
    var t: std.ArrayList(u8) = .empty;
    defer t.deinit(gpa);
    for (0..3000) |k| {
        t.clearRetainingCapacity();
        const n = r.random().uintLessThan(usize, 400);
        while (t.items.len < n) {
            if (k % 3 != 0 and r.random().uintLessThan(u8, 12) != 0) try t.append(gpa, 'x') else {
                var it = std.unicode.Utf8View.initUnchecked(pick).iterator();
                for (0..r.random().uintLessThan(usize, 17)) |_| _ = it.nextCodepointSlice();
                try t.appendSlice(gpa, it.nextCodepointSlice() orelse "y");
            }
        }
        const want = try std.json.Stringify.valueAlloc(gpa, t.items, .{});
        defer gpa.free(want);
        var out: Writer.Allocating = .init(gpa);
        defer out.deinit();
        try string(&out.writer, t.items);
        try std.testing.expectEqualStrings(want, out.written());
        // and through a buffer that fills up in the middle
        var b: [min_buffer]u8 = undefined;
        var d: Writer.Discarding = .init(&b);
        try string(&d.writer, t.items);
        try std.testing.expectEqual(want.len, d.fullCount());
    }
}

test "json: a text that is no UTF-8 is written as std.json writes it" {
    for ([_][]const u8{ "caf\xe9", "\xff", "\xc3" }) |t| {
        const got = try text(std.testing.allocator, .{ .string = t });
        defer std.testing.allocator.free(got);
        const want = try std.json.Stringify.valueAlloc(std.testing.allocator, t, .{});
        defer std.testing.allocator.free(want);
        try std.testing.expectEqualStrings(want, got);
    }
}

test "json: what is read is what std.json reads, also of broken text" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const texts = [_][]const u8{
        "{\"id\":\"x\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"a b\\n\\\"c\\\" \\u00e9 \\ud83d\\ude00 é\"},\"finish_reason\":null}],\"n\":-12.5e3,\"t\":true}",
        " [ 1 , -0 , 0, 00, 12345678901234567890123, 1e999, 0.1, false, null, \"\", {} , [] ] ",
        "[0,-1,1.0,1E5,999999999999999999,1000000000000000000,-9223372036854775808,-9223372036854775809,1e999]",
        "{\"a\":1,\"a\":2}",
        "\"\\ud83d\"",
        "\"\\udc00x\"",
        "\"\\ud83dx\\ude00\"",
        "\"\\ud83d\\u0041\"",
        "\"a\\/b\\b\\f\\r\\t\\\\\"",
        "\"tab\there\"",
        "\"bad \xff\"",
        "\"\\x\"",
        "\"\\u12g4\"",
        "\"open",
        "\"open\\",
        "\"open\\\"",
        "{\"a\" 1}",
        "{\"a\":1,}",
        "[1,]",
        "[1 2]",
        "{,}",
        "nul",
        "nulls",
        "true false",
        "-",
        "01",
        "1.",
        "",
        " ",
        "[[[]]]",
    };
    for (texts) |t| try both(ar.allocator(), t);
    // each of them broken in many ways
    var r: std.Random.DefaultPrng = .init(7);
    const x = r.random();
    for (0..20_000) |_| {
        const t = texts[x.uintLessThan(usize, texts.len)];
        const m = try ar.allocator().dupe(u8, t);
        for (0..1 + x.uintLessThan(usize, 3)) |_| if (m.len > 0) {
            m[x.uintLessThan(usize, m.len)] = "\"\\{}[],:0u9e.- \n\x01\xc3xn"[x.uintLessThan(usize, 21)];
        };
        try both(ar.allocator(), m[0 .. m.len - x.uintLessThan(usize, @min(m.len, 2) + 1)]);
        _ = ar.reset(.retain_capacity);
    }
}

test "json: long strings with escapes far apart" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for (0..200) |n| {
        const s = try a.alloc(u8, n + 70);
        @memset(s, 'm');
        s[n] = '\n';
        s[n + 69] = '"';
        const t = try std.json.Stringify.valueAlloc(a, .{ .content = s, .more = 1 }, .{});
        try both(a, t);
        try std.testing.expectEqualStrings(s, (try parse(a, t)).object.get("content").?.string);
    }
}
