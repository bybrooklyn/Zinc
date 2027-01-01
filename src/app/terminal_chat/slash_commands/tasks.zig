//! The commands in the background as the user sees them: in the list under the composer, and /jobs.
const std = @import("std");
const Jobs = @import("../../../agent_tools/shell/jobs.zig").Jobs;
const Job = @import("../../../agent_tools/shell/jobs.zig").Job;
const Chat = @import("../repl.zig").Chat;
const Item = @import("../screen/under.zig").Item;
const took = @import("../who_answers/remote_info.zig").took;

/// Those that run, for the list (under.zig), or those behind number `after` that have ended, the newest
/// first.
pub fn list(s: *Jobs, a: std.mem.Allocator, out: *std.ArrayList(Item), after: ?u32) !void {
    const old = after != null;
    s.lock();
    defer s.busy.unlock();
    const all = s.list.items;
    for (0..all.len) |i| {
        const j = if (old) all[all.len - 1 - i] else all[i];
        if (j.done.load(.acquire) != old or j.id <= after orelse 0) continue;
        const how = if (old) ended(j) else "";
        const name = std.mem.trim(u8, j.name[0 .. std.mem.indexOfScalar(u8, j.name, '\n') orelse j.name.len], " \t"); // already the job's short name
        try out.append(a, .{
            .key = .{ .job = true, .id = j.id },
            .name = try std.fmt.allocPrint(a, "Job {d}: {s}", .{ j.id, name[0 .. std.mem.indexOfScalar(u8, name, '\n') orelse name.len] }),
            .what = how,
            .ms = j.ms(),
            .is = if (!old) .works else if (std.mem.eql(u8, how, "done")) .done else .failed,
        });
    }
}

/// How one that is over ended.
pub fn ended(j: *const Job) []const u8 {
    const r = j.got catch return "failed";
    return if (r.end != .exited) "stopped" else if (r.code == 0) "done" else "failed";
}

/// What it has printed from byte `from` on, as much as fits.
pub fn part(j: *Job, io: std.Io, buf: []u8, from: u64) ![]const u8 {
    const d = try std.Io.Dir.cwd().openDir(io, j.log.dir, .{});
    defer d.close(io);
    const f = try @import("../../../agent_tools/files/beneath.zig").openRead(io, d, j.log.name);
    defer f.close(io);
    return buf[0..try f.readPositionalAll(io, buf, from)];
}

/// "/tasks": all of them; "/tasks 2": what it printed last; "/tasks stop 2".
pub fn command(c: *Chat, arg: []const u8) !void {
    const s = (if (c.coder) |k| k.jobs else null) orelse return c.note("Nothing can run in the background here.", .{});
    var it = std.mem.tokenizeScalar(u8, arg, ' ');
    var word = it.next() orelse {
        s.lock(); // (this can be another thread than the one that adds to them: beside.zig)
        const l = c.gpa.dupe(*Job, s.list.items);
        s.busy.unlock();
        const all = try l;
        defer c.gpa.free(all);
        if (all.len == 0) return c.note("Nothing runs in the background. Ctrl+B sends the running command there.", .{});
        for (all) |j| {
            var tb: [16]u8 = undefined;
            const how = if (!j.done.load(.acquire)) "runs" else ended(j);
            try c.note("job {d}   {s: <8}{s: >8}   {s}", .{ j.id, how, took(&tb, j.ms()), j.name });
        }
        return c.note("/jobs 1 shows what job 1 printed, /jobs stop 1 ends it.", .{});
    };
    const stop = std.mem.eql(u8, word, "stop");
    if (stop) word = it.next() orelse "";
    const j = s.get(std.fmt.parseInt(u32, word, 10) catch 0) orelse {
        if (word.len == 0) return c.note("Which job? /jobs lists them.", .{});
        return c.note("No job {s}. /jobs lists them.", .{word});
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
    try c.note("{s}", .{if (t.len == 0) "No output yet." else std.mem.trimStart(u8, t[from..], "\n")});
}

/// (No link is followed: the file lies where commands can write.)
fn printed(c: *Chat, dir: []const u8, name: []const u8) ![]u8 {
    const d = try std.Io.Dir.cwd().openDir(c.io, dir, .{});
    defer d.close(c.io);
    const f = try @import("../../../agent_tools/files/beneath.zig").openRead(c.io, d, name);
    defer f.close(c.io);
    var buf: [4096]u8 = undefined;
    var r = f.reader(c.io, &buf);
    return r.interface.allocRemaining(c.gpa, .limited(64 << 20));
}

test "tasks: those that run are in the list, with their time so far" {
    var out = [_]@import("../../../agent_tools/shell/jobs.zig").Job{ undefined, undefined };
    for (&out, 1..) |*j, i| {
        j.id = @intCast(i * 7);
        j.io = std.testing.io;
        j.name = "cargo build --release";
        if (i == 1) j.name = "Waiting for the test server to come up";
        j.done = .init(i == 2);
        j.from = @intCast(@divTrunc(std.Io.Clock.awake.now(std.testing.io).nanoseconds, std.time.ns_per_ms));
    }
    var l = [_]*@import("../../../agent_tools/shell/jobs.zig").Job{ &out[0], &out[1] };
    var s: Jobs = .{ .gpa = std.testing.allocator, .io = std.testing.io, .list = .initBuffer(&l) };
    s.list.items.len = 2;
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    var all: std.ArrayList(Item) = .empty;
    try list(&s, ar.allocator(), &all, null);
    try std.testing.expectEqual(@as(usize, 1), all.items.len);
    try std.testing.expectEqualStrings("Job 7: Waiting for the test server to come up", all.items[0].name);
    try std.testing.expect(all.items[0].key.job and all.items[0].ms.? < 60_000);
    out[1].got = error.Unfinished; // the one that has ended, for who asks
    try list(&s, ar.allocator(), &all, 14); // (it was an earlier chat's)
    try std.testing.expectEqual(@as(usize, 1), all.items.len);
    try list(&s, ar.allocator(), &all, 0);
    try std.testing.expect(all.items.len == 2 and all.items[1].key.id == 14 and all.items[1].is == .failed and std.mem.eql(u8, all.items[1].what, "failed"));
}
