//! Shared CLI plumbing: a named-flag usage error, and stdout/stderr writers that
//! stream (see `streaming`).
const std = @import("std");
const config = @import("../../config.zig");

/// `zn <cmd>: unknown flag '<flag>'\n<usage>` (usage as-is, one line or more), exit code.
/// The flag name is the user's own text: it goes out unmirrored (never into a
/// telemetry ring), whatever writer the caller passes.
pub const help_text =
    \\usage: zn COMMAND [options]      (zn COMMAND --help: what it takes)
    \\
    \\  zinc                the coding agent in this folder; also: zn chat
    \\  zinc learn [java]   learn to code here, starting with Java (zn learn --help)
    \\  zinc replay [ID]    a chat step by step: where its tokens went
    \\
    \\the server
    \\  serve               start it: the web page and the OpenAI and Anthropic APIs
    \\  host                chats here, from a browser over Tailscale (zn host --help)
    \\  status  stop        how it is; end it
    \\  pause  resume       give its memory back for a while; take it again
    \\  service             start it with the computer
    \\  claude  codex  pi  hermes  opencode     run another agent on it
    \\
    \\this computer
    \\  setup               get a working model, step by step (setup --web: in the browser)
    \\  pull                download the model (Qwen4-35B-A3B)
    \\  update              get a newer zn now, or roll it back (update rollback)
    \\  doctor              check this computer, and say what to fix
    \\  devices             the graphics cards it sees
    \\  plan                where the model's parts would go
    \\  test speed          how fast it answers here, and how many answers are right
    \\  bench model         measure speed and quality here (bench --share: a table to paste)
    \\
    \\more
    \\  gen                 one answer in this terminal, no server
    \\  mcp                 add tools from MCP servers
    \\  mcp-server          let Claude Code, Codex and others give Zinc work
    \\  acp                 let an editor (Zed) use Zinc as its agent
    \\  over-ssh            what a zinc on another computer of yours starts here (/providers)
    \\  telemetry           on, off, status, and what it would send
    \\  version
    \\
    \\  serve, chat, gen, plan and bench model take --ram N (GiB) or --lite to use less memory.
    \\
    \\for work on Zinc itself
    \\  compile  pack  quant  zir  inspect  ple-extract  tune  mtp-tune  qch-train  alloc  sensitivity
    \\  kld  gate  eval  calib  calib-gen  expert-ladder  mtp-accept  mtp-small  draft-dump
    \\  vision-check  tokenize  preflight  perf  metal-check  bench  wizard (setup)
    \\
;

pub fn wantsHelp(a: []const u8) bool {
    return std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h");
}

/// A flag that is known, but not with this value (null: none was given).
/// "zinc" for the chat, which goes by that name; else "zn serve".
fn called(buf: []u8, cmd: []const u8) ![]const u8 {
    return if (std.mem.eql(u8, cmd, "chat")) "zinc" else std.fmt.bufPrint(buf, "zn {s}", .{cmd}) catch cmd;
}

pub fn badValue(out: *std.Io.Writer, cmd: []const u8, flag: []const u8, value: ?[]const u8) !u8 {
    var nb: [64]u8 = undefined;
    var ub: [256]u8 = undefined;
    var un = @import("checks/telemetry.zig").Unmirrored.init(out, &ub);
    const w = &un.w;
    const name = try called(&nb, cmd);
    if (value) |v| try w.print("{s}: {s} does not take '{s}'; `{s} --help` says what it takes\n", .{ name, flag, v, name }) else try w.print("{s}: {s} needs a value; `{s} --help` says which\n", .{ name, flag, name });
    try w.flush();
    return @backingInt(config.ExitCode.usage);
}

pub fn badFlag(out: *std.Io.Writer, cmd: []const u8, flag: []const u8, usage: []const u8) !u8 {
    if (std.mem.eql(u8, flag, "--help") or std.mem.eql(u8, flag, "-h")) {
        try out.writeAll(usage);
        try out.flush();
        return @backingInt(config.ExitCode.ok);
    }
    // the flag name is user text: never let it into a telemetry ring
    var ub: [256]u8 = undefined;
    var un = @import("checks/telemetry.zig").Unmirrored.init(out, &ub);
    const w = &un.w;
    var nb: [64]u8 = undefined;
    if (flag.len > 0) try w.print("{s}: unknown flag '{s}'\n", .{ try called(&nb, cmd), flag });
    try w.writeAll(usage);
    try w.flush();
    return @backingInt(config.ExitCode.usage);
}

