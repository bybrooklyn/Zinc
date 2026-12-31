//! What a crash notice can say: the thread's role, the last step and its token position, then the
//! frames' addresses. Fixed words and numbers only, never anything of a chat.
const std = @import("std");
const builtin = @import("builtin");

pub const Step = enum(u8) { start, load, prefill, decode };

var step: std.atomic.Value(Step) = .init(.start);
var pos: std.atomic.Value(u64) = .init(0);
/// Set by each long-lived thread as it starts.
pub threadlocal var role: []const u8 = "other";

pub fn at(s: Step, n: u64) void {
    step.store(s, .monotonic);
    pos.store(n, .monotonic);
}

pub fn line(buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "zn: crashed in the {s} thread; last step: {s} at token {d}. Please report these lines.\n", .{ role, @tagName(step.load(.monotonic)), pos.load(.monotonic) }) catch "zn: crashed\n";
}

const have = builtin.os.tag.isDarwin() or (builtin.os.tag == .linux and builtin.abi.isGnu());
const c = struct {
    extern "c" fn backtrace(frames: [*]?*anyopaque, n: c_int) c_int;
    extern "c" fn backtrace_symbols_fd(frames: [*]const ?*anyopaque, n: c_int, fd: c_int) void;
};
const signals = if (have) [_]std.c.SIG{ .SEGV, .ABRT } else [_]std.c.SIG{};
var was: [signals.len]std.c.Sigaction = undefined;

/// Once, early in main, before the other crash handlers (they chain to this one).
pub fn install() void {
    role = "main";
    if (!have) return;
    var f: [1]?*anyopaque = undefined;
    _ = c.backtrace(&f, 1); // its first call loads the unwinder: not inside a broken heap
    const act: std.c.Sigaction = .{ .handler = .{ .sigaction = onFatal }, .mask = std.posix.sigemptyset(), .flags = std.c.SA.SIGINFO | std.c.SA.ONSTACK };
    for (signals, &was) |s, *w| _ = std.c.sigaction(s, &act, w);
}

fn onFatal(sig: std.c.SIG, info: *const std.c.siginfo_t, _: ?*anyopaque) callconv(.c) void {
    var buf: [200]u8 = undefined;
    const s = line(&buf);
    _ = std.c.write(2, s.ptr, s.len);
    var f: [48]?*anyopaque = undefined;
    c.backtrace_symbols_fd(&f, c.backtrace(&f, f.len), 2);
    for (signals, &was) |x, *w| if (x == sig) {
        _ = std.c.sigaction(x, w, null);
    };
    if (info.code <= 0) _ = std.c.raise(sig); // sent (abort, kill), not a fault that recurs
}

test "crash notice: the role, the step and the position, nothing else" {
    at(.prefill, 4096);
    defer at(.start, 0);
    var buf: [200]u8 = undefined;
    const old = role;
    defer role = old;
    role = "pool";
    try std.testing.expectEqualStrings("zn: crashed in the pool thread; last step: prefill at token 4096. Please report these lines.\n", line(&buf));
}
