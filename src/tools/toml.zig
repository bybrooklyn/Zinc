//! TOML as plugins use it (plugin.toml): tables, dotted and quoted keys, strings, numbers,
//! booleans, arrays, inline tables, comments. No dates, no arrays of tables. It reads into
//! std.json.Value, so the rest of the program treats it like any other settings file.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// Where and why a file does not parse, for the user.
pub const Fault = struct { line: usize = 0, why: []const u8 = "" };

const P = struct {
    a: Allocator,
    s: []const u8,
    i: usize = 0,
    fault: *Fault,

    fn no(p: *P, why: []const u8) error{BadToml} {
        p.fault.* = .{ .line = 1 + std.mem.count(u8, p.s[0..@min(p.i, p.s.len)], "\n"), .why = why };
        return error.BadToml;
    }

    fn at(p: *const P) u8 {
        return if (p.i < p.s.len) p.s[p.i] else 0;
    }

    fn has(p: *const P, t: []const u8) bool {
        return std.mem.startsWith(u8, p.s[@min(p.i, p.s.len)..], t);
    }

    /// Blanks; with `lines` also newlines and comments.
    fn skip(p: *P, lines: bool) void {
        while (p.i < p.s.len) switch (p.s[p.i]) {
            ' ', '\t', '\r' => p.i += 1,
            '\n' => if (lines) {
                p.i += 1;
            } else return,
            '#' => if (lines) {
                p.i = std.mem.indexOfScalarPos(u8, p.s, p.i, '\n') orelse p.s.len;
            } else return,
            else => return,
        };
    }

    fn endOfLine(p: *P) !void {
        p.skip(false);
        if (p.at() == '#') p.i = std.mem.indexOfScalarPos(u8, p.s, p.i, '\n') orelse p.s.len;
        if (p.i < p.s.len and p.s[p.i] != '\n') return p.no("something is left after the value");
    }

    fn key(p: *P) ![]const u8 {
        p.skip(false);
        if (p.at() == '"' or p.at() == '\'') return p.string();
        const from = p.i;
        while (p.i < p.s.len and (std.ascii.isAlphanumeric(p.s[p.i]) or p.s[p.i] == '_' or p.s[p.i] == '-')) p.i += 1;
        if (p.i == from) return p.no("a name is missing");
        return p.s[from..p.i];
    }

    /// a.b."c d": the table that holds the last one, and its name.
    fn path(p: *P, root: *Value) !struct { *Value, []const u8 } {
        var t = root;
        var k = try p.key();
        while (true) {
            p.skip(false);
            if (p.at() != '.') return .{ t, k };
            p.i += 1;
            t = try p.table(t, k);
            k = try p.key();
        }
    }

    fn table(p: *P, t: *Value, k: []const u8) !*Value {
        const g = try t.object.getOrPut(p.a, k);
        if (!g.found_existing) g.value_ptr.* = .{ .object = .empty };
        if (g.value_ptr.* != .object) return p.no("this name is a value already, not a table");
        return g.value_ptr;
    }

    fn string(p: *P) ![]const u8 {
        const q = p.s[p.i];
        const three: [3]u8 = @splat(q);
        const many = p.has(&three);
        p.i += if (many) 3 else 1;
        if (many and p.at() == '\n') p.i += 1;
        var b: std.ArrayList(u8) = .empty;
        while (true) {
            if (p.i >= p.s.len or (!many and p.s[p.i] == '\n')) return p.no("a string has no end");
            if (many and p.has(&three)) {
                p.i += 3;
                return b.items;
            }
            const c = p.s[p.i];
            p.i += 1;
            if (!many and c == q) return b.items;
            if (c != '\\' or q == '\'') {
                try b.append(p.a, c);
                continue;
            }
            const e = p.at();
            p.i += 1;
            switch (e) {
                'n' => try b.append(p.a, '\n'),
                't' => try b.append(p.a, '\t'),
                'r' => try b.append(p.a, '\r'),
                '"', '\\' => try b.append(p.a, e),
                '\n' => p.skip(true), // the line goes on
                'u', 'U' => {
                    const n: usize = if (e == 'u') 4 else 8;
                    const hex = p.s[@min(p.i, p.s.len)..@min(p.i + n, p.s.len)];
                    const cp = std.fmt.parseInt(u21, hex, 16) catch return p.no("a \\u needs hex digits");
                    var u: [4]u8 = undefined;
                    try b.appendSlice(p.a, u[0 .. std.unicode.utf8Encode(cp, &u) catch return p.no("no such character")]);
                    p.i += n;
                },
                else => return p.no("an unknown \\ in a string; use '...' to write it as it is"),
            }
        }
    }

    fn value(p: *P, depth: usize) (error{ BadToml, OutOfMemory })!Value {
        if (depth > 16) return p.no("too deep");
        p.skip(false);
        switch (p.at()) {
            '"', '\'' => return .{ .string = try p.string() },
            '[' => {
                p.i += 1;
                var l: std.json.Array = .init(p.a);
                while (true) {
                    p.skip(true);
                    if (p.at() == ']') break;
                    try l.append(try p.value(depth + 1));
                    p.skip(true);
                    if (p.at() == ',') p.i += 1 else if (p.at() != ']') return p.no("a , or ] is missing in a list");
                }
                p.i += 1;
                return .{ .array = l };
            },
            '{' => {
                p.i += 1;
                var t: Value = .{ .object = .empty };
                while (true) {
                    p.skip(true);
                    if (p.at() == '}') break;
                    try p.pair(&t, depth + 1);
                    p.skip(true);
                    if (p.at() == ',') p.i += 1 else if (p.at() != '}') return p.no("a , or } is missing");
                }
                p.i += 1;
                return t;
            },
            else => {
                const from = p.i;
                while (p.i < p.s.len and std.mem.indexOfScalar(u8, " \t\r\n,]}#", p.s[p.i]) == null) p.i += 1;
                const w = p.s[from..p.i];
                if (std.mem.eql(u8, w, "true")) return .{ .bool = true };
                if (std.mem.eql(u8, w, "false")) return .{ .bool = false };
                if (std.fmt.parseInt(i64, w, 0)) |n| return .{ .integer = n } else |_| {}
                if (w.len > 0 and (std.ascii.isDigit(w[0]) or w[0] == '-' or w[0] == '+')) if (std.fmt.parseFloat(f64, w)) |f| return .{ .float = f } else |_| {};
                p.i = from;
                return p.no("this is no value: text needs \"quotes\"");
            },
        }
    }

    fn pair(p: *P, t: *Value, depth: usize) !void {
        const in, const k = try p.path(t);
        if (p.at() != '=') return p.no("= is missing");
        p.i += 1;
        const v = try p.value(depth);
        const g = try in.object.getOrPut(p.a, k);
        if (g.found_existing) return p.no("this name is there twice");
        g.value_ptr.* = v;
    }
};

