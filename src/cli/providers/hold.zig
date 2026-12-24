//! What is held back from a provider: logins. Three ways, each for what the others miss: a
//! result of a call that names such a file (.env, a key) is not sent at all; the values in the
//! project's own .env files are taken out wherever they show up; and so is text that has the
//! look of a key. The chat itself keeps all of it, for Zinc's own model.
const std = @import("std");
const isSecret = @import("../chat/places.zig").isSecret;
const Allocator = std.mem.Allocator;

pub const mark = "[held back: a login]";

pub const Hold = struct {
    values: []const []const u8 = &.{},

    /// The values worth hiding in the .env files of `root`.
    pub fn of(a: Allocator, io: std.Io, root: []const u8) Hold {
        var out: std.ArrayList([]const u8) = .empty;
        var d = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return .{};
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind != .file and e.kind != .sym_link) continue;
            if (!std.mem.startsWith(u8, e.name, ".env") or !isSecret(e.name)) continue;
            const s = d.readFileAlloc(io, e.name, a, .limited(256 << 10)) catch continue;
            read(a, s, &out) catch break;
        }
        return .{ .values = out.items };
    }

    fn read(a: Allocator, s: []const u8, out: *std.ArrayList([]const u8)) !void {
        var lines = std.mem.splitScalar(u8, s, '\n');
        while (lines.next()) |raw| {
            var l = std.mem.trim(u8, raw, " \t\r");
            if (std.mem.startsWith(u8, l, "export ")) l = l[7..];
            const eq = std.mem.indexOfScalar(u8, l, '=') orelse continue;
            if (l[0] == '#') continue;
            var v = std.mem.trim(u8, l[eq + 1 ..], " \t");
            if (v.len > 1 and (v[0] == '"' or v[0] == '\'')) {
                v = v[1 .. std.mem.indexOfScalarPos(u8, v, 1, v[0]) orelse v.len];
            } else if (std.mem.indexOf(u8, v, " #")) |i| v = std.mem.trimEnd(u8, v[0..i], " \t");
            if (v.len < 6) continue;
            if (telling(l[0..eq]) or std.mem.indexOfScalar(u8, v, '@') != null and std.mem.indexOf(u8, v, "://") != null) try out.append(a, v);
        }
    }

    /// A name whose value is a login.
    fn telling(name: []const u8) bool {
        for ([_][]const u8{ "key", "token", "secret", "pass", "pwd", "credential", "auth", "private", "dsn", "salt", "cookie", "webhook" }) |w| if (std.ascii.findIgnoreCase(name, w) != null) return true;
        return false;
    }

    /// `s` without logins; the same slice when there are none.
    pub fn clean(h: *const Hold, a: Allocator, s: []const u8) Allocator.Error![]const u8 {
        var t = s;
        for (h.values) |v| if (std.mem.indexOf(u8, t, v) != null) {
            t = try std.mem.replaceOwned(u8, a, t, v, mark);
        };
        return shapes(a, t);
    }
};

/// The files with logins that a call names; null: none.
pub fn named(a: Allocator, tool: []const u8, args: []const u8) Allocator.Error!?[]const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, args, .{}) catch return null;
    if (v != .object) return null;
    const o = v.object;
    if (std.mem.eql(u8, tool, "run_command")) return if (o.get("command")) |c| (if (c == .string) inCommand(c.string) else null) else null;
    for ([_][]const u8{ "path", "file", "name" }) |k| if (o.get(k)) |p| if (p == .string and isSecret(lineless(p.string))) return lineless(p.string);
    if (o.get("paths")) |l| if (l == .array) for (l.array.items) |p| if (p == .string and isSecret(lineless(p.string))) return lineless(p.string);
    return null;
}

/// "src/a.zig:40-120" -> "src/a.zig"
fn lineless(p: []const u8) []const u8 {
    const t = std.mem.trim(u8, p, " \t\r\n");
    const i = std.mem.lastIndexOfScalar(u8, t, ':') orelse return t;
    for (t[i + 1 ..]) |c| if (!std.ascii.isDigit(c) and c != '-') return t;
    return t[0..i];
}

