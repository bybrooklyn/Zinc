//! MCP tools that come or change while `zn serve` runs. A server that was not up at the start (npx
//! before there is a network) is tried again in the background, ever more rarely; one that says that
//! its tools changed is asked for them. The next turn has them, a running one keeps its own list.
//! (What a server says between two calls is read at the next call.)
//!
//! The tools stand at the head of the prompt, so a new list costs each chat one full read. That is
//! why a server that is only gone for a while keeps its tools, and why changes are counted.
const std = @import("std");
const Runtime = @import("../tools.zig").Runtime;
const Registry = @import("../tool.zig").Registry;
const builtins = @import("../builtins.zig");
const Manager = builtins.mcp.Manager;

const Late = @This();

const tries = 10; // after 2 s, 4 s, 8 s ...: the last about half an hour after the start
const max_lists = 32; // a server whose tools change all the time: the last list stays

rt: *Runtime,
m: *Manager,
arena: std.heap.ArenaAllocator, // the lists, all kept: a turn may still hold an old one
seen: ?[*]const builtins.mcp.ToolDef = null,
lists: usize = 0,
first: std.Io.Duration = .fromSeconds(2),
stopping: std.atomic.Value(bool) = .init(false),
th: ?std.Thread = null,

/// `rt.reg` has the tools of `m`'s first catalog already. Without a thread the tools stay as they are.
pub fn start(l: *Late) void {
    l.seen = (l.m.catalog orelse return).ptr;
    l.th = std.Thread.spawn(.{}, run, .{l}) catch null;
}

/// Before the manager goes, and after the last turn.
pub fn stop(l: *Late) void {
    l.stopping.store(true, .release);
    l.m.news.set(l.m.io);
    if (l.th) |t| t.join();
    l.th = null;
    l.arena.deinit();
}

fn run(l: *Late) void {
    var n: u5 = 0;
    while (true) {
        const wait: std.Io.Timeout = if (n < tries and l.m.waits()) .{ .duration = .{ .raw = .fromNanoseconds(l.first.nanoseconds << n), .clock = .awake } } else .none;
        const again = if (l.m.news.waitTimeout(l.m.io, wait)) |_| false else |_| true;
        if (l.stopping.load(.acquire)) return;
        l.m.news.reset();
        n += @intFromBool(again);
        l.look(again) catch |e| std.debug.print("zn: the MCP tools stay as they were ({s})\n", .{@errorName(e)});
    }
}

/// Makes the tools of today `rt`'s, if they are others. `again`: also ask the servers.
fn look(l: *Late, again: bool) !void {
    if (again) {
        l.m.startAll(); // here, where no search for tools waits for it
        l.m.stale.store(true, .release);
    }
    const now = (try l.m.catalogAll()).ptr;
    if (now == l.seen.? or l.lists == max_lists) return;
    const a = l.arena.allocator();
    const reg = try a.create(Registry);
    reg.* = .{ .gpa = a };
    for (l.rt.reg.list.items) |t| if (t.ctx != @as(?*anyopaque, l.m)) try reg.add(t);
    const own = reg.list.items.len;
    try builtins.addMcp(reg, a, l.m);
    l.rt.now.store(reg, .release);
    l.seen = now;
    l.lists += 1;
    std.debug.print("zn: the MCP tools changed: {d} now\n", .{reg.list.items.len - own});
}

const testing = std.testing;

fn until(l: *Late, name: []const u8, there: bool) !void {
    for (0..2000) |_| {
        if ((l.rt.tools().find(name) != null) == there) return;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestTimedOut;
}

test "mcp late: a server that comes up later, or changes its tools, has them in the next turn" {
    std.Io.Dir.cwd().access(testing.io, "/usr/bin/python3", .{}) catch return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const script = try std.fmt.allocPrint(a, "{s}/fake.py", .{root}); // not there yet
    var m = try Manager.init(testing.allocator, testing.io, &.{.{ .name = "s", .command = "/usr/bin/python3", .args = &.{script}, .env = &.{.{ .name = "FAKE_TOGGLE", .value = "1" }} }});
    defer m.deinit();
    var rt: Runtime = .{ .reg = .{ .gpa = testing.allocator } };
    defer rt.reg.deinit();
    try rt.reg.add(.{ .name = "own", .description = "", .schema = "{}", .call = undefined });
    try builtins.addMcp(&rt.reg, a, &m);
    var l: Late = .{ .rt = &rt, .m = &m, .arena = .init(testing.allocator), .first = .fromMilliseconds(300) };
    l.start();
    defer l.stop();
    const old = rt.tools();
    try testing.expectEqual(@as(usize, 1), old.list.items.len);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fake.py", .data = @embedFile("../../tests/testdata/mcp_fake.py") });
    try until(&l, "mcp__s__echo", true);
    try testing.expect(rt.tools().find("own") != null and rt.tools().find("mcp__s__more") == null);
    try testing.expectEqual(@as(usize, 1), old.list.items.len); // a running turn's list stays

    // it has one tool more, says so, and later one less
    for ([_]bool{ true, false }) |there| {
        (try m.call("mcp__s__toggle", "{}")).deinit(testing.allocator);
        try until(&l, "mcp__s__more", there);
    }
    // a server that is gone keeps its tools, and a call brings it back
    const last = rt.tools();
    try testing.expectError(error.ServerDied, m.call("mcp__s__crash", "{}"));
    try tmp.dir.deleteFile(testing.io, "fake.py");
    m.stale.store(true, .release);
    try testing.expectEqual(@as(usize, 6), (try m.catalogAll()).len);
    try testing.expect(m.waits());
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fake.py", .data = @embedFile("../../tests/testdata/mcp_fake.py") });
    (try m.call("mcp__s__echo", "{\"text\":\"x\"}")).deinit(testing.allocator);
    try testing.expectEqual(last, rt.tools()); // the same tools: no new list
}
