//! What is held back from a provider: logins. Three ways, each for what the others miss: a
//! result of a call that names such a file (.env, a key) is not sent at all; the values in the
//! project's own files of that kind, in all its folders, are taken out wherever they show up,
//! whatever command printed them; and so is text that has the look of a key. The chat itself
//! keeps all of it, for Zinc's own model.
const std = @import("std");
const Stop = @import("../connection/wire.zig").Stop;
const isSecret = @import("../../terminal_chat/permissions/places.zig").isSecret;
const reads = @import("reads.zig");
const Allocator = std.mem.Allocator;

pub const mark = "[held back: a login]";
/// --whole-machine in a container (chat.zig): nothing is held back there.
pub var off: bool = false;
const max_file = 256 << 10;
const max_deep = 64; // folders in each other
const max_entries = 200_000; // of a project's files; the folders nearest to its top come first

pub const Hold = struct {
    values: []const []const u8 = &.{},

    /// The values worth hiding in the files of `root` that hold logins, the longest first.
    pub fn of(a: Allocator, io: std.Io, root: []const u8) Hold {
        var f: Folder = .{ .gpa = a };
        return f.look(a, io, root, max_deep, null) catch .{};
    }

    pub fn these(a: Allocator, values: []const []const u8) !Hold {
        return sorted(try a.dupe([]const u8, values));
    }

    fn sorted(l: [][]const u8) Hold {
        std.mem.sort([]const u8, l, {}, struct {
            fn longer(_: void, x: []const u8, y: []const u8) bool {
                return x.len > y.len;
            }
        }.longer);
        return .{ .values = l };
    }

    /// A file of names and values, logins among them.
    fn holds(name: []const u8) bool {
        if (std.mem.startsWith(u8, name, ".env") or std.mem.endsWith(u8, name, ".env")) {
            for ([_][]const u8{ ".example", ".sample", ".template", ".dist" }) |x| if (std.mem.endsWith(u8, name, x)) return false;
            return true;
        }
        return isSecret(name);
    }

    /// "NAME=value", "name: value" and `"name": "value",`, a line each.
    fn read(a: Allocator, s: []const u8, out: *std.ArrayList([]const u8)) !void {
        var lines = std.mem.splitScalar(u8, s, '\n');
        while (lines.next()) |raw| {
            var l = std.mem.trim(u8, raw, " \t\r,{}");
            if (std.mem.startsWith(u8, l, "export ")) l = l[7..];
            if (std.mem.startsWith(u8, l, "- ")) l = l[2..];
            if (l.len == 0 or l[0] == '#' or l[0] == ';' or std.mem.startsWith(u8, l, "// ")) continue;
            const eq = sign: {
                if (std.mem.indexOfScalar(u8, l, '=')) |i| if (std.mem.indexOfAny(u8, std.mem.trimEnd(u8, l[0..i], " \t"), " \t\"'") == null) break :sign i;
                break :sign std.mem.indexOfScalar(u8, l, ':') orelse continue;
            };
            var v = std.mem.trim(u8, l[eq + 1 ..], " \t");
            if (v.len > 1 and (v[0] == '"' or v[0] == '\'')) {
                v = v[1 .. std.mem.indexOfScalarPos(u8, v, 1, v[0]) orelse v.len];
            } else if (std.mem.indexOf(u8, v, " #")) |i| v = std.mem.trimEnd(u8, v[0..i], " \t");
            const address = std.mem.indexOfScalar(u8, v, '@') != null and std.mem.indexOf(u8, v, "://") != null;
            if (address) if (password(v)) |p| try out.append(a, p);
            if ((telling(l[0..eq]) and !plain(l[0..eq], v)) or (address and v.len >= 12) or random(v)) try out.append(a, v);
        }
    }

    /// Of "scheme://name:password@host".
    fn password(v: []const u8) ?[]const u8 {
        const at_ = std.mem.lastIndexOfScalar(u8, v, '@') orelse return null;
        const from = (std.mem.indexOf(u8, v, "://") orelse return null) + 3;
        if (from >= at_) return null;
        const colon = std.mem.indexOfScalarPos(u8, v, from, ':') orelse return null;
        return if (colon < at_ and at_ - colon > 6) v[colon + 1 .. at_] else null;
    }

    /// No login, whatever its name says ("AUTH_PROVIDER=google", "SSL_KEY=/etc/x.key"): it
    /// would be taken out of half of the code there is.
    fn plain(name: []const u8, v: []const u8) bool {
        if (v.len < 6 or v[0] == '$') return true;
        for (v) |c| {
            if (!std.ascii.isAlphabetic(c)) break;
        } else if (v.len < 8) return true;
        for ([_][]const u8{ "/", "./", "~/" }) |p| if (std.mem.startsWith(u8, v, p)) return true;
        // an address is none by itself, but a webhook's is
        if (std.mem.indexOf(u8, v, "://") != null) return std.ascii.findIgnoreCase(name, "webhook") == null and std.ascii.findIgnoreCase(name, "dsn") == null;
        for ([_][]const u8{ "required", "optional", "changeme", "disabled", "password", "localhost", "production", "development" }) |w| if (std.ascii.eqlIgnoreCase(v, w)) return true;
        return false;
    }

    /// A value made by a machine, under a name that does not say what it is.
    fn random(v: []const u8) bool {
        if (v.len < 16) return false;
        var turns: usize = 0;
        for (v, 0..) |c, i| {
            if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_+/=", c) == null) return false;
            if (i > 0) turns += @intFromBool(std.ascii.isDigit(c) != std.ascii.isDigit(v[i - 1]));
        }
        return turns >= 4;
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

/// A project as it was looked through last. Every request asks for its logins, and a project with
/// its builds in it can have 100,000 folders: one is read again only when something came into it or
/// left it, which its time tells.
pub const Folder = struct {
    gpa: Allocator,
    mu: std.Io.Mutex = .init,
    seen: std.StringHashMapUnmanaged(Seen) = .empty,

    const Seen = struct { at: i96, dirs: []const []const u8 = &.{}, files: []const []const u8 = &.{} };
    /// A change in the same instant as the last look would not show in the time of a folder.
    const fresh_ns = 2 * std.time.ns_per_s;
    /// What installs and builds put there is made of the rest.
    const made = [_][]const u8{ ".git", "node_modules", ".zig-cache", "zig-cache", "zig-out", "target", "__pycache__", ".venv", "venv", ".build", "DerivedData", "Pods", "Carthage", ".gradle", ".next", ".turbo", ".tox", ".mypy_cache", ".pytest_cache" };
    const made_ends = [_][]const u8{ ".xcassets", ".framework", ".xcframework", ".app", ".xcarchive" };

    /// The logins that are there now, down to `deep` folders below `root`. Two at once wait for each
    /// other; `stop` ends both the waiting and the looking.
    pub fn look(f: *Folder, a: Allocator, io: std.Io, root: []const u8, deep: usize, stop: ?Stop) error{ Interrupted, OutOfMemory }!Hold {
        while (!f.mu.tryLock()) {
            if (stop) |s| if (s.now()) return error.Interrupted;
            std.Io.sleep(io, .fromMilliseconds(5), .awake) catch return error.Interrupted;
        }
        defer f.mu.unlock(io);
        const now = std.Io.Clock.real.now(io).nanoseconds;
        var out: std.ArrayList([]const u8) = .empty;
        var dirs: std.ArrayList([]const u8) = .empty; // still to be looked through
        try dirs.append(a, root);
        var left: usize = max_entries;
        var i: usize = 0;
        var level: usize = 0;
        var next: usize = 1; // where the folders one level down begin
        while (i < dirs.items.len and left > 0) : (i += 1) {
            if (i == next) {
                level += 1;
                next = dirs.items.len;
            }
            if (i % 32 == 0) if (stop) |s| if (s.now()) return error.Interrupted;
            const s = try f.one(io, dirs.items[i], i == 0, now) orelse continue;
            left -|= s.dirs.len + s.files.len + 1;
            if (level < deep) try dirs.appendSlice(a, s.dirs);
            for (s.files) |p| {
                const t = std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(max_file)) catch continue;
                if (std.mem.indexOfScalar(u8, t, 0) == null) try Hold.read(a, t, &out);
            }
        }
        return Hold.sorted(out.items);
    }

    fn one(f: *Folder, io: std.Io, dir: []const u8, top: bool, now: i96) !?Seen {
        const st = std.Io.Dir.cwd().statFile(io, dir, .{ .follow_symlinks = top }) catch return null;
        const time = st.mtime.nanoseconds;
        if (f.seen.get(dir)) |s| if (s.at == time) return s;
        var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true, .follow_symlinks = top }) catch return null;
        defer d.close(io);
        var ds: std.ArrayList([]const u8) = .empty;
        var fs: std.ArrayList([]const u8) = .empty;
        var it = d.iterate();
        next: while (it.next(io) catch null) |e| {
            if (e.kind == .directory) {
                for (made) |n| if (std.mem.eql(u8, e.name, n)) continue :next;
                for (made_ends) |n| if (std.mem.endsWith(u8, e.name, n)) continue :next;
                try ds.append(f.gpa, try std.fs.path.join(f.gpa, &.{ dir, e.name }));
            } else if (Hold.holds(e.name)) try fs.append(f.gpa, try std.fs.path.join(f.gpa, &.{ dir, e.name }));
        }
        const s: Seen = .{ .at = if (now - time > fresh_ns) time else 0, .dirs = ds.items, .files = fs.items };
        try f.seen.put(f.gpa, f.seen.getKey(dir) orelse try f.gpa.dupe(u8, dir), s);
        return s;
    }
};

