//! `zn sandbox-check`: tries to break each rule of the sandbox that zinc's commands run in, with
//! files it makes for that and takes away again (agent_tools/sandbox/sandbox_try.zig), and says what held.
const std = @import("std");
const shell = @import("../../../agent_tools/shell/shell.zig");
const try_zig = @import("../../../agent_tools/sandbox/sandbox_try.zig");

pub fn run(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    if (args.len > 0) {
        try out.writeAll("usage: zn sandbox-check\n\n  Tries to break each rule of the sandbox that zinc's commands run in, in a folder made for\n  it, and says what held. It takes some seconds and touches nothing of yours.\n");
        return @intFromBool(!std.mem.eql(u8, args[0], "--help") and !std.mem.eql(u8, args[0], "-h"));
    }
    var s: Said = .{ .out = out };
    const good = try_zig.all(gpa, io, &s, Said.line) catch |e| {
        const why: ?[]const u8 = if (@import("builtin").os.tag == .windows) @import("../../../agent_tools/shell/shell_win.zig").too_old else shell.check(gpa, io);
        if (e == error.SandboxMissing or e == error.BwrapMissing) try out.print("There is no sandbox to check. {s}.\n", .{why orelse "It is missing"}) else try out.print("The check did not get to its end ({s}).\n", .{@errorName(e)});
        return 1;
    };
    if (s.n == 0) return 1;
    try out.print("\n{s}\n", .{if (good) "Every rule held." else "Not every rule held: commands in this sandbox are not safe here."});
    if (shell.check(gpa, io)) |why| try out.print("{s}.\n", .{why});
    try out.flush();
    return @intFromBool(!good);
}

const Said = struct {
    out: *std.Io.Writer,
    n: usize = 0,

    fn line(ctx: *anyopaque, rule: []const u8, ok: bool, text: []const u8) void {
        const s: *Said = @ptrCast(@alignCast(ctx));
        s.n += 1;
        s.out.print("  {s}  {s}\n", .{ if (ok) "ok  " else "OPEN", rule }) catch {};
        var it = std.mem.tokenizeAny(u8, text, "\r\n");
        while (it.next()) |l| s.out.print("          {s}\n", .{l}) catch {};
        s.out.flush() catch {};
    }
};
