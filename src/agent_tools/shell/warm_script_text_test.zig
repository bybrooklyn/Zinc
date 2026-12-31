//! Tests of warm.zig.
const std = @import("std");
const builtin = @import("builtin");
const warm = @import("warm.zig");
const Pool = warm.Pool;
const cpuTicks = warm.cpuTicks;
const Emitter = warm.Emitter;
const bashSyntaxOk = warm.bashSyntaxOk;
const heredocsClosed = warm.heredocsClosed;

test {
    _ = @import("warm_test.zig");
}

test "emitter: byte at a time, marker split across writes, cap on a utf-8 boundary" {
    const Sink = struct {
        fn f(ctx: *anyopaque, bytes: []const u8) void {
            const buf: *std.ArrayList(u8) = @ptrCast(@alignCast(ctx));
            buf.appendSlice(std.heap.c_allocator, bytes) catch {};
        }
    };
    const a = std.testing.allocator;
    // marker (33 bytes) fed one byte at a time: never reaches the sink;
    // the separator newline before it is ours and is dropped too
    {
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(std.heap.c_allocator);
        var e = Emitter{ .emit = .{ .ctx = &got, .f = Sink.f }, .cap = 1 << 20, .marker = "0123456789abcdef0123456789abcdef:" };
        defer e.deinit(a);
        for ("hello\n\n0123456789abcdef0123456789abcdef:42\n") |b| e.push(a, &.{b});
        // the command's newline streams; our separator before the marker is
        // dropped and the marker line itself never reaches the sink
        try std.testing.expectEqualStrings("hello\n", got.items);
    }
    // no marker: finish hands back the held tail (the newline push held)
    {
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(std.heap.c_allocator);
        var e = Emitter{ .emit = .{ .ctx = &got, .f = Sink.f }, .cap = 1 << 20, .marker = "0123456789abcdef0123456789abcdef:" };
        defer e.deinit(a);
        for ("ab\nc") |b| e.push(a, &.{b});
        e.finish("ab\nc");
        try std.testing.expectEqualStrings("ab\nc", got.items);
    }
    // multibyte over the cap: cut before the sequence, never inside it
    {
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(std.heap.c_allocator);
        var e = Emitter{ .emit = .{ .ctx = &got, .f = Sink.f }, .cap = 3, .marker = "0123456789abcdef0123456789abcdef:" };
        defer e.deinit(a);
        e.push(a, "ab\xc3\xa9cd\xc3\xa9"); // cap 3 lands on the continuation byte
        try std.testing.expectEqualStrings("ab", got.items);
        e.finish("ab\xc3\xa9cd\xc3\xa9");
        try std.testing.expectEqualStrings("ab", got.items);
    }
    // the cap cut short by a straddling sequence still ends emission: later
    // output is neither streamed (a hole) nor kept in buf (it grew unbounded)
    {
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(std.heap.c_allocator);
        var e = Emitter{ .emit = .{ .ctx = &got, .f = Sink.f }, .cap = 3, .marker = "0123456789abcdef0123456789abcdef:" };
        defer e.deinit(a);
        e.push(a, "ab\xc3\xa9");
        const xs: [1024]u8 = @splat('x');
        for (0..64) |_| e.push(a, &xs);
        try std.testing.expectEqualStrings("ab", got.items);
        try std.testing.expectEqual(@as(usize, 0), e.buf.items.len);
    }
}

test "heredocsClosed: quotes and << inside a body or arithmetic are not shell (tools2 #1 #37)" {
    try std.testing.expect(heredocsClosed("cat > n.md <<EOF\nDon't stop\nEOF\n"));
    try std.testing.expect(heredocsClosed("cat <<'X'\nsay \"hi\n<<Y\nX\necho done"));
    try std.testing.expect(heredocsClosed("echo $((1 << 3))\n"));
    try std.testing.expect(!heredocsClosed("cat <<EOF\nDon't stop\n"));
    try std.testing.expect(!heredocsClosed("cat <<EOF\nEOF2\n"));
    try std.testing.expect(heredocsClosed("cat <<A; cat <<-B\na\nA\n\tb\n\tB\n"));
}

