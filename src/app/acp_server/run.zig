//! `zn acp`: Zinc as an agent for an editor (ACP, used by Zed among others). An editor
//! starts this and talks JSON-RPC 2.0 to it over stdin and stdout, one message a line.
//! Nothing but the protocol may reach stdout, so it is dup'd to a file of its own that no
//! other code and no child knows (as `zinc mcp-server` does): fd 1 becomes a copy of
//! stderr, and the protocol goes to the saved descriptor.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const config = @import("../../config.zig");
const shutdown = @import("../../operating_systems/shutdown.zig");
const serve = @import("serve.zig");
const win = @import("builtin").os.tag == .windows;
const eql = std.mem.eql;

pub const usage =
    \\usage: zn acp
    \\
    \\  Zinc as an agent for an editor (the Agent Client Protocol): an editor starts
    \\  this and talks to it over stdin and stdout, one JSON-RPC message a line, and
    \\  shows its work as it goes. Point the editor's agent settings at this command:
    \\  `zn acp` (also `zinc acp`).
    \\
    \\  The editor gives each session a folder; Zinc works there with its own tools and
    \\  the same permission rules as in a terminal, asking through the editor before
    \\  anything it would ask about. Nothing here can turn on a mode that asks nobody,
    \\  and a prompt is a message, never a chat command. Diagnostics go to stderr;
    \\  stdout carries only the protocol.
    \\
;

fn parse(args: []const []const u8) bool {
    for (args) |a| if (!eql(u8, a, "--help") and !eql(u8, a, "-h")) return false;
    return true;
}

pub fn run(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !u8 {
    if (!parse(args)) {
        const bad = for (args) |a| {
            if (!eql(u8, a, "--help") and !eql(u8, a, "-h")) break a;
        } else "";
        return @import("../commands/cli_io.zig").badFlag(stderr, "acp", bad, usage);
    }
    if (args.len > 0) { // --help only
        try stdout.writeAll(usage);
        try stdout.flush();
        return 0;
    }
    if (comptime win) {
        try stderr.writeAll("zn acp does not run on Windows yet. In WSL it does.\n");
        try stderr.flush();
        return 1;
    }
    if (@import("../terminal_chat/screen/term.zig").isTty(0)) { // a person: nothing they type would be an answer
        try stdout.writeAll(usage);
        try stdout.flush();
        return 0;
    }
    try stdout.flush();
    const in, const out = try own();
    try shutdown.install();
    const home = config.homeDir();
    const all = try serve.serve(gpa, .{ .gpa = gpa, .io = io, .home = home, .log = stderr }, in, out);
    if (!all) std.process.exit(0); // a prompt did not stop: it ends with the process
    return 0;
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

test "acp: it takes no arguments but --help (the editor gives the folder per session)" {
    try std.testing.expect(parse(&.{}));
    try std.testing.expect(parse(&.{"--help"}));
    try std.testing.expect(!parse(&.{ "--cwd", "/tmp" }));
    try std.testing.expect(!parse(&.{"--yolo"}));
}

test {
    _ = @import("wire.zig");
    _ = @import("serve.zig");
}