/// A word of a command that is such a file.
pub fn inCommand(cmd: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, cmd, " \t\r\n\"'`;|&<>(){}=,@:$");
    while (it.next()) |w| {
        if (w.len < 3 or w[0] == '-') continue;
        // (a word alone, "token" or "password", is far more often a word than a file)
        if (std.mem.indexOfAny(u8, w, "./_") == null and !std.mem.startsWith(u8, w, "id_")) continue;
        if (isSecret(w)) return w;
    }
    return null;
}

/// Lines of a search that come from such a file. A file's name stands alone over its lines, or
/// in front of each.
pub fn search(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    var skip = false;
    var cut = false;
    while (it.next()) |l| {
        const numbered = l.len > 0 and (std.ascii.isDigit(l[0]) or l[0] == ' ' or l[0] == '-' or l[0] == '[');
        if (!numbered) skip = isSecret(l[0 .. std.mem.indexOfScalar(u8, l, ':') orelse l.len]);
        if (skip) {
            cut = true;
            continue;
        }
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, l);
    }
    return if (cut) out.items else s;
}

const Shape = struct { head: []const u8, min: usize };
/// How keys of known services begin, and how much has to follow.
const heads = [_]Shape{
    .{ .head = "sk-", .min = 20 },         .{ .head = "sk_live_", .min = 16 }, .{ .head = "rk_live_", .min = 16 }, .{ .head = "ghp_", .min = 30 },
    .{ .head = "gho_", .min = 30 },        .{ .head = "ghu_", .min = 30 },     .{ .head = "ghs_", .min = 30 },     .{ .head = "ghr_", .min = 30 },
    .{ .head = "github_pat_", .min = 30 }, .{ .head = "glpat-", .min = 16 },   .{ .head = "xoxb-", .min = 20 },    .{ .head = "xoxp-", .min = 20 },
    .{ .head = "xoxa-", .min = 20 },       .{ .head = "xapp-", .min = 20 },    .{ .head = "AKIA", .min = 16 },     .{ .head = "ASIA", .min = 16 },
    .{ .head = "AIza", .min = 30 },        .{ .head = "hf_", .min = 30 },      .{ .head = "npm_", .min = 30 },     .{ .head = "pypi-", .min = 40 },
    .{ .head = "dop_v1_", .min = 40 },     .{ .head = "gsk_", .min = 30 },     .{ .head = "xai-", .min = 30 },     .{ .head = "tskey-", .min = 16 },
    .{ .head = "whsec_", .min = 24 },      .{ .head = "eyJ", .min = 60 },
};

fn inKey(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
}

/// Text that looks like a key, a private key's block, or a password in an address.
fn shapes(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var from: usize = 0; // copied up to here
    var i: usize = 0;
    while (i < s.len) {
        const end = at(s, i) orelse {
            i += 1;
            continue;
        };
        try out.appendSlice(a, s[from..end[0]]);
        try out.appendSlice(a, mark);
        from = end[1];
        i = end[1];
    }
    if (from == 0) return s;
    try out.appendSlice(a, s[from..]);
    return out.items;
}

/// What to hide that begins at `i`: from where to where.
fn at(s: []const u8, i: usize) ?[2]usize {
    const c = s[i];
    if (c == '-' and std.mem.startsWith(u8, s[i..], "-----BEGIN ")) {
        const line = s[i .. std.mem.indexOfScalarPos(u8, s, i, '\n') orelse s.len];
        if (std.mem.indexOf(u8, line, "PRIVATE KEY") == null) return null;
        const e = std.mem.indexOfPos(u8, s, i, "-----END ") orelse return .{ i, s.len };
        return .{ i, std.mem.indexOfScalarPos(u8, s, e, '\n') orelse s.len };
    }
    if (c == ':' and std.mem.startsWith(u8, s[i..], "://")) { // user:password@
        const h = s[i + 3 .. std.mem.indexOfAnyPos(u8, s, i + 3, " \t\r\n/\"'<>`") orelse s.len];
        const sign = std.mem.lastIndexOfScalar(u8, h, '@') orelse return null;
        const colon = std.mem.indexOfScalar(u8, h[0..sign], ':') orelse return null;
        return if (sign > colon + 1 and h[colon + 1] != '$' and h[colon + 1] != '{') .{ i + 3 + colon + 1, i + 3 + sign } else null;
    }
    if (i > 0 and (std.ascii.isAlphanumeric(s[i - 1]) or s[i - 1] == '_' or s[i - 1] == '-')) return null;
    for (heads) |h| {
        if (c != h.head[0] or !std.mem.startsWith(u8, s[i..], h.head)) continue;
        var e = i + h.head.len;
        var digits: usize = 0;
        while (e < s.len and inKey(s[e])) : (e += 1) digits += @intFromBool(std.ascii.isDigit(s[e]) or std.ascii.isUpper(s[e]));
        while (e > i and s[e - 1] == '.') e -= 1;
        // words with dashes ("sk-learn-something-long") have neither digits nor capitals
        if (e - i - h.head.len >= h.min and digits >= 3) return .{ i, e };
    }
    return null;
}

