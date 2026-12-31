//! `zinc mcp-server`: Zinc as an MCP server, so that Claude Code, Codex and others can hand
//! work to it (docs/29). `zn mcp` is the other direction: the servers Zinc itself uses.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const config = @import("../../config.zig");
const shutdown = @import("../../operating_systems/shutdown.zig");
const headless = @import("../terminal_chat/headless.zig");
const net = @import("net.zig");
const win = @import("builtin").os.tag == .windows;
const eql = std.mem.eql;

pub const usage =
    \\usage: zinc mcp-server [--time-limit MIN]
    \\       zinc mcp-server --http [--tailscale] [--port N] [--time-limit MIN]
    \\       zinc mcp-server key add NAME | key list | key remove NAME
    \\       zinc mcp-server folder add PATH | folder list | folder remove PATH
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
    \\  answer: pushing, publishing, deleting for good, working as you elsewhere.
    \\
    \\  --time-limit MIN   how long one task may take, 45 if not given
    \\
    \\  --http is for your other computers, and off until you start it. It listens on this computer
    \\  only, or with --tailscale on its Tailscale address only (port 8391), and takes work from
    \\  whoever has a key, in the folders you opened. Make a key and open a folder first.
    \\
;

const Opts = struct { minutes: u32 = 45, http: bool = false, net: net.Listen = .{} };

fn parse(args: []const []const u8, bad: *[]const u8) ?Opts {
    var o: Opts = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        bad.* = args[i];
        if (eql(u8, args[i], "--time-limit") and i + 1 < args.len) {
            i += 1;
            o.minutes = std.fmt.parseInt(u32, args[i], 10) catch return null;
            if (o.minutes == 0 or o.minutes > 24 * 60) return null;
        } else if (eql(u8, args[i], "--port") and i + 1 < args.len) {
            i += 1;
            o.net.port = std.fmt.parseInt(u16, args[i], 10) catch return null;
            if (o.net.port == 0) return null;
        } else if (eql(u8, args[i], "--http")) {
            o.http = true;
        } else if (eql(u8, args[i], "--tailscale")) {
            o.net.tailscale = true;
        } else return null;
    }
    bad.* = if (o.net.tailscale) "--tailscale without --http" else "--port without --http";
    return if (o.http or (!o.net.tailscale and o.net.port == net.port)) o else null;
}

pub fn run(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !u8 {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const home = config.homeDir();
    if (args.len > 0 and (eql(u8, args[0], "key") or eql(u8, args[0], "folder"))) if (try net.command(ar.allocator(), io, home, args)) |x| {
        try stdout.writeAll(x.text);
        try stdout.flush();
        return x.code;
    };
    var bad: []const u8 = "";
    const o = parse(args, &bad) orelse return @import("../commands/cli_io.zig").badFlag(if (@import("../commands/cli_io.zig").wantsHelp(bad)) stdout else stderr, "mcp-server", bad, usage);
    if (comptime win) {
        try stderr.writeAll("zinc mcp-server does not run on Windows yet. In WSL it does.\n");
        try stderr.flush();
        return 1;
    } else {
        if (o.http) {
            try shutdown.install();
            return net.serve(io, gpa, ar.allocator(), home, o.net, o.minutes * 60, stdout);
        }
        if (@import("../terminal_chat/screen/term.zig").isTty(0)) { // a person: nothing they type would be an answer
            try stdout.writeAll(usage);
            try stdout.flush();
            return 0;
        }
        try stdout.flush();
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
    const o = parse(&.{ "--http", "--tailscale", "--port", "9000" }, &bad).?;
    try std.testing.expect(o.http and o.net.tailscale and o.net.port == 9000);
    try std.testing.expectEqual(@as(u32, 5), parse(&.{ "--time-limit", "5" }, &bad).?.minutes);
    for ([_][]const []const u8{ &.{ "--time-limit", "0" }, &.{"--time-limit"}, &.{ "--time-limit", "x" }, &.{"--allow-push"}, &.{"--yes"}, &.{"--tailscale"}, &.{ "--port", "99" }, &.{ "--http", "--port", "0" }, &.{ "--http", "--host", "0.0.0.0" } }) |l| try std.testing.expect(parse(l, &bad) == null);
}

test {
    _ = @import("wire.zig");
    _ = @import("tools.zig");
    _ = @import("queue.zig");
    _ = @import("report.zig");
    _ = @import("test.zig");
    _ = @import("../../server/access/keyring.zig");
    _ = @import("head.zig");
    _ = @import("open.zig");
    _ = @import("http_test.zig");
}
