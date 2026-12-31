//! Which other files a change can break: a server looks only at the files it was shown. The names of
//! what the file declares are compared before and after (outline.zig); the files that use one that
//! went, or reads otherwise now, are shown to the server too.
const std = @import("std");
const outline = @import("outline.zig");
const listing = @import("../undo/listing.zig");
const Server = @import("lsp_servers.zig").Server;
const Allocator = std.mem.Allocator;

const most = 6; // files
const max_ms = 400; // of looking
const max_file = 1 << 20;

pub const Edit = struct {
    path: []const u8,
    names: []const []const u8, // declared otherwise now, or no more
    from: u32, // the lines that changed, as they are now
    to: u32,

    /// Whether an error in `p` can come from it, when nothing is known of the time before.
    pub fn touches(e: *const Edit, p: []const u8, line: u32, msg: []const u8, text: []const u8) bool {
        if (std.mem.eql(u8, p, e.path) and line + 1 >= e.from and line <= e.to + 1) return true;
        var it = std.mem.splitScalar(u8, text, '\n');
        var i: u32 = 1;
        const l = while (it.next()) |x| : (i += 1) {
            if (i == line) break x;
        } else "";
        for (e.names) |n| if (has(l, n) or has(msg, n)) return true;
        // (an #include, a use or an import of the file itself)
        const stem = std.fs.path.stem(e.path);
        return !std.mem.eql(u8, p, e.path) and stem.len > 1 and has(l, stem);
    }
};

pub fn edit(a: Allocator, path: []const u8, before: ?[]const u8, after: []const u8) !Edit {
    const old = before orelse "";
    var names: std.ArrayList([]const u8) = .empty;
    if (before != null) {
        const o = try outline.decls(a, path, old);
        if (o) |x| if (try outline.decls(a, path, after)) |y| for (x.all) |d| {
            if (d.kind == .import or d.kind == .trial) continue;
            for (y.all) |e| {
                if (std.mem.eql(u8, d.name, e.name) and std.mem.eql(u8, d.text, e.text)) break;
            } else try add(a, &names, d.name);
        };
        // what it declares in a line that the outline leaves out: a field, a prototype
        var it = std.mem.splitScalar(u8, old, '\n');
        var i: usize = 0;
        while (it.next()) |l| {
            i += 1;
            const t = std.mem.trim(u8, l, " \t\r");
            if (t.len < 3 or (o != null and inFunc(o.?.all, i)) or (o == null and !isHeader(path))) continue;
            var same = std.mem.splitScalar(u8, after, '\n');
            while (same.next()) |m| {
                if (std.mem.eql(u8, l, m)) break;
            } else try declared(a, &names, t);
        }
    }
    var from: u32 = 1;
    var x = std.mem.splitScalar(u8, old, '\n');
    var y = std.mem.splitScalar(u8, after, '\n');
    while (true) : (from += 1) if (!std.mem.eql(u8, x.next() orelse break, y.next() orelse break)) break;
    var to: u32 = @intCast(std.mem.count(u8, after, "\n") + 1);
    var u = std.mem.splitBackwardsScalar(u8, old, '\n');
    var v = std.mem.splitBackwardsScalar(u8, after, '\n');
    while (to > from) : (to -= 1) if (!std.mem.eql(u8, u.next() orelse break, v.next() orelse break)) break;
    return .{ .path = try a.dupe(u8, path), .names = names.items, .from = from, .to = @max(from, to) };
}

fn add(a: Allocator, names: *std.ArrayList([]const u8), n: []const u8) !void {
    if (n.len < 2 or names.items.len >= 40) return;
    for (names.items) |x| if (std.mem.eql(u8, x, n)) return;
    try names.append(a, try a.dupe(u8, n));
}

fn inFunc(all: []const outline.Decl, line: usize) bool {
    for (all) |d| if ((d.kind == .func or d.kind == .trial) and line > d.from and line <= d.to) return true;
    return false;
}

/// The names in such a line: what stands before its type (`count: u32`), its `(` or its end.
fn declared(a: Allocator, names: *std.ArrayList([]const u8), l: []const u8) !void {
    if (std.mem.startsWith(u8, l, "//") or l[0] == '#' or l[0] == '*' or std.mem.startsWith(u8, l, "/*") or std.mem.startsWith(u8, l, "use ") or std.mem.startsWith(u8, l, "import ")) return;
    var i: usize = 0;
    while (i < l.len) {
        if (!part(l[i])) {
            i += 1;
            continue;
        }
        const from = i;
        while (i < l.len and part(l[i])) i += 1;
        if (std.ascii.isDigit(l[from])) continue;
        const next = std.mem.trimStart(u8, l[i..], " ");
        if (next.len == 0 or std.mem.indexOfScalar(u8, "(;:=[,", next[0]) == null) continue;
        return add(a, names, l[from..i]);
    }
}

fn isHeader(path: []const u8) bool {
    return std.mem.startsWith(u8, std.fs.path.extension(path), ".h");
}