test "hold: keys go, code and words stay" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const h: Hold = .{ .values = &.{"hunter2hunter2"} };
    const k = "sk-or-v1-" ++ "0a1b2c3d4e5f60718293a4b5c6d7e8f9";
    for ([_][2][]const u8{
        .{ "KEY=" ++ k ++ "\nnext", "KEY=" ++ mark ++ "\nnext" },
        .{ "pw is hunter2hunter2.", "pw is " ++ mark ++ "." },
        .{ "postgres://me:s3cret@db/x", "postgres://me:" ++ mark ++ "@db/x" },
        .{ "a\n-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----\nb", "a\n" ++ mark ++ "\nb" },
        .{ "id AKIA" ++ "IOSFODNN7EXAMPLE and", "id " ++ mark ++ " and" },
    }) |x| try std.testing.expectEqualStrings(x[1], try h.clean(a, x[0]));
    for ([_][]const u8{ "pip install sk-learn-contrib-something-long", "https://user@host/x", "git@github.com:a/b.git", "postgres://$U:${PW}@db", "const eyJ = 1;", "-----BEGIN CERTIFICATE-----\nabc", "http://localhost:8080/a@b" }) |x|
        try std.testing.expect((try h.clean(a, x)).ptr == x.ptr);
}

test "hold: calls that name a file with logins" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][2][]const u8{
        .{ "read_file", "{\"path\":\".env\"}" },
        .{ "read_file", "{\"path\":\"deploy/.env.local:1-9\"}" },
        .{ "read_file", "{\"paths\":[\"src/a.zig\",\"certs/x.pem\"]}" },
        .{ "write_file", "{\"path\":\".env\",\"content\":\"A=1\"}" },
        .{ "run_command", "{\"command\":\"cat .env | grep KEY\"}" },
        .{ "run_command", "{\"command\":\"source ./.env && ./run\"}" },
        .{ "run_command", "{\"command\":\"cat ~/.ssh/config\"}" },
    }) |x| try std.testing.expect(try named(a, x[0], x[1]) != null);
    for ([_][2][]const u8{
        .{ "read_file", "{\"path\":\"src/token.zig\"}" },
        .{ "read_file", "{\"path\":\".env.example\"}" },
        .{ "run_command", "{\"command\":\"grep -rn password src\"}" },
        .{ "run_command", "{\"command\":\"zig build test\"}" },
        .{ "search", "{\"pattern\":\"token\"}" },
    }) |x| try std.testing.expect(try named(a, x[0], x[1]) == null);
    try std.testing.expectEqualStrings("src/a.zig\n12: x\n[2 more]", try search(a, "src/a.zig\n12: x\n.env\n1: KEY=1\n[2 more]"));
    try std.testing.expectEqualStrings("src/a.zig:12: x", try search(a, "src/a.zig:12: x\n.env:1: KEY=1"));
}

test "hold: the values of the project's .env files" {
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try t.dir.writeFile(io, .{ .sub_path = ".env", .data = "# API_KEY=commented\nPORT=3000\nexport API_KEY=\"abc def 123\" # x\nMODE=development\nDB=mysql://u:p@h/db\nX_TOKEN=tok_9 # c\n" });
    try t.dir.writeFile(io, .{ .sub_path = ".env.example", .data = "API_KEY=your-key-here\n" });
    const h: Hold = .of(a, io, try t.dir.realPathFileAlloc(io, ".", a));
    try std.testing.expectEqual(@as(usize, 2), h.values.len); // (tok_9 is too short to look for)
    try std.testing.expectEqualStrings("say " ++ mark ++ " in development", try h.clean(a, "say abc def 123 in development"));
}