/// The project of this program: looked through once before the first message is written (`ahead`).
var here_ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
var here: Folder = .{ .gpa = here_ar.allocator() };

/// Of a home, or what stands above it, only its own files: it holds all of the user's life, not a project, and
/// a Mac asks them for each of Documents, Desktop and Downloads. (The projects that a chat goes into from
/// there are looked through whole.)
pub fn inProject(a: Allocator, io: std.Io, root: []const u8, stop: ?Stop) error{ Interrupted, OutOfMemory }!Hold {
    return here.look(a, io, root, if (holdsHome(root, @import("../../../config.zig").homeDir())) 0 else max_deep, stop);
}

fn holdsHome(root: []const u8, home: []const u8) bool {
    const r = std.mem.trimEnd(u8, root, "/");
    return std.mem.startsWith(u8, home, r) and (home.len == r.len or home[r.len] == '/');
}

/// Look through it now, beside the chat, on memory of its own: it may outlive the chat.
pub fn ahead(io: std.Io, root: []const u8) void {
    const T = struct {
        fn run(io_: std.Io, r: []const u8) void {
            var ar: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer ar.deinit();
            _ = inProject(ar.allocator(), io_, r, null) catch {};
        }
    };
    const r = std.heap.page_allocator.dupe(u8, root) catch return;
    (std.Thread.spawn(.{}, T.run, .{ io, r }) catch return).detach();
}