test "warm heredocs: closed, open, quoted, commented, here-string, tab form" {
    // balanced heredoc passes the scan
    try std.testing.expect(heredocsClosed("cat <<EOF\nhello\nEOF\n"));
    // unterminated heredoc caught (bash -n only warns about this one)
    try std.testing.expect(!heredocsClosed("cat <<EOF\nhello"));
    // <<- with a tab-indented terminator
    try std.testing.expect(heredocsClosed("cat <<-EOF\n\thello\n\tEOF\n"));
    // quoted delimiter, unquoted delimiter, and a terminator that is only a prefix
    try std.testing.expect(heredocsClosed("cat <<'END'\nx\nEND\n"));
    try std.testing.expect(!heredocsClosed("cat <<END\nx\nEN\n"));
    try std.testing.expect(!heredocsClosed("cat <<END\nx\nENDX\n"));
    // a here-string is not a heredoc
    try std.testing.expect(heredocsClosed("cat <<<word\n"));
    // << in quotes or in a comment opens nothing
    try std.testing.expect(heredocsClosed("echo '<<EOF'\n"));
    try std.testing.expect(heredocsClosed("# cat <<EOF\necho ok\n"));
    // two heredocs, both closed in order; only the first closed still fails
    try std.testing.expect(heredocsClosed("cat <<A <<B\na\nA\nb\nB\n"));
    try std.testing.expect(!heredocsClosed("cat <<A <<B\na\nA\nb\n"));
    // empty / whitespace code has no heredoc
    try std.testing.expect(heredocsClosed(""));
    try std.testing.expect(heredocsClosed("  \n\t\n"));
}

test "warm parse: bashSyntaxOk accepts empty/valid, rejects unbalanced quote" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    try std.testing.expect(bashSyntaxOk(a, std.testing.io, ""));
    try std.testing.expect(bashSyntaxOk(a, std.testing.io, " \n\t\n"));
    try std.testing.expect(bashSyntaxOk(a, std.testing.io, "echo hi"));
    try std.testing.expect(bashSyntaxOk(a, std.testing.io, "cat <<EOF\nhi\nEOF\n"));
    try std.testing.expect(!bashSyntaxOk(a, std.testing.io, "echo \"unterminated"));
    try std.testing.expect(!bashSyntaxOk(a, std.testing.io, "cat <<EOF\nhi\n"));
}

test "warm cpu: cgCpuUsec and cpuTicks fail closed on bad input" {
    // no such cgroup -> null (the caller falls back / treats as unknown)
    try std.testing.expectEqual(@as(?u64, null), Pool.cgCpuUsec("/sys/fs/cgroup/zinc-nonexistent-xyz"));
    try std.testing.expectEqual(@as(?u64, null), cpuTicks(0));
    try std.testing.expectEqual(@as(?u64, null), cpuTicks(-3));
    // an implausible huge pid has no /proc/stat
    try std.testing.expectEqual(@as(?u64, null), cpuTicks(2_000_000_000));
}

test "emitter: a failed push latches emission off (never a partial chunk)" {
    const Sink = struct {
        fn f(ctx: *anyopaque, bytes: []const u8) void {
            const buf: *std.ArrayList(u8) = @ptrCast(@alignCast(ctx));
            buf.appendSlice(std.heap.c_allocator, bytes) catch {};
        }
    };
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(std.heap.c_allocator);
    var e = Emitter{ .emit = .{ .ctx = &got, .f = Sink.f }, .cap = 1 << 20, .marker = "0123456789abcdef0123456789abcdef:" };
    defer e.deinit(std.testing.allocator);
    // dead from the start: push and finish emit nothing
    e.dead = true;
    e.push(std.testing.allocator, "hello\n");
    e.finish("hello\n");
    try std.testing.expectEqualStrings("", got.items);
}