/// The error for a `?Opts` parse that failed: name the first dash arg (the usual
/// `-n` [value] typo); with none, just the usage (unmirrored: callers pass it as
/// stderr, and the usage itself carries no user text).
pub fn badFlagFromArgs(out: *std.Io.Writer, cmd: []const u8, args: []const []const u8, usage: []const u8) !u8 {
    for (args) |a| if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) return badFlag(out, cmd, a, usage);
    for (args) |a| if (std.mem.startsWith(u8, a, "-") and a.len > 1) return badFlag(out, cmd, a, usage);
    try out.writeAll(usage);
    try out.flush();
    return @backingInt(config.ExitCode.usage);
}

/// Like badFlagFromArgs, but names the first dash arg no known flag matches
/// (for `?Opts` parsers, where the failure may be a bad value of a known flag).
pub fn badFlagFromArgsKnown(out: *std.Io.Writer, cmd: []const u8, args: []const []const u8, usage: []const u8, known: []const []const u8) !u8 {
    for (args) |a| if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) return badFlag(out, cmd, a, usage);
    outer: for (args) |a| {
        if (!std.mem.startsWith(u8, a, "-") or a.len <= 1) continue;
        for (known) |k| if (std.mem.eql(u8, a, k)) continue :outer;
        return badFlag(out, cmd, a, usage);
    }
    try out.writeAll(usage);
    try out.flush();
    return @backingInt(config.ExitCode.usage);
}

/// For a command that takes no args (or an exhausted flag list): name the first extra arg.
pub fn badIfAny(out: *std.Io.Writer, cmd: []const u8, args: []const []const u8, usage: []const u8) !?u8 {
    if (args.len == 0) return null;
    return @as(?u8, try badFlag(out, cmd, args[0], usage));
}

/// `zn bench <sub> <extra...>`: <sub> takes no arguments. Empty sub is bare `zn bench <extra...>`.
pub fn badBenchNoArgs(sub: []const u8, args: []const []const u8, out: *std.Io.Writer) !?u8 {
    if (args.len == 0) return null;
    var cb: [64]u8 = undefined;
    var ub: [128]u8 = undefined;
    const cmd = if (sub.len == 0) "bench" else try std.fmt.bufPrint(&cb, "bench {s}", .{sub});
    const usage = if (sub.len == 0) "usage: zn bench (no arguments)\n" else try std.fmt.bufPrint(&ub, "usage: zn bench {s} (no arguments)\n", .{sub});
    return @as(?u8, try badFlag(out, cmd, args[0], usage));
}

pub const BenchExperts = struct { threads: usize = 0, prefill_gpu: bool = false }; // threads 0: the default
const bench_experts_usage = "usage: zn bench experts [--threads N] [--prefill-gpu]\n" ++
    "  --threads N  pool threads (default: zn gen's here, half the logical CPUs; a Mac's P-cores)\n";

/// `zn bench experts [--threads N] [--prefill-gpu]`; null: bad arguments (badBenchExperts).
pub fn parseBenchExperts(args: []const []const u8) ?BenchExperts {
    var o: BenchExperts = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--prefill-gpu")) {
            o.prefill_gpu = true;
        } else if (std.mem.eql(u8, args[i], "--threads") and i + 1 < args.len) {
            i += 1;
            o.threads = std.fmt.parseInt(usize, args[i], 10) catch return null;
            if (o.threads == 0) return null;
        } else return null;
    }
    return o;
}

/// The usage error for arguments parseBenchExperts refused.
pub fn badBenchExperts(args: []const []const u8, out: *std.Io.Writer) !u8 {
    return badFlagFromArgsKnown(out, "bench experts", args, bench_experts_usage, &.{ "--threads", "--prefill-gpu" });
}

/// stdout/stderr as streaming writers. The default File.Writer is positional:
/// it pwrites at its own offset 0, so with `> log 2>&1` (one shared file
/// offset) stdout overwrites stderr's earlier lines. Streaming appends at the
/// shared offset instead, on POSIX and Windows alike.
pub fn streaming_stdout(io: std.Io, buf: []u8) std.Io.File.Writer {
    return std.Io.File.stdout().writerStreaming(io, buf);
}

pub fn streaming_stderr(io: std.Io, buf: []u8) std.Io.File.Writer {
    return std.Io.File.stderr().writerStreaming(io, buf);
}

