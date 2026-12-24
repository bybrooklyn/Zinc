//! `zinc mcp-server`: Zinc as an MCP server, so that Claude Code, Codex and others can hand
//! work to it (docs/29). `zn mcp` is the other direction: the servers Zinc itself uses.
const std = @import("std");
const libc = @import("../../sys/pc.zig").c;
const config = @import("../../config.zig");
const shutdown = @import("../../sys/shutdown.zig");
const headless = @import("../chat/headless.zig");
const work = @import("work.zig");
const win = @import("builtin").os.tag == .windows;
const eql = std.mem.eql;

pub const usage =
    \\usage: zinc mcp-server [--time-limit MIN]
    \\
    \\  Another program starts this and gives Zinc work in your project folders. Tell it once:
    \\
    \\    claude mcp add --scope user zinc -- zinc mcp-server
    \\
    \\  For Codex put this into ~/.codex/config.toml (it gives a tool one minute unless told):
    \\
    \\    [mcp_servers.zinc]
    \\    command = "zinc"
    \\    args = ["mcp-server"]
    \\    tool_timeout_sec = 3600
    \\
    \\  It offers three tools: task does a task in a folder, look answers and changes nothing, reply
    \\  goes on with an earlier session. What Zinc would ask you about is refused and named in the
    \\  answer: pushing, publishing, deleting for good, leaving the sandbox.
    \\
    \\  --time-limit MIN   how long one task may take, 45 if not given
    \\
;

const Opts = struct { minutes: u32 = 45 };

fn parse(args: []const []const u8, bad: *[]const u8) ?Opts {
    var o: Opts = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        bad.* = args[i];
        if (eql(u8, args[i], "--time-limit") and i + 1 < args.len) {
            i += 1;
            o.minutes = std.fmt.parseInt(u32, args[i], 10) catch return null;
            if (o.minutes == 0 or o.minutes > 24 * 60) return null;
        } else return null;
    }
    return o;
}

pub fn run(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !u8 {
    var bad: []const u8 = "";
    const o = parse(args, &bad) orelse return @import("../cli_io.zig").badFlag(if (@import("../cli_io.zig").wantsHelp(bad)) stdout else stderr, "mcp-server", bad, usage);
    if (comptime win) {
        try stderr.writeAll("zinc mcp-server does not run on Windows yet. In WSL it does.\n");
        try stderr.flush();
        return 1;
    } else {
        if (@import("../chat/term.zig").isTty(0)) { // a person: nothing they type would be an answer
            try stdout.writeAll(usage);
            try stdout.flush();
            return 0;
        }
        try stdout.flush();
        const home = config.homeDir();
        const in, const out = try own();
        try shutdown.install();
        _ = headless.useSavedTools(io, home);
        const all = try @import("stdio.zig").serve(gpa, .{ .gpa = gpa, .io = io, .home = home, .limit_s = o.minutes * 60 }, in, out);
        if (!all) std.process.exit(0); // a step that did not stop: it ends with the process
        return 0;
    }
}

/// stdin and stdout for this alone: no child gets them, and what else writes to stdout lands on stderr.
fn own() ![2]libc.fd_t {
    const in = libc.dup(0);
    const out = libc.dup(1);
    if (in < 0 or out < 0) return error.NoPipes;
    for ([_]libc.fd_t{ in, out }) |fd| _ = libc.fcntl(fd, libc.F.SETFD, @as(c_int, libc.FD_CLOEXEC));
    const none = libc.open("/dev/null", .{ .ACCMODE = .RDWR }, @as(libc.mode_t, 0));
    if (none < 0 or libc.dup2(none, 0) < 0) return error.NoPipes;
    if (libc.dup2(2, 1) < 0 and libc.dup2(none, 1) < 0) return error.NoPipes;
    if (none > 2) _ = libc.close(none);
    return .{ in, out };
}

test "mcp server: its options, and a wrong one is named" {
    var bad: []const u8 = "";
    try std.testing.expectEqual(@as(u32, 45), parse(&.{}, &bad).?.minutes);
    try std.testing.expectEqual(@as(u32, 5), parse(&.{ "--time-limit", "5" }, &bad).?.minutes);
    for ([_][]const []const u8{ &.{ "--time-limit", "0" }, &.{"--time-limit"}, &.{ "--time-limit", "x" }, &.{"--allow-push"}, &.{"--yes"} }) |l| try std.testing.expect(parse(l, &bad) == null);
}

test {
    _ = @import("wire.zig");
    _ = @import("tools.zig");
    _ = @import("queue.zig");
    _ = @import("report.zig");
    _ = @import("test.zig");
}