/// The file's tables. `a` should be an arena: strings stay in it or in `s`.
pub fn parse(a: Allocator, s: []const u8, fault: *Fault) !Value {
    var root: Value = .{ .object = .empty };
    var p: P = .{ .a = a, .s = s, .fault = fault };
    var now: *Value = &root;
    while (true) {
        p.skip(true);
        if (p.i >= s.len) return root;
        if (p.at() == '[') {
            if (p.has("[[")) return p.no("lists of tables ([[...]]) are not read here");
            p.i += 1;
            const in, const k = try p.path(&root);
            if (p.at() != ']') return p.no("] is missing");
            p.i += 1;
            now = try p.table(in, k);
        } else try p.pair(now, 0);
        try p.endOfLine();
    }
}

test "toml: a plugin's file" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    var f: Fault = .{};
    const v = try parse(ar.allocator(),
        \\# the project
        \\about = "The queue, \"game\" runs"   # and rules
        \\
        \\[instead]
        \\cargo = "tools/cargo-queue.sh"
        \\
        \\[never]
        \\"cargo clean" = 'use `just clean`: C:\x'
        \\
        \\[tools.check]
        \\about = """
        \\Compile one crate. \
        \\   Each error once."""
        \\run = "q check -p {crate}"
        \\args.crate = "which"
        \\timeout = 1_0
        \\
    , &f);
    try std.testing.expectEqual(@as(i64, 10), v.object.get("tools").?.object.get("check").?.object.get("timeout").?.integer);
    try std.testing.expectEqualStrings("Compile one crate. Each error once.", v.object.get("tools").?.object.get("check").?.object.get("about").?.string);
    try std.testing.expectEqualStrings("use `just clean`: C:\\x", v.object.get("never").?.object.get("cargo clean").?.string);
    const ok = try parse(ar.allocator(), "about = \"a \\\"b\\\"\"\n[never]\n\"cargo clean\" = 'C:\\x'\n[tools.check]\nrun=\"\"\"\nx \\\n   y\"\"\"\nargs.crate = \"which\"\nlist = [1, 2.5, # two\n true, {a = \"b\"}]\n[tools.find]\nkeep = \"a.zig\"\n", &f);
    const o = ok.object;
    try std.testing.expectEqualStrings("a \"b\"", o.get("about").?.string);
    try std.testing.expectEqualStrings("C:\\x", o.get("never").?.object.get("cargo clean").?.string);
    const t = o.get("tools").?.object;
    try std.testing.expectEqualStrings("x y", t.get("check").?.object.get("run").?.string);
    try std.testing.expectEqualStrings("which", t.get("check").?.object.get("args").?.object.get("crate").?.string);
    try std.testing.expectEqual(@as(usize, 4), t.get("check").?.object.get("list").?.array.items.len);
    try std.testing.expectEqualStrings("a.zig", t.get("find").?.object.get("keep").?.string);
}

test "toml: what is wrong, and in which line" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    for ([_][]const u8{ "a = 1\nb = nope", "a = \"x", "a = 1\na = 2", "a = 1\n[a]\nb = 1", "[t", "[[x]]", "a = 1 2", "= 1", "a [1]", "a = [1 2]" }, [_]usize{ 2, 1, 2, 2, 1, 1, 1, 1, 1, 1 }) |s, line| {
        var f: Fault = .{};
        try std.testing.expectError(error.BadToml, parse(ar.allocator(), s, &f));
        try std.testing.expectEqual(line, f.line);
        try std.testing.expect(f.why.len > 0);
    }
}
