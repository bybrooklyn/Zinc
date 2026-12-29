//! Engine diagnostics (std.debug.print, C fprintf: "prefill experts on the GPU ...") write to
//! stderr in the middle of the live line. In the interactive chat stderr goes to a file
//! instead; each new line, once, is shown dim above the prompt (`flush`).
const std = @import("std");
const theme = @import("screen/theme.zig");
const libc = @import("../../operating_systems/pc.zig").c;
const win = @import("builtin").os.tag == .windows;

pub const Capture = struct {
    fd: c_int = -1,
    saved: c_int = -1,
    /// bytes of the file already looked at
    seen: u64 = 0,
    /// hashes of the lines shown (one a session)
    shown: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// what each line starts with
    lead: []const u8 = "",

    pub fn start(c: *Capture, path: [:0]const u8) void {
        if (win) return; // dup2'ing stderr under the CRT is not it (chat's caller knows)
        if (c.fd >= 0) return;
        const fd = libc.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(libc.mode_t, 0o600));
        if (fd < 0) return;
        const saved = libc.fcntl(2, libc.F.DUPFD_CLOEXEC, @as(c_int, 3)); // the terminal: no command gets it
        if (saved < 0 or libc.dup2(fd, 2) < 0) {
            _ = libc.close(fd);
            if (saved >= 0) _ = libc.close(saved);
            return;
        }
        c.fd = fd;
        c.saved = saved;
        c.seen = 0;
    }

    /// stderr back where it was; the file stays (the owner may read it).
    pub fn stop(c: *Capture, gpa: std.mem.Allocator) void {
        if (c.fd >= 0) {
            _ = libc.dup2(c.saved, 2);
            _ = libc.close(c.saved);
            _ = libc.close(c.fd);
            c.fd = -1;
            c.saved = -1;
        }
        c.shown.deinit(gpa);
        c.shown = .empty;
    }

    /// The lines written since the last call that were not shown before, as dim notes.
    pub fn flush(c: *Capture, gpa: std.mem.Allocator, w: *std.Io.Writer, color: bool) void {
        if (c.fd < 0) return;
        var buf: [8192]u8 = undefined;
        var carry: [512]u8 = undefined;
        var cn: usize = 0;
        var pend: usize = 0; // bytes of the unfinished line, uncapped
        while (true) {
            const n = libc.pread(c.fd, &buf, buf.len, @intCast(c.seen));
            if (n <= 0) break;
            const got: usize = @intCast(n);
            c.seen += got;
            for (buf[0..got]) |b| {
                if (b != '\n') {
                    pend += 1;
                    if (cn < carry.len) {
                        carry[cn] = b;
                        cn += 1;
                    }
                    continue;
                }
                c.show(gpa, w, color, carry[0..cn]);
                cn = 0;
                pend = 0;
            }
        }
        // a partial last line waits for its newline
        c.seen -= pend;
        w.flush() catch {};
    }

    fn show(c: *Capture, gpa: std.mem.Allocator, w: *std.Io.Writer, color: bool, raw: []const u8) void {
        var clean: [512]u8 = undefined;
        var n: usize = 0;
        for (raw) |b| if (b >= 0x20 and b != 0x7f and n < clean.len) { // no escapes from a diagnostic either
            clean[n] = b;
            n += 1;
        };
        const line = std.mem.trim(u8, clean[0..n], " ");
        if (line.len == 0) return;
        const h = std.hash.Wyhash.hash(0, line);
        const e = c.shown.getOrPut(gpa, h) catch return;
        if (e.found_existing) return;
        w.print("{s}{s}· {s}{s}\n", .{ c.lead, if (color) theme.dim else "", line, if (color) theme.reset else "" }) catch {};
    }
};

test "stderr lines are captured, shown once, and stderr comes back" {
    const gpa = std.testing.allocator;
    var c: Capture = .{};
    var pb: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&pb, "/tmp/zn_diag_test_{d}.log", .{libc.getpid()}, 0);
    c.start(path);
    if (c.fd < 0) return error.SkipZigTest;
    defer _ = libc.unlink(path);
    defer if (c.fd >= 0) c.stop(gpa);
    std.debug.print("prefill experts on the GPU: 256 of 256\n", .{});
    std.debug.print("prefill experts on the GPU: 256 of 256\n", .{});
    std.debug.print("two\x1b[31m\npart", .{});
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    c.flush(gpa, &out.writer, false);
    try std.testing.expectEqualStrings("· prefill experts on the GPU: 256 of 256\n· two[31m\n", out.written());
    std.debug.print("ial\n", .{});
    out.clearRetainingCapacity();
    c.flush(gpa, &out.writer, true);
    try std.testing.expectEqualStrings("\x1b[2m· partial\x1b[0m\n", out.written());
    c.stop(gpa);
    try std.testing.expectEqual(@as(c_int, -1), c.fd);
}

test "a partial last line over 512 bytes is rewound whole" {
    const gpa = std.testing.allocator;
    var c: Capture = .{};
    var pb: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&pb, "/tmp/zn_diag_long_{d}.log", .{libc.getpid()}, 0);
    c.start(path);
    if (c.fd < 0) return error.SkipZigTest;
    defer _ = libc.unlink(path);
    defer if (c.fd >= 0) c.stop(gpa);
    const as: [300]u8 = @splat('a');
    const bs: [300]u8 = @splat('b');
    std.debug.print("{s}{s}", .{ as, bs });
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    c.flush(gpa, &out.writer, false);
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    std.debug.print("\n", .{});
    c.flush(gpa, &out.writer, false);
    // the line starts at its own start: 300 a's, then b's up to the 512 byte cap
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "· " ++ &as ++ "b"));
}

test "flush on a fresh capture is a no-op" {
    const gpa = std.testing.allocator;
    var c: Capture = .{};
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    c.flush(gpa, &out.writer, false); // fd < 0: nothing read, nothing written
    try std.testing.expectEqualStrings("", out.written());
    try std.testing.expectEqual(@as(u64, 0), c.seen);
}

test "starting twice keeps the first capture; stopping twice is safe" {
    const gpa = std.testing.allocator;
    var c: Capture = .{};
    var pb: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&pb, "/tmp/zn_diag_test2_{d}.log", .{libc.getpid()}, 0);
    c.start(path);
    if (c.fd < 0) return error.SkipZigTest;
    defer _ = libc.unlink(path);
    const fd0 = c.fd;
    c.start(path); // already running: the first capture stays open
    try std.testing.expectEqual(fd0, c.fd);
    c.stop(gpa);
    try std.testing.expectEqual(@as(c_int, -1), c.fd);
    c.stop(gpa); // stopping again: no double close, no error
    try std.testing.expectEqual(@as(c_int, -1), c.fd);
}
