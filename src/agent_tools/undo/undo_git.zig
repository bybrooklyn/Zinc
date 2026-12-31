//! The old contents git holds, for /undo (undo_apply.zig). git only reads here: no lock, no hook,
//! nothing fetched from elsewhere, and no program of the repository's outside the sandbox.
const std = @import("std");
const linux = if (@import("builtin").os.tag == .macos) @import("../../operating_systems/mac/mac_linux.zig") else std.os.linux;
const listing = @import("listing.zig");
const git_own = @import("../git/git_own.zig");
const undo_zig = @import("undo.zig");
const Undo = undo_zig.Undo;
const Item = @import("undo_apply.zig").Item;
const Allocator = std.mem.Allocator;

/// The contents of these files, into the pack: `to.file.at`. Without it git had none.
pub fn fetch(u: *Undo, a: Allocator, list: []*Item) !void {
    const r = try listing.Repo.find(a, u.io, u.root) orelse return;
    const env = try git_own.environment(a) orelse return;
    var own: std.ArrayList(*Item) = .empty; // git keeps these in another form: line ends, LFS
    var ask: std.ArrayList(u8) = .empty;
    var paths: std.ArrayList(u8) = .empty;
    for (list) |x| {
        try ask.print(a, "{s}\n", .{x.to.file.oid.?});
        try paths.print(a, "{s}{s}\x00", .{ r.prefix, x.path });
    }
    const filtered = try a.alloc(bool, list.len);
    @memset(filtered, false);
    {
        var g: Git = try .start(u, &env, try git_own.argv(a, r.top, &.{ "check-attr", "-z", "--stdin", "filter", "ident" }), paths.items);
        defer g.end(u);
        const in = g.reader(u, try a.alloc(u8, 64 << 10));
        for (filtered) |*f| for (0..2) |_| { // path, attribute, value
            for (0..2) |_| _ = try in.discardDelimiterInclusive(0);
            const v = try in.takeDelimiterInclusive(0);
            f.* = f.* or !(std.mem.eql(u8, v, "unspecified\x00") or std.mem.eql(u8, v, "unset\x00"));
        };
    }
    var g: Git = try .start(u, &env, try git_own.argv(a, r.top, &.{ "cat-file", "--batch" }), ask.items);
    defer g.end(u);
    const in = g.reader(u, try a.alloc(u8, 64 << 10));
    for (list, filtered) |x, other| { // "<name> blob <size>", the bytes, a line end; or "<name> missing"
        const head = try in.takeDelimiterInclusive('\n');
        const sp = std.mem.lastIndexOfScalar(u8, head, ' ') orelse return error.BadAnswer;
        const n = std.fmt.parseInt(u64, head[sp + 1 .. head.len - 1], 10) catch continue;
        if (other or n != x.to.file.size) {
            try in.discardAll64(n + 1);
            try own.append(a, x);
            continue;
        }
        if (n > undo_zig.max_large) {
            try in.discardAll64(n + 1);
            continue;
        }
        const s = try u.gpa.alloc(u8, @intCast(n));
        defer u.gpa.free(s);
        try in.readSliceAll(s);
        try in.discardAll(1);
        x.to.file.at = u.keep(s) catch continue;
    }
    if (own.items.len > 0) try written(u, a, r, own.items[0..@min(own.items.len, 200)]);
}

/// As git would write these out. The filters for that are programs that the repository names, so
/// they run where a command of the chat runs, and in the project, or its repository to read.
fn written(u: *Undo, a: Allocator, r: listing.Repo, list: []*Item) !void {
    const dir = try std.fmt.allocPrint(a, "{s}/new-{d}-git", .{ u.base, std.c.getpid() }); // (undo.zig `sweep` knows it by its name)
    const tmp = try std.fmt.allocPrint(a, "{s}/tmp", .{dir});
    try @import("../../operating_systems/private.zig").dirPath(u.io, tmp);
    defer std.Io.Dir.cwd().deleteTree(u.io, dir) catch {};
    var cmd: std.ArrayList(u8) = .empty;
    for (list, 0..) |x, i| {
        const path = try std.mem.replaceOwned(u8, a, try std.mem.concat(a, u8, &.{ r.prefix, x.path }), "'", "'\\''");
        try cmd.print(a, "git cat-file --filters --path='{s}' {s} > ${{TMPDIR:-/tmp}}/{d}\n", .{ path, x.to.file.oid.?, i });
    }
    _ = @import("../shell/shell.zig").run(a, u.io, .{
        .root = r.top,
        .look = r.top.len != u.root.len,
        .command = cmd.items,
        .cache = try std.fmt.allocPrint(a, "{s}/home", .{dir}),
        .tmp = tmp,
    }) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return; // no sandbox, no filter: git has no copy then
    };
    const d = std.Io.Dir.cwd().openDir(u.io, tmp, .{}) catch return;
    defer d.close(u.io);
    for (list, 0..) |x, i| {
        var b: [16]u8 = undefined;
        const f = @import("../files/beneath.zig").openRead(u.io, d, std.fmt.bufPrint(&b, "{d}", .{i}) catch unreachable) catch continue;
        defer f.close(u.io);
        if (x.to.file.size > undo_zig.max_large or (f.length(u.io) catch 0) != x.to.file.size) continue;
        const s = try u.gpa.alloc(u8, @intCast(x.to.file.size));
        defer u.gpa.free(s);
        if ((f.readPositionalAll(u.io, s, 0) catch 0) != s.len) continue;
        x.to.file.hash = u.hash(s);
        x.to.file.at = u.keep(s) catch continue;
    }
}

fn nameless() ?std.c.fd_t {
    if (comptime @import("builtin").os.tag == .macos) return linux.nameless();
    const rc = linux.memfd_create("zinc-undo", linux.MFD.CLOEXEC);
    return if (linux.errno(rc) == .SUCCESS) @intCast(rc) else null;
}

const Git = struct {
    child: std.process.Child,
    in: std.Io.File,
    rd: std.Io.File.Reader = undefined,

    fn start(u: *Undo, env: *const std.process.Environ.Map, argv: []const []const u8, input: []const u8) !Git {
        const in: std.Io.File = .{ .handle = nameless() orelse return error.NoMemfd, .flags = .{ .nonblocking = false } }; // no pipe: both sides could wait for each other
        errdefer in.close(u.io);
        try in.writePositionalAll(u.io, input, 0);
        return .{ .in = in, .child = try std.process.spawn(u.io, .{ .argv = argv, .environ_map = env, .stdin = .{ .file = in }, .stdout = .pipe, .stderr = .ignore }) };
    }

    fn reader(g: *Git, u: *Undo, buf: []u8) *std.Io.Reader {
        g.rd = g.child.stdout.?.readerStreaming(u.io, buf);
        return &g.rd.interface;
    }

    fn end(g: *Git, u: *Undo) void {
        g.child.kill(u.io);
        g.in.close(u.io);
    }
};