test "hold: a folder is read again only when something came into it, and a new login is found; stop ends it" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "src/deep", ".build/x", "Art.xcassets/y" }) |d| try tmp.dir.createDirPath(t.io, d);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/.env", .data = "API_KEY=first-secret-1\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".build/x/.env", .data = "API_KEY=copied-secret-2\n" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var f: Folder = .{ .gpa = a };
    try t.expectEqual(@as(usize, 1), (try f.look(a, t.io, root, max_deep, null)).values.len);
    try t.expectEqual(@as(usize, 3), f.seen.count()); // the project, src and src/deep: nothing of what was built
    // a changed value, and a new file far down
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/.env", .data = "API_KEY=other-secret-3\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/deep/.env.local", .data = "DB_PASSWORD=deep-secret-4444\n" });
    const v = (try f.look(a, t.io, root, max_deep, null)).values;
    try t.expectEqual(@as(usize, 2), v.len);
    try t.expectEqualStrings("deep-secret-4444", v[0]);
    try t.expectEqualStrings("other-secret-3", v[1]);
    const S = struct {
        fn yes(_: *anyopaque) bool {
            return true;
        }
    };
    // one folder down and no further
    try t.expectEqual(@as(usize, 1), (try f.look(a, t.io, root, 1, null)).values.len);
    try t.expect(holdsHome("/home/x", "/home/x") and holdsHome("/home/", "/home/x") and holdsHome("/", "/home/x"));
    try t.expect(!holdsHome("/home/x/data", "/home/x") and !holdsHome("/home/xy", "/home/x") and !holdsHome("/ho", "/home/x"));
    try t.expectError(error.Interrupted, f.look(a, t.io, root, max_deep, .{ .ctx = &f, .f = S.yes }));
}

