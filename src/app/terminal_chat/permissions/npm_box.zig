//! What an install gets that may reach npm's registry (rules_npm.zig): a HOME of its own, new and
//! empty, a /tmp of its own, and no git. In the sandbox's lasting HOME and in the chat's /tmp any
//! earlier command can have left something that a package manager runs: a tokenHelper in .npmrc
//! or pnpm's auth.ini, a module in ~/.node_modules, another pnpm or yarn for corepack.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const npm = @import("rules_npm.zig");
const private = @import("../../../operating_systems/private.zig");
const Options = @import("../../../agent_tools/shell/shell.zig").Options;
const Allocator = std.mem.Allocator;

pub const Box = struct {
    io: std.Io,
    dir: []const u8,

    /// Changes `o`, whose command is one that rules_npm.installs let through. `beside`: a path
    /// no sandbox sees the neighbours of.
    pub fn into(a: Allocator, io: std.Io, o: *Options, beside: []const u8) !Box {
        var raw: [16]u8 = undefined;
        try io.randomSecure(&raw);
        const name = std.fmt.bytesToHex(raw, .lower);
        const b: Box = .{ .io = io, .dir = try std.fmt.allocPrint(a, "{s}-install-{s}", .{ beside, name }) };
        errdefer b.drop();
        const home = try std.fs.path.join(a, &.{ b.dir, "home" }); // (shell.zig writes a file beside it)
        try private.dirPath(io, home);
        o.command = try npm.alone(a, &name, o.command);
        o.cache = home;
        o.tmp = null;
        o.hide = try gits(a, io);
        return b;
    }

    pub fn drop(b: *const Box) void {
        std.Io.Dir.cwd().deleteTree(b.io, b.dir) catch {};
    }
};

/// Every git on PATH, where it really is: a dependency from a git address would start it, with
/// what a file of the project sets for it (bun reads .env, LD_PRELOAD in it too).
fn gits(a: Allocator, io: std.Io) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, std.mem.span(libc.getenv("PATH") orelse "/usr/bin"), ':');
    next: while (it.next()) |d| {
        if (!std.fs.path.isAbsolute(d)) continue;
        const p = std.Io.Dir.cwd().realPathFileAlloc(io, try std.fs.path.join(a, &.{ d, "git" }), a) catch continue;
        for (out.items) |x| if (std.mem.eql(u8, x, p)) continue :next;
        try out.append(a, p);
    }
    return out.items;
}