test "streaming stdout and stderr sharing one file keep every line, in order" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // no dup2/shared offset here
    const testing = std.testing;
    const io = testing.io;
    const c = @import("../../operating_systems/pc.zig").c;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/{s}/merged.log", .{ testing.TmpDir.parent_dir_path, tmp.sub_path }, 0);
    defer testing.allocator.free(path);
    const fd = c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c.mode_t, 0o644));
    try testing.expect(fd >= 0);
    defer _ = c.close(fd);
    const saved_out = c.dup(1);
    const saved_err = c.dup(2);
    defer {
        _ = c.dup2(saved_out, 1);
        _ = c.dup2(saved_err, 2);
        _ = c.close(saved_out);
        _ = c.close(saved_err);
    }
    try testing.expect(c.dup2(fd, 1) >= 0);
    try testing.expect(c.dup2(fd, 2) >= 0); // one open file description, like `> log 2>&1`
    var obuf: [64]u8 = undefined;
    var ebuf: [64]u8 = undefined;
    var ow = streaming_stdout(io, &obuf);
    var ew = streaming_stderr(io, &ebuf);
    try ew.interface.writeAll("stderr first\n");
    try ew.interface.flush();
    try ow.interface.writeAll("stdout second\n");
    try ow.interface.flush();
    try ew.interface.writeAll("stderr third\n");
    try ew.interface.flush();
    try testing.expect(c.dup2(saved_out, 1) >= 0);
    try testing.expect(c.dup2(saved_err, 2) >= 0);
    const got = try tmp.dir.readFileAlloc(io, "merged.log", testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("stderr first\nstdout second\nstderr third\n", got);
}

test "badFlag --help writes only usage and returns 0; help lists every command" {
    const testing = std.testing;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(@as(u8, 0), try badFlag(&out.writer, "x", "--help", "usage: x\n"));
    try testing.expectEqualStrings("usage: x\n", out.written());
    for ([_][]const u8{ "setup", "wizard", "devices", "doctor", "service", "mcp", "pull", "update", "pack", "pause", "resume", "telemetry", "tokenize", "tune", "vision-check", "version", "serve", "chat", "gen", "plan", "bench", "learn" }) |c|
        try testing.expect(std.mem.indexOf(u8, help_text, c) != null);
    try testing.expect(std.mem.indexOf(u8, help_text, "--ram N") != null);
    try testing.expect(std.mem.indexOf(u8, help_text, "--lite") != null);
}

test "bench subcommands: extra args name the flag, show usage, exit nonzero" {
    const testing = std.testing;
    for ([_][]const u8{ "gpu", "rows", "prefill" }) |sub| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const code = try badBenchNoArgs(sub, &.{"--bogus"}, &out.writer);
        try testing.expectEqual(@as(u8, @backingInt(config.ExitCode.usage)), code.?);
        var cb: [64]u8 = undefined;
        const want = try std.fmt.bufPrint(&cb, "zn bench {s}: unknown flag '--bogus'\n", .{sub});
        try testing.expect(std.mem.indexOf(u8, out.written(), want) != null);
        try testing.expect(std.mem.indexOf(u8, out.written(), "usage: zn bench ") != null);
    }
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expect(parseBenchExperts(&.{"--bogus"}) == null);
    const code = try badBenchExperts(&.{"--bogus"}, &out.writer);
    try testing.expectEqual(@as(u8, @backingInt(config.ExitCode.usage)), code);
    try testing.expect(std.mem.indexOf(u8, out.written(), "zn bench experts: unknown flag '--bogus'\n") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "usage: zn bench experts [--threads N] [--prefill-gpu]") != null);
    try testing.expectEqual(BenchExperts{}, parseBenchExperts(&.{}).?);
    try testing.expectEqual(BenchExperts{ .prefill_gpu = true }, parseBenchExperts(&.{"--prefill-gpu"}).?);
    try testing.expectEqual(BenchExperts{ .threads = 4 }, parseBenchExperts(&.{ "--threads", "4" }).?);
    try testing.expectEqual(BenchExperts{ .threads = 4, .prefill_gpu = true }, parseBenchExperts(&.{ "--prefill-gpu", "--threads", "4" }).?);
    for ([_][]const []const u8{ &.{"--threads"}, &.{ "--threads", "0" }, &.{ "--threads", "x" }, &.{ "--prefill-gpu", "--x" } }) |a|
        try testing.expect(parseBenchExperts(a) == null);
}