/// The files with logins that a call names; null: none.
pub fn named(a: Allocator, tool: []const u8, args: []const u8) Allocator.Error!?[]const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, args, .{}) catch return null;
    if (v != .object) return null;
    const o = v.object;
    if (std.mem.eql(u8, tool, "run_command")) return if (o.get("command")) |c| (if (c == .string) try reads.inCommand(a, c.string) else null) else null;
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

/// A pattern that such a file fits: "deploy/.e*", "*.pem". (A star alone does not take the
/// files that begin with a dot, and what it prints is looked through like all the rest.)
pub fn globbed(w: []const u8) bool {
    const base = w[if (std.mem.lastIndexOfScalar(u8, w, '/')) |i| i + 1 else 0..];
    if (std.mem.indexOfAny(u8, base, "*?[") == null) return false;
    var letters: usize = 0; // too few, and it is a regex: ".*", ".[a-z]*"
    var in = false;
    for (base) |c| {
        if (c == '[') in = true;
        letters += @intFromBool(!in and c != '*' and c != '?');
        if (c == ']') in = false;
    }
    if (letters < @as(usize, if (base[0] == '.') 2 else 3)) return false;
    for ([_][]const u8{ ".env", ".env.local", ".env.production", ".netrc", ".npmrc", ".pgpass", "id_rsa", "id_ed25519", "x.pem", "x.key", "credentials" }) |n| if ((n[0] != '.' or base[0] == '.') and fits(base, n)) return true;
    return false;
}

/// "[ab]" stands for any one letter: it is only a guess at what the shell would take.
fn fits(p: []const u8, s: []const u8) bool {
    var i: usize = 0;
    var k: usize = 0;
    var star: ?[2]usize = null; // where to go on when what follows it does not fit
    while (k < s.len) {
        const one = if (i >= p.len) 0 else if (p[i] == '[') (std.mem.indexOfScalarPos(u8, p, i, ']') orelse return false) + 1 - i else @as(usize, @intFromBool(p[i] == '?' or p[i] == s[k]));
        if (i < p.len and p[i] == '*') {
            i += 1;
            star = .{ i, k };
        } else if (one > 0) {
            i += one;
            k += 1;
        } else if (star) |*x| {
            x[1] += 1;
            i = x[0];
            k = x[1];
        } else return false;
    }
    return std.mem.indexOfNone(u8, p[i..], "*") == null;
}

