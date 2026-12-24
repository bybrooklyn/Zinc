//! The old contents git holds, for /undo (undo_apply.zig). git only reads here: no lock, no hook,
//! nothing fetched from elsewhere.
const std = @import("std");
const linux = if (@import("builtin").os.tag == .macos) @import("../sys/mac_linux.zig") else std.os.linux;
const listing = @import("listing.zig");
const undo_zig = @import("undo.zig");
const Undo = undo_zig.Undo;
const Item = @import("undo_apply.zig").Item;
const Allocator = std.mem.Allocator;

/// The contents of these files, into the pack: `to.file.at`. Without it git had none.
pub fn fetch(u: *Undo, a: Allocator, list: []*Item) !void {
    const r = try listing.Repo.find(a, u.io, u.root) orelse return;
    var env = std.process.Environ.Map.init(a);
    var it = std.c.environ;
    while (it[0]) |kv| : (it += 1) {
        const s = std.mem.span(kv);
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
        if (!std.mem.startsWith(u8, s, "GIT_")) try env.put(s[0..eq], s[eq + 1 ..]);
    }
    try env.put("GIT_NO_LAZY_FETCH", "1");
    try env.put("GIT_OPTIONAL_LOCKS", "0");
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
        var g: Git = try .start(u, &env, &.{ "git", "-C", r.top, "check-attr", "-z", "--stdin", "filter", "ident" }, paths.items);
        defer g.end(u);
        const in = g.reader(u, try a.alloc(u8, 64 << 10));
        for (filtered) |*f| for (0..2) |_| { // path, attribute, value
            for (0..2) |_| _ = try in.discardDelimiterInclusive(0);
            const v = try in.takeDelimiterInclusive(0);
            f.* = f.* or !(std.mem.eql(u8, v, "unspecified\x00") or std.mem.eql(u8, v, "unset\x00"));
        };
    }
    var g: Git = try .start(u, &env, &.{ "git", "-C", r.top, "cat-file", "--batch" }, ask.items);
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
    for (own.items[0..@min(own.items.len, 200)]) |x| { // as git would write it out
        const path = try std.fmt.allocPrint(a, "--path={s}{s}", .{ r.prefix, x.path });
        const o = std.process.run(u.gpa, u.io, .{ .argv = &.{ "git", "-C", r.top, "cat-file", "--filters", path, x.to.file.oid.? }, .environ_map = &env, .stdout_limit = .limited(undo_zig.max_large), .stderr_limit = .limited(1 << 16) }) catch continue;
        defer u.gpa.free(o.stdout);
        defer u.gpa.free(o.stderr);
        if (o.stdout.len != x.to.file.size) continue;
        x.to.file.hash = u.hash(o.stdout);
        x.to.file.at = u.keep(o.stdout) catch continue;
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
