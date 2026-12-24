//! The commands in the background as the user sees them: rows under the composer, and /tasks.
const std = @import("std");
const Jobs = @import("../../tools/jobs.zig").Jobs;
const Chat = @import("repl.zig").Chat;
const text = @import("text.zig");
const wrap = @import("wrap.zig");
const theme = @import("theme.zig");
const took = @import("remote_info.zig").took;

/// Those that run, a '\n' after each: "⠹ job 1   cargo build --release      4m 12s".
pub fn rows(s: *Jobs, w: *std.Io.Writer, cols: usize, color: bool, spin: []const u8) !void {
    s.lock();
    defer s.busy.unlock();
    for (s.list.items) |j| {
        if (j.done.load(.acquire)) continue;
        var tb: [16]u8 = undefined;
        var nb: [300]u8 = undefined;
        const time = took(&tb, j.ms());
        const id = std.math.log10_int(j.id) + 1;
        const room = (cols -| 1) -| (2 + 4 + id + 3 + 2 + text.width(time));
        if (room < 8) continue;
        const name = wrap.truncate(&nb, j.name, room);
        try w.print("{s}{s}{s} {s}job {d}   {f}", .{ if (color) theme.heat(j.ms()) else "", spin, if (color) theme.reset else "", if (color) theme.dim else "", j.id, text.safe(name) });
        try w.splatByteAll(' ', room - text.width(name) + 2);
        try w.print("{s}{s}\n", .{ time, if (color) theme.reset else "" });
    }
}

/// "/tasks": all of them; "/tasks 2": what it printed last; "/tasks stop 2".
pub fn command(c: *Chat, arg: []const u8) !void {
    const s = (if (c.coder) |k| k.jobs else null) orelse return c.note("Nothing can run in the background here.", .{});
    var it = std.mem.tokenizeScalar(u8, arg, ' ');
    var word = it.next() orelse {
        s.lock(); // (this can be another thread than the one that adds to them: beside.zig)
        const l = c.gpa.dupe(*@import("../../tools/jobs.zig").Job, s.list.items);
        s.busy.unlock();
        const all = try l;
        defer c.gpa.free(all);
        if (all.len == 0) return c.note("Nothing runs in the background. Ctrl+B sends the running command there.", .{});
        for (all) |j| {
            var tb: [16]u8 = undefined;
            const how = if (!j.done.load(.acquire)) "runs" else if (j.got) |r| (if (r.end != .exited) "stopped" else if (r.code == 0) "done" else "failed") else |_| "failed";
            try c.note("job {d}   {s: <8}{s: >8}   {s}", .{ j.id, how, took(&tb, j.ms()), j.name });
        }
        return c.note("/jobs 1 shows what job 1 printed, /jobs stop 1 ends it.", .{});
    };
    const stop = std.mem.eql(u8, word, "stop");
    if (stop) word = it.next() orelse "";
    const j = s.get(std.fmt.parseInt(u32, word, 10) catch 0) orelse {
        if (word.len == 0) return c.note("Which one? /jobs lists them, /jobs stop 1 ends the first.", .{});
        return c.note("There is no job {s}. /jobs lists them.", .{word});
    };
    if (stop) {
        if (j.done.load(.acquire)) return c.note("Job {d} has ended already.", .{j.id});
        j.halt.store(true, .release);
        return c.note("Job {d} is being stopped.", .{j.id});
    }
    const all = printed(c, j.log.dir, j.log.name) catch "";
    defer if (all.len > 0) c.gpa.free(all);
    const t = std.mem.trimEnd(u8, all, "\r\n ");
    var from = t.len;
    for (0..20) |_| from = std.mem.lastIndexOfScalar(u8, t[0..from], '\n') orelse {
        from = 0;
        break;
    };
    try c.note("{s}", .{if (t.len == 0) "It has printed nothing so far." else std.mem.trimStart(u8, t[from..], "\n")});
}

/// (No link is followed: the file lies where commands can write.)
fn printed(c: *Chat, dir: []const u8, name: []const u8) ![]u8 {
    const d = try std.Io.Dir.cwd().openDir(c.io, dir, .{});
    defer d.close(c.io);
    const f = try @import("../../tools/beneath.zig").openRead(c.io, d, name);
    defer f.close(c.io);
    var buf: [4096]u8 = undefined;
    var r = f.reader(c.io, &buf);
    return r.interface.allocRemaining(c.gpa, .limited(64 << 20));
}

test "tasks: a row for each that runs, within the width" {
    var out = [_]@import("../../tools/jobs.zig").Job{ undefined, undefined };
    for (&out, 1..) |*j, i| {
        j.id = @intCast(i * 7);
        j.io = std.testing.io;
        j.name = "cargo build --release --workspace --all-features && cargo test --workspace -- --nocapture";
        j.done = .init(i == 2);
        j.from = @intCast(@divTrunc(std.Io.Clock.awake.now(std.testing.io).nanoseconds, std.time.ns_per_ms));
    }
    var l = [_]*@import("../../tools/jobs.zig").Job{ &out[0], &out[1] };
    var s: Jobs = .{ .gpa = std.testing.allocator, .io = std.testing.io, .list = .initBuffer(&l) };
    s.list.items.len = 2;
    for ([_]usize{ 12, 50, 160 }) |cols| {
        var w: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer w.deinit();
        try rows(&s, &w.writer, cols, false, "*");
        try std.testing.expectEqual(@as(usize, if (cols == 12) 0 else 1), std.mem.count(u8, w.written(), "\n"));
        try std.testing.expect(text.width(std.mem.trimEnd(u8, w.written(), "\n")) < cols);
        if (cols > 12) try std.testing.expect(std.mem.startsWith(u8, w.written(), "* job 7   cargo build"));
    }
}