/// Files of the server's language in `dir` that use what changed, the likeliest first.
pub fn find(a: Allocator, io: std.Io, dir: []const u8, home: []const u8, s: *const Server, path: []const u8, e: Edit) ![]const []const u8 {
    if (comptime !listing.works) return &.{};
    const stem = std.fs.path.stem(path);
    const header = isHeader(path); // what includes it can break without a name
    if (e.names.len == 0 and !header) return &.{};
    const t0 = now(io);
    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return &.{};
    defer d.close(io);
    const list = listing.take(a, io, d, listing.Repo.find(a, io, dir) catch null, home, .{ .files = 20_000, .ms = max_ms }) catch return &.{};
    const Hit = struct { path: []const u8, n: usize };
    var hits: std.ArrayList(Hit) = .empty;
    for (list.all.items) |x| {
        if (x.kind != .file or x.out != .no or x.size == 0 or x.size > max_file or s.id(x.path) == null) continue;
        if (now(io) - t0 > max_ms) break;
        const p = try std.fs.path.join(a, &.{ dir, x.path });
        if (std.mem.eql(u8, p, path)) continue;
        const text = d.readFileAlloc(io, x.path, std.heap.page_allocator, .limited(max_file + 1)) catch continue;
        defer std.heap.page_allocator.free(text);
        const knows = stem.len > 1 and has(text, stem);
        var n: usize = 0;
        for (e.names) |name| n += @intFromBool(has(text, name));
        if (n == 0 and !(header and knows)) continue;
        try hits.append(a, .{ .path = p, .n = n + if (knows) @as(usize, 100) else 0 });
    }
    std.mem.sort(Hit, hits.items, {}, struct {
        fn first(_: void, x: Hit, y: Hit) bool {
            return if (x.n != y.n) x.n > y.n else std.mem.lessThan(u8, x.path, y.path);
        }
    }.first);
    const out = try a.alloc([]const u8, @min(hits.items.len, most));
    for (out, hits.items[0..out.len]) |*o, h| o.* = h.path;
    return out;
}

fn has(s: []const u8, name: []const u8) bool {
    return at(s, name) != null;
}

/// Where a name stands as a word of its own.
pub fn at(s: []const u8, name: []const u8) ?usize {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, s, from, name)) |i| : (from = i + 1) {
        const end = i + name.len;
        if ((i == 0 or !part(s[i - 1])) and (end == s.len or !part(s[end]))) return i;
    }
    return null;
}

fn part(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn now(io: std.Io) i64 {
    return @import("../shell/shell.zig").ms(io);
}

test "lsp others: the names whose declaration changed, the lines, and what an error elsewhere has to do with them" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const old = "pub fn add(a: i32) i32 {\n    return a;\n}\n\npub fn sub(a: i32) i32 {\n    return -a;\n}\n\npub fn same() void {}\n";
    const new = "pub fn add(a: i32, b: i32) i32 {\n    return a + b;\n}\n\npub fn same() void {}\n";
    const e = try edit(a, "/p/math.zig", old, new);
    try std.testing.expectEqual(@as(usize, 2), e.names.len);
    try std.testing.expectEqualStrings("add", e.names[0]);
    try std.testing.expectEqualStrings("sub", e.names[1]);
    try std.testing.expect(e.from == 1 and e.to == 2);
    const main = "const m = @import(\"math.zig\");\nx = m.add(1);\ny = other(2);\n";
    try std.testing.expect(e.touches("/p/main.zig", 2, "expected 2 arguments", main));
    try std.testing.expect(e.touches("/p/main.zig", 1, "cannot be read", main));
    try std.testing.expect(!e.touches("/p/main.zig", 3, "unknown name 'other'", main));
    try std.testing.expect(e.touches("/p/main.zig", 3, "no member 'sub'", main));
    try std.testing.expect(e.touches("/p/math.zig", 2, "x", new) and !e.touches("/p/math.zig", 9, "x", new));
    const field = try edit(a, "/p/s.rs", "pub struct Item {\n    pub name: String,\n    pub count: u32,\n}\n\nfn f() {\n    let kept = 1;\n    g(kept);\n}\n", "pub struct Item {\n    pub name: String,\n    pub many: u32,\n}\n\nfn f() {\n    let kept = 2;\n    h(kept);\n}\n");
    try std.testing.expectEqual(@as(usize, 1), field.names.len);
    try std.testing.expectEqualStrings("count", field.names[0]);
    const proto = try edit(a, "/p/s.h", "int total(void);\nint kept(void);\n", "int total(int least);\nint kept(void);\n");
    try std.testing.expectEqual(@as(usize, 1), proto.names.len);
    try std.testing.expectEqualStrings("total", proto.names[0]);
    const body = try edit(a, "/p/math.zig", old, "pub fn add(a: i32) i32 {\n    return a + 1;\n}\n\npub fn sub(a: i32) i32 {\n    return -a;\n}\n\npub fn same() void {}\n");
    try std.testing.expect(body.names.len == 0 and body.from == 2 and body.to == 2);
    const made = try edit(a, "/p/x.zig", null, "a\nb\n");
    try std.testing.expect(made.names.len == 0 and made.from == 1 and made.to == 2);
}

test "lsp others: the files that use a changed name, those that name the file first" {
    if (comptime !listing.works) return error.SkipZigTest;
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "src", "node_modules/x" }) |d| try t.dir.createDirPath(io, d);
    for ([_][2][]const u8{
        .{ "src/store.h", "int total(int least);\n" }, .{ "src/a.c", "int x = total(1);\n" },               .{ "src/main.c", "#include \"store.h\"\nint main() { return total(); }\n" },
        .{ "src/b.c", "int subtotal(void);\n" },       .{ "src/only.c", "#include \"store.h\"\nint q;\n" }, .{ "src/n.txt", "total\n" },
        .{ "node_modules/x/y.c", "total()\n" },
    }) |f| try t.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    const top = try t.dir.realPathFileAlloc(io, ".", a);
    const p = try std.fs.path.join(a, &.{ top, "src/store.h" });
    const e = try edit(a, p, "int total(void);\n", "int total(int least);\n");
    const got = try find(a, io, top, "", @import("lsp_servers.zig").of("x.c").?, p, e);
    try std.testing.expectEqual(@as(usize, 3), got.len);
    for (got, [_][]const u8{ "main.c", "only.c", "a.c" }) |x, y| try std.testing.expectEqualStrings(y, std.fs.path.basename(x));
}
