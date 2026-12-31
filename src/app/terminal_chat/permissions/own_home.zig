//! In the sandbox ~ is a folder of its own, kept for programs' caches. A command that writes to
//! ~/x there ends well, and the user's home has no x. So the model is told, in a line under the
//! result. Only the paths that stand in the command are looked at: nothing is listed.
const std = @import("std");
const places = @import("places.zig");
const Allocator = std.mem.Allocator;

/// Programs keep these for themselves: that they are in there is as it should be.
pub const caches = [_][]const u8{ ".cache", ".npm", ".cargo", ".rustup", ".local", ".bun", ".pnpm-store", ".gradle", ".m2", ".nuget", ".deno", "go", "Library/Caches" };

/// `dir`: that home, as it is out here. `shown`: what the command names of the user's own; the sandbox
/// shows it there when it exists.
/// `since`: when the command began, on the real clock.
pub fn tell(a: Allocator, io: std.Io, cmd: []const u8, dir: []const u8, home: []const u8, shown: []const []const u8, since: i96) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "~/", "$HOME/", "${HOME}/" }) |lead| {
        var i: usize = 0;
        next: while (std.mem.indexOfPos(u8, cmd, i, lead)) |at| {
            i = at + lead.len;
            if (lead[0] == '~' and at > 0 and std.mem.indexOfScalar(u8, " \t\n;&|()<>='\":{,", cmd[at - 1]) == null) continue; // a~/b
            const n = std.mem.indexOfAny(u8, cmd[i..], " \t\n;&|()<>'\"`$*?[{},\\") orelse cmd.len - i;
            const rel = std.mem.trim(u8, cmd[i..][0..n], "/");
            if (rel.len == 0 or std.mem.indexOf(u8, rel, "..") != null) continue;
            for (caches) |c| if (places.within(rel, c)) continue :next;
            for (seen.items) |s| if (std.mem.eql(u8, s, rel)) continue :next;
            const users = try std.fs.path.join(a, &.{ home, rel });
            // the user's own stands there, to read: nothing was written to it
            for (shown) |s| if (places.within(users, s) or places.within(s, users)) {
                if (std.Io.Dir.cwd().access(io, s, .{})) |_| continue :next else |_| {}
            };
            const st = std.Io.Dir.cwd().statFile(io, try std.fs.path.join(a, &.{ dir, rel }), .{ .follow_symlinks = false }) catch continue;
            if (st.ctime.nanoseconds < since - 20 * std.time.ns_per_ms) continue; // from before
            try seen.append(a, rel);
            if (seen.items.len <= 4) try out.print(a, "{s}~/{s}", .{ if (seen.items.len > 1) ", " else "", rel });
        }
    }
    if (seen.items.len == 0) return "";
    return std.fmt.allocPrint(a, "\n[That went to a home of its own, not to the user's: {s}{s}. " ++ @import("../../../agent_tools/shell/shell.zig").as_user ++ "]", .{ out.items, if (seen.items.len > 4) " and more" else "" });
}

test "own_home: what a sandboxed command wrote to ~ is said, and a cache or a file from before is not" {
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "sandbox", "user/shown" }) |d| try t.dir.createDirPath(io, d);
    const dir = try t.dir.realPathFileAlloc(io, "sandbox", a);
    const user = try t.dir.realPathFileAlloc(io, "user", a);
    var own = try t.dir.openDir(io, "sandbox", .{});
    defer own.close(io);
    const t0 = std.Io.Clock.real.now(io).nanoseconds;
    for ([_][]const u8{ "bin", ".npm", "shown" }) |d| try own.createDirPath(io, d);
    for ([_][]const u8{ "bin/tool", ".npm/x", "a", "shown/a" }) |f| try own.writeFile(io, .{ .sub_path = f, .data = "x" });
    const T = struct { []const u8, []const u8 };
    for ([_]T{ // (texts: nothing is started here)
        .{ "cp x ~/bin/tool", "~/bin/tool." },
        .{ "echo x > \"$HOME/a\"; cat ~/a", "~/a." },
        .{ "cp x ~/bin/tool && cp y ${HOME}/a", "~/bin/tool, ~/a." },
        .{ "cat ~/none", "" },
        .{ "npm i --cache ~/.npm/x", "" },
        .{ "git show HEAD~/a", "" },
        .{ "cat ~/shown/a", "" },
        .{ "ls ~/../x", "" },
    }) |x| {
        const s = try tell(a, io, x[0], dir, user, &.{ try std.fs.path.join(a, &.{ user, "shown" }), try std.fs.path.join(a, &.{ user, "a" }) }, t0);
        errdefer std.debug.print("{s}: {s}\n", .{ x[0], s });
        try std.testing.expectEqual(x[1].len > 0, s.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, s, x[1]) != null);
    }
    try std.testing.expectEqualStrings("", try tell(a, io, "cat ~/a", dir, user, &.{}, t0 + 60 * std.time.ns_per_s));
}
