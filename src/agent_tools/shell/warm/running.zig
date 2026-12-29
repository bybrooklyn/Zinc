//! A command run in a shell that is already there.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const ws = @import("../../sandbox/sandbox_files.zig");
const warm = @import("../warm.zig");
const output = @import("output.zig");
const script_text = @import("script_text.zig");
pub const Emit = warm.Emit;
pub const Limits = warm.Limits;
const Shell = warm.Shell;
const Pool = warm.Pool;
const childExitedWait = warm.childExitedWait;
const cpuTicks = warm.cpuTicks;
const ticksPerSec = warm.ticksPerSec;
pub const ExecOut = output.ExecOut;
pub const Emitter = output.Emitter;
const owned = output.owned;
const syntaxErrorExec = script_text.syntaxErrorExec;
pub const bashSyntaxOk = script_text.bashSyntaxOk;

pub fn failed(a: std.mem.Allocator) ExecOut {
    return .{ .died = true, .died_before_output = true, .result = .{
        .stdout = owned(a, ""),
        .stderr = owned(a, ""),
        .exit_code = 127,
        .files = &.{},
        .ms = 0,
        .timed_out = false,
        .killed_oom = false,
        .truncated = false,
    } };
}

/// One command in a warm shell. `a` receives the result (like sandbox.run).
pub fn execShell(p: *Pool, s: *Shell, a: std.mem.Allocator, code: []const u8, limits: Limits, emit: ?Emit, emit_cap: usize) ExecOut {
    const io = p.io;
    const t0 = p.nowMs();
    const deadline = t0 + @as(i64, limits.wall_ms);
    var snap_arena = std.heap.ArenaAllocator.init(a);
    defer snap_arena.deinit();
    const sa = snap_arena.allocator();
    var cut = false;
    const before = ws.snapshotCut(sa, io, s.work, &cut) catch ws.Snapshot.empty;
    const cut0 = cut; // started past the walk limit: the disk's free bytes bound the run instead
    const free0 = ws.freeFn(s.work);
    const blind = cut0 and free0 != null;
    const used = ws.usageQ(before, cut, blind, limits.quota_bytes);
    const fsize: u64 = if (limits.quota_bytes == 0) limits.file_bytes else @min(limits.file_bytes, limits.quota_bytes -| used);

    var marker_buf: [33]u8 = undefined;
    var rnd: [16]u8 = undefined;
    io.random(&rnd);
    const hex = "0123456789abcdef";
    for (rnd, 0..) |b, i| {
        marker_buf[i * 2] = hex[b >> 4];
        marker_buf[i * 2 + 1] = hex[b & 0xf];
    }
    marker_buf[32] = ':';
    const marker = marker_buf[0..33];

    var framed: std.ArrayList(u8) = .empty;
    defer framed.deinit(a);
    if (s.kind == .bash) {
        // Parse-check first: an unbalanced quote/heredoc/brace swallows the marker
        // line (bash keeps reading), so the call would wait out the wall clock.
        // `bash -n` alone passes a heredoc without its terminator (a warning, rc 0),
        // so scan heredocs here too. A syntax error returns promptly, shell alive.
        if (!bashSyntaxOk(a, io, code)) {
            return syntaxErrorExec(a, s);
        }
        // a brace group with stdin from /dev/null: cwd, env and functions persist,
        // but nothing inside can eat the command stream; $? is the group's code.
        // an empty/whitespace command is not a valid brace group: `:` makes it one
        const body = if (std.mem.trim(u8, code, " \t\r\n").len == 0) ":" else code;
        framed.print(a, "ulimit -S -f {d} 2>/dev/null; {{\n{s}\n}} </dev/null\n__zinc_rc=$?\nprintf '\\n%s%d\\n' '{s}' \"$__zinc_rc\"\n", .{
            (fsize + 1023) / 1024, body, marker,
        }) catch return failed(a);
    } else {
        framed.print(a, "#@ {d} {d} {s}\n{s}\n", .{ code.len, fsize, marker, code }) catch return failed(a);
    }
    var live = Emitter{ .emit = emit, .cap = emit_cap, .marker = marker };
    defer live.deinit(a);

    // charge CPU from the shell cgroup's cpu.stat (all processes incl. children),
    // falling back to the inner pid's /proc ticks when there is no cgroup
    const cg_cpu0: ?u64 = if (s.cg) |cg| Pool.cgCpuUsec(cg) else null;
    const cpu0 = cpuTicks(s.inner_pid);
    const sent = sendAll(p, &s.child, framed.items, deadline);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var err: std.ArrayList(u8) = .empty;
    defer err.deinit(a);
    var truncated = false;
    var timed_out = false;
    var quota_hit = false;
    var cpu_hit = false;
    var died = !sent;
    var exit_code: i32 = 128 + 9;
    var have_rc = false;
    var clean_exit = false; // the shell itself exited with a status (`exit 3`): the command ran

    if (sent) pump: {
        var fds = [2]libc.pollfd{
            .{ .fd = s.child.stdout.?.handle, .events = libc.POLL.IN, .revents = 0 },
            .{ .fd = s.child.stderr.?.handle, .events = libc.POLL.IN, .revents = 0 },
        };
        var out_eof = false;
        var err_eof = false;
        var search_from: usize = 0;
        // stdout past the cap is discarded but still scanned: the marker search
        // must not stop at the cap (a big-output command would wait out the wall).
        var tail: [128]u8 = undefined; // last-bytes tail for cross-chunk marker search
        var tail_len: usize = 0;
        var chunk: [65536]u8 = undefined;
        var next_check: i64 = p.nowMs();
        var next_walk: i64 = next_check;
        while (true) {
            if (have_rc) break :pump; // found in a discarded (past-cap) chunk
            if (std.mem.indexOf(u8, out.items[search_from..], marker)) |at0| {
                const at = search_from + at0;
                const rest = out.items[at + marker.len ..];
                if (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
                    exit_code = std.fmt.parseInt(i32, rest[0..nl], 10) catch 0;
                    have_rc = true;
                    var end = at;
                    if (end > 0 and out.items[end - 1] == '\n') end -= 1; // our separator
                    if (end > limits.output_bytes) truncated = true;
                    out.shrinkRetainingCapacity(end);
                    break :pump;
                }
                // the rc digits are still in flight: fall through and read more
            }
            if (!have_rc and out.items.len > limits.output_bytes) {
                // past the cap: keep the first output_bytes (the returned stdout)
                // and scan the rest in a tail; the marker search continues past
                // the cap in the discard path below
                truncated = true;
                const keep = @min(out.items.len, marker.len + 64);
                std.mem.copyForwards(u8, &tail, out.items[out.items.len - keep ..]);
                tail_len = keep;
                search_from = 0;
            } else {
                search_from = out.items.len -| (marker.len + 64);
            }
            if (out_eof and err_eof) {
                died = true;
                break :pump;
            }
            const now = p.nowMs();
            if (now >= deadline) {
                timed_out = true;
                break :pump;
            }
            if (now >= next_check) {
                next_check = now + 50;
                if (cpu_hit) break :pump;
                if (cg_cpu0) |c0| {
                    if (s.cg) |cg| if (Pool.cgCpuUsec(cg)) |c1| {
                        const used_s = @as(f64, @floatFromInt(c1 -| c0)) / 1e6;
                        if (used_s >= @as(f64, @floatFromInt(limits.cpu_s))) cpu_hit = true;
                    };
                } else if (cpu0) |c0| if (cpuTicks(s.inner_pid)) |c1| {
                    const used_s = @as(f64, @floatFromInt(c1 -| c0)) / ticksPerSec();
                    if (used_s >= @as(f64, @floatFromInt(limits.cpu_s))) cpu_hit = true;
                };
                if (cpu_hit) break :pump;
                if (limits.quota_bytes > 0) {
                    const low = ws.diskFull(s.work, free0, limits.quota_bytes); // cheap: every 50 ms
                    if (blind and low) {
                        quota_hit = true;
                        break :pump;
                    }
                    if (low or p.nowMs() >= next_walk) { // low: this run or another program wrote a lot, so look now
                        var qa = std.heap.ArenaAllocator.init(a);
                        defer qa.deinit();
                        var c2 = false;
                        const w0 = p.nowMs();
                        const sn = ws.snapshotCut(qa.allocator(), io, s.work, &c2) catch null;
                        next_walk = p.nowMs() + ws.walkGap(p.nowMs() - w0); // big trees: walk in proportion to its cost
                        if (sn) |snap| {
                            const u = ws.usageQ(snap, c2, blind, limits.quota_bytes);
                            if (u >= limits.quota_bytes and u > used) {
                                quota_hit = true;
                                break :pump;
                            }
                        }
                    }
                }
            }
            if (libc.poll(&fds, fds.len, 50) < 0) continue;
            for (fds[0..2], [2]*std.ArrayList(u8){ &out, &err }) |*pf, list| {
                if (pf.fd < 0 or pf.revents == 0) continue;
                const n = libc.read(pf.fd, &chunk, chunk.len);
                if (n <= 0) {
                    pf.fd = -1;
                    if (list == &out) out_eof = true else err_eof = true;
                    continue;
                }
                if (list == &out and list.items.len >= limits.output_bytes) {
                    // past the cap: discard, but keep scanning for the marker in
                    // the kept tail plus this chunk (marker can straddle reads)
                    truncated = true;
                    var probe_buf: [65536 + 128]u8 = undefined;
                    @memcpy(probe_buf[0..tail_len], tail[0..tail_len]);
                    @memcpy(probe_buf[tail_len..][0..@intCast(n)], chunk[0..@intCast(n)]);
                    const probe = probe_buf[0 .. tail_len + @as(usize, @intCast(n))];
                    live.push(a, chunk[0..@intCast(n)]); // scanned below; emit stops at its cap
                    if (std.mem.indexOf(u8, probe, marker)) |at0| {
                        const after = probe[at0 + marker.len ..];
                        if (std.mem.indexOfScalar(u8, after, '\n')) |nl| {
                            exit_code = std.fmt.parseInt(i32, after[0..nl], 10) catch 0;
                            have_rc = true;
                            out.shrinkRetainingCapacity(@min(out.items.len, limits.output_bytes));
                        }
                    } else {
                        const keep = @min(probe.len, marker.len + 64);
                        std.mem.copyForwards(u8, &tail, probe[probe.len - keep ..]);
                        tail_len = keep;
                    }
                    continue;
                }
                const room = limits.output_bytes + (64 << 20) -| list.items.len;
                const k = @min(room, @as(usize, @intCast(n)));
                list.appendSlice(a, chunk[0..k]) catch {};
                if (k < n) truncated = true;
                if (list == &out) live.push(a, chunk[0..k]);
            }
        }
    }
    if (timed_out or quota_hit or cpu_hit or died) {
        // the shell is suspect (or gone): kill it whole; run() replaces it. Give a
        // just-exited shell a grace first so its real exit code survives (137 otherwise).
        var ch = s.child;
        if (ch.id != null and !childExitedWait(io, ch.id.?, 200)) ch.kill(io);
        s.child = ch;
        if (ch.id == null) s.reaped = true;
        died = true;
    }
    if (have_rc and !died) {
        // healthy shell, but background jobs belong to this command: kill leftovers
        // now so they cannot eat the next call or escape the charge (see Pool.killLeftovers).
        Pool.killLeftovers(p, s);
        p.noteIdleCpu(s);
        // a healthy shell: give stderr a brief grace to land, then we are done
        var grace = p.nowMs() + 2;
        while (p.nowMs() < grace) {
            const before_len = err.items.len;
            drainStderr(p, s, a, &err, limits.output_bytes + (64 << 20));
            if (err.items.len > before_len) grace = p.nowMs() + 2;
        }
    }
    if (!have_rc and !s.reaped) {
        const waited = s.child.id != null; // wait() clears it
        const term: std.process.Child.Term = blk: {
            if (s.child.id == null) break :blk std.process.Child.Term{ .exited = @intCast(@min(@max(exit_code, 0), 255)) };
            break :blk s.child.wait(io) catch .{ .exited = 0 };
        };
        switch (term) {
            .exited => |c| {
                exit_code = c;
                clean_exit = waited;
            },
            .signal => |sg| exit_code = 128 + @as(i32, @intCast(@backingInt(sg))),
            else => {},
        }
        s.reaped = true;
    }
    if (out.items.len > limits.output_bytes) {
        truncated = true;
        out.shrinkRetainingCapacity(limits.output_bytes);
    }
    if (err.items.len > limits.output_bytes) {
        truncated = true;
        err.shrinkRetainingCapacity(limits.output_bytes);
    }
    const sig: i32 = if (exit_code > 128) exit_code - 128 else 0;
    const xcpu = sig == @backingInt(std.posix.SIG.XCPU);
    const oom = !timed_out and !cpu_hit and !xcpu and (sig == 9 or sig == 11 or sig == 6 or sig == 7 or
        (exit_code != 0 and (std.mem.indexOf(u8, err.items, "MemoryError") != null or
            std.mem.indexOf(u8, err.items, "Cannot allocate memory") != null or
            std.mem.indexOf(u8, err.items, "out of memory") != null)));
    const files = ws.changed(a, io, s.work, before, limits.files_bytes) catch &.{};
    var after_arena = std.heap.ArenaAllocator.init(a);
    defer after_arena.deinit();
    var cut2 = cut;
    const after = ws.snapshotCut(after_arena.allocator(), io, s.work, &cut2) catch before;
    const full = quota_hit or (limits.quota_bytes > 0 and (used >= limits.quota_bytes or ws.usageQ(after, cut2, blind, limits.quota_bytes) >= limits.quota_bytes or (blind and ws.diskFull(s.work, free0, limits.quota_bytes))));
    live.finish(out.items);
    return .{
        .died = died,
        .emitted = live.fed,
        .died_before_output = died and !have_rc and !clean_exit and out.items.len == 0 and err.items.len == 0 and !timed_out and !cpu_hit and !quota_hit,
        .result = .{
            .stdout = owned(a, out.items),
            .stderr = owned(a, err.items),
            .exit_code = exit_code,
            .files = @constCast(files),
            .ms = @intCast(@max(0, p.nowMs() - t0)),
            .timed_out = timed_out or cpu_hit or xcpu,
            .killed_oom = oom,
            .truncated = truncated,
            .quota_full = full,
            .scoped = s.cg != null,
        },
    };
}