/// Lines of a search that come from such a file. A file's name stands alone over its lines, or
/// in front of each.
pub fn search(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    var skip = false;
    var cut = false;
    while (it.next()) |l| {
        const numbered = l.len > 0 and (std.ascii.isDigit(l[0]) or l[0] == ' ' or l[0] == '-');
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
        // (the name before a password can be the login itself: "https://ghp_...:x-oauth-basic@github.com")
        try out.appendSlice(a, if (end[0] > i) try shapes(a, s[from..end[0]]) else s[from..end[0]]);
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
        .{ "git clone https://ghp_" ++ "0123456789abcdefghijABCDEFGHIJ:x-oauth-basic@github.com/a/b", "git clone https://" ++ mark ++ ":" ++ mark ++ "@github.com/a/b" },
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
        .{ "run_command", "{\"command\":\"cat deploy/.e*\"}" },
        .{ "run_command", "{\"command\":\"head certs/*.pem\"}" },
        .{ "run_command", "{\"command\":\"cat .en[v] .??v\"}" },
    }) |x| try std.testing.expect(try named(a, x[0], x[1]) != null);
    for ([_][2][]const u8{
        .{ "read_file", "{\"path\":\"src/token.zig\"}" },
        .{ "read_file", "{\"path\":\".env.example\"}" },
        .{ "run_command", "{\"command\":\"grep -rn password src\"}" },
        .{ "run_command", "{\"command\":\"zig build test\"}" },
        .{ "run_command", "{\"command\":\"wc -l src/*.zig docs/*\"}" },
        .{ "run_command", "{\"command\":\"grep -rn 'fn .*(' src | sed 's/.*://' && grep '.[a-z]*' x\"}" },
        .{ "run_command", "{\"command\":\"cat .github/workflows/*.yml *.json *.local\"}" },
        .{ "run_command", "{\"command\":\"echo .**********************************************************q\"}" },
        .{ "search", "{\"pattern\":\"token\"}" },
    }) |x| try std.testing.expect(try named(a, x[0], x[1]) == null);
    try std.testing.expectEqualStrings("src/a.zig\n12: x\n[2 more]", try search(a, "src/a.zig\n12: x\n.env\n1: KEY=1\n[2 more]"));
    try std.testing.expectEqualStrings("src/a.zig:12: x", try search(a, "src/a.zig:12: x\n.env:1: KEY=1"));
}

test "hold: the values of the project's files with logins, in every folder and however printed" {
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try t.dir.createDirPath(io, "deploy/prod");
    try t.dir.createDirPath(io, "node_modules/x");
    for ([_][2][]const u8{
        .{ ".env", "# API_KEY=commented\nPORT=3000\nexport API_KEY=\"abc def 123\" # x\nMODE=development\nDB=mysql://u:pass-9@h/db\nX_TOKEN=tok_9 # c\nSECRET=changeme\nAUTH_PROVIDER=google\nAUTH_URL=http://localhost:3000\nSSL_KEY=/etc/ssl/x\n" },
        .{ ".npmrc", "//registry.npmjs.org/:_authToken=from-the-npmrc\n" },
        .{ ".env.example", "API_KEY=your-key-here\n" },
        .{ "deploy/.env", "DB_PASSWORD=correcthorsebattery\nSTRIPE=a1b2c3d4e5f6a7b8\nIMAGE=registry/app:1.2.3\n" },
        .{ "deploy/prod/prod.env", "SMTP_PASS=in-a-subfolder\n" },
        .{ "deploy/secrets.yml", "db:\n  password: from-the-yaml\n" },
        .{ "deploy/credentials.json", "{\n  \"client_secret\": \"from-the-json\",\n  \"type\": \"service_account\"\n}\n" },
        .{ "node_modules/x/.env", "A_KEY=somebody-elses\n" },
    }) |f| try t.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    const h: Hold = .of(a, io, try t.dir.realPathFileAlloc(io, ".", a));
    for ([_][2][]const u8{
        .{ "say abc def 123 in development on 3000", "say " ++ mark ++ " in development on 3000" }, // (tok_9 is too short to look for)
        .{ "DB_PASSWORD=correcthorsebattery", "DB_PASSWORD=" ++ mark }, // cat deploy/.e*, grep -rn . deploy, docker compose config
        .{ "stripe a1b2c3d4e5f6a7b8, registry/app:1.2.3", "stripe " ++ mark ++ ", registry/app:1.2.3" },
        .{ "mysql -ppass-9", "mysql -p" ++ mark },
        .{ "google http://localhost:3000 /etc/ssl/x from-the-npmrc", "google http://localhost:3000 /etc/ssl/x " ++ mark },
        .{ "in-a-subfolder from-the-yaml from-the-json service_account", mark ++ " " ++ mark ++ " " ++ mark ++ " service_account" },
        .{ "changeme your-key-here somebody-elses", "changeme your-key-here somebody-elses" },
    }) |x| try std.testing.expectEqualStrings(x[1], try h.clean(a, x[0]));
}