/// After the marker: stderr written just before it may still sit in the pipe.
fn drainStderr(p: *Pool, s: *Shell, a: std.mem.Allocator, err: *std.ArrayList(u8), cap: usize) void {
    _ = p;
    const fd = s.child.stderr.?.handle;
    var chunk: [65536]u8 = undefined;
    var pf = [1]libc.pollfd{.{ .fd = fd, .events = libc.POLL.IN, .revents = 0 }};
    if (libc.poll(&pf, 1, 0) <= 0) return;
    const n = libc.read(fd, &chunk, chunk.len);
    if (n <= 0) return;
    const k = @min(cap -| err.items.len, @as(usize, @intCast(n)));
    err.appendSlice(a, chunk[0..k]) catch return;
}

/// Nonblocking write of `bytes` to the shell's stdin by `deadline` (ms, pool clock).
fn sendAll(p: *Pool, child: *std.process.Child, bytes: []const u8, deadline: i64) bool {
    const fd = child.stdin.?.handle;
    const fl = libc.fcntl(fd, libc.F.GETFL, @as(c_int, 0));
    if (fl >= 0) _ = libc.fcntl(fd, libc.F.SETFL, fl | @as(c_int, @bitCast(libc.O{ .NONBLOCK = true })));
    var off: usize = 0;
    while (off < bytes.len) {
        const n = libc.write(fd, bytes[off..].ptr, bytes.len - off);
        if (n < 0 and libc.errno(n) == .AGAIN) {
            const left = deadline - p.nowMs();
            if (left <= 0) return false;
            var pf = [1]libc.pollfd{.{ .fd = fd, .events = libc.POLL.OUT, .revents = 0 }};
            _ = libc.poll(&pf, 1, @intCast(@min(left, 1000)));
            continue;
        }
        if (n < 0 and libc.errno(n) == .INTR) continue;
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}
