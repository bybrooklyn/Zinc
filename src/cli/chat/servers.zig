//! The language servers of a chat (tools/lsp.zig): one starts with the first change to a file of its
//! language, and what it finds new goes into that change's own result, so the model mends it without
//! a reply in between. The change waits 1.5 s at the most, and not at all for a server that took
//! longer the last time: then it stands under the next result.
//! They run where run_command does and by its rules: one that runs code of the project (Rust's build
//! scripts) does not start in Manual unless that is allowed for good, none while planning, and none
//! that a plugin or a hook refuses. None starts that would push the model out of memory.
const std = @import("std");
const lsp = @import("../../tools/lsp.zig");
const table = @import("../../tools/lsp_servers.zig");
const shell = @import("../../tools/shell.zig");
const errors = @import("../../tools/errors.zig");
const settings = @import("../../tools/settings.zig");
const check = @import("check.zig");
const Plan = @import("../../tools/project.zig").Project.Plan;
const Result = @import("../../tools/tool.zig").Result;
const Coder = @import("coder.zig").Coder;
const Sink = @import("turn.zig").Sink;
const Allocator = std.mem.Allocator;

const wait_ms = 1500;
const most = 3; // at once
const spare_mb = 2048; // stay free for the user's programs

pub const Pool = struct {
    live: std.ArrayList(Live) = .empty,
    n: u32 = 0,

    const Live = struct {
        s: *const table.Server,
        dir: []const u8, // whole
        k: ?*lsp.Client = null,
        fell: u8 = 0, // times it ended by itself
        no: []const u8 = "", // why there is none
        said: bool = false, // the user knows that
        asked: i64 = 0,
    };

    pub fn deinit(p: *Pool, gpa: Allocator) void {
        for (p.live.items) |*x| {
            if (x.k) |k| k.deinit();
            gpa.free(x.dir);
            gpa.free(x.no);
        }
        p.live.deinit(gpa);
        p.* = .{};
    }

    fn refuse(x: *Live, gpa: Allocator, why: []const u8) !void {
        const own = try gpa.dupe(u8, why);
        gpa.free(x.no);
        x.no = own;
    }
};

pub fn on(c: *const Coder) bool {
    return (settings.lsp() or (@import("builtin").is_test and table.stand_in != null)) and !c.helper and c.cache != null and !c.bare() and !c.planning;
}

/// Makes the change as `make` does, and adds what a server finds.
pub fn change(c: *Coder, a: Allocator, plan: Plan, sink: Sink, make: *const fn (*Coder, Allocator, Plan, Sink) anyerror!Result) !Result {
    const s = table.of(plan.rel) orelse return make(c, a, plan, sink);
    const x = try of(c, a, s, plan.rel, sink);
    const k = x.k orelse {
        var r = try make(c, a, plan, sink);
        if (r.ok and x.no.len > 0 and !x.said) {
            x.said = true;
            r.summary = try std.fmt.allocPrint(a, "{s}. {s} did not start: {s}", .{ std.mem.trimEnd(u8, r.summary, "."), s.name, x.no });
        }
        return r;
    };
    const more = check.later(c, a, plan.rel, false); // of the same reply: it may not fit together yet
    const took = k.took();
    const quick = took == null or took.? < wait_ms;
    // when it answers in time the check of the one file says nothing that it does not
    var r = if (took != null and quick and !more) blk: {
        const was = c.project.own_check;
        c.project.own_check = false;
        defer c.project.own_check = was;
        break :blk try c.project.commit(a, plan);
    } else try make(c, a, plan, sink);
    if (!r.ok) return r;
    const seq = try k.change(.{ .path = try std.fs.path.join(a, &.{ c.project.root, plan.rel }), .before = plan.before, .after = plan.after, .said = try lines(c, a, plan.rel, r.text) });
    if (more or !quick or !(k.wait(seq, wait_ms, sink.stop, sink.ctx) or k.some(seq))) return r;
    const n = try k.take(a);
    const text = try say(c, a, s.name, n, false);
    if (text.len == 0) return r;
    r.text = try std.fmt.allocPrint(a, "{s}\n{s}", .{ r.text, text });
    if (n.n > 0) r.summary = try std.fmt.allocPrint(a, "{s}, with {d} new error{s}", .{ std.mem.trimEnd(u8, r.summary, "."), n.n, if (n.n == 1) "" else "s" });
    return r;
}

/// What came too late for the change it is about. "": nothing.
pub fn news(c: *Coder, a: Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (c.servers.live.items) |x| {
        const k = x.k orelse continue;
        if (!k.waiting()) continue;
        const n = try k.take(a);
        if (n.n > 0) try out.print(a, "{s}\n", .{try say(c, a, x.s.name, n, true)});
    }
    return out.items;
}

fn say(c: *Coder, a: Allocator, name: []const u8, n: lsp.News, late: bool) ![]const u8 {
    const one = n.n == 1;
    const still = if (n.still_n == 0) "" else try std.fmt.allocPrint(a, "{d} error{s} from before {s} still there: {s}", .{ n.still_n, if (n.still_n == 1) "" else "s", if (n.still_n == 1) "is" else "are", n.still });
    if (n.n > 0) {
        const f = try errors.find(a, n.raw, c.project.root);
        const told = try errors.tell(a, f.lines, f.all, c.project.root, c.project.io);
        return std.fmt.allocPrint(a, "[{s} finds {d} error{s} that {s} not there before{s}]\n{s}{s}{s}{s}", .{ name, n.n, if (one) "" else "s", if (one) "was" else "were", if (late) " your last change" else "", told, if (still.len > 0) "\n[" else "", still, if (still.len > 0) "]" else "" });
    }
    if (late or !n.whole) return "";
    if (still.len > 0) return std.fmt.allocPrint(a, "[{s} finds nothing new. {s}]", .{ name, still });
    return if (n.clear) std.fmt.allocPrint(a, "[{s} finds no errors any more. No test has run]", .{name}) else "";
}

/// The lines of the file whose errors stand in the result already.
fn lines(c: *Coder, a: Allocator, rel: []const u8, text: []const u8) ![]const u32 {
    if (std.mem.indexOf(u8, text, "error") == null) return &.{};
    var out: std.ArrayList(u32) = .empty;
    for ((try errors.find(a, text, c.project.root)).all) |b| if (b.line > 0 and std.mem.eql(u8, b.file, rel)) try out.append(a, b.line);
    return out.items;
}

/// The server for a file: the one that runs, or a new one, or why there is none.
fn of(c: *Coder, a: Allocator, s: *const table.Server, rel: []const u8, sink: Sink) !*Pool.Live {
    const gpa = c.project.gpa;
    const p = &c.servers;
    const dir = try std.fs.path.join(a, &.{ c.project.root, try rootOf(c, a, s, rel) });
    const at = std.mem.trimEnd(u8, dir, "/.");
    const now = shell.ms(c.project.io);
    const x = for (p.live.items) |*x| {
        if (x.s == s and std.mem.eql(u8, x.dir, at)) break x;
    } else blk: {
        const own = try gpa.dupe(u8, at);
        errdefer gpa.free(own);
        try p.live.append(gpa, .{ .s = s, .dir = own });
        break :blk &p.live.items[p.live.items.len - 1];
    };
    defer x.asked = now;
    if (x.k) |k| {
        if (!k.done.load(.acquire)) return x;
        if (!k.idle) {
            x.fell += 1;
            try Pool.refuse(x, gpa, k.why);
        }
        k.deinit();
        x.k = null;
    }
    if (x.fell > 1 or (x.fell == 1 and std.mem.indexOf(u8, x.no, "memory") != null)) return x; // once more, and no third time
    const cmd = try table.command(a, c.project.io, s) orelse return x; // the user has none: nothing to say
    const plain = s.cmds[0][0 .. std.mem.indexOfScalar(u8, s.cmds[0], ' ') orelse s.cmds[0].len];
    if (!try check.mayRun(c, a, plain, s.pure, sink)) return x;
    const free = room(c, a);
    const fit = switch (try table.fit(a, c.project.io, s, x.dir, c.cache.?, c.home, free)) {
        .ok => |f| f,
        .needs => |mb| {
            try Pool.refuse(x, gpa, try std.fmt.allocPrint(a, "it needs some {d} MB of memory here, and {d} MB are free beside the model", .{ mb, free }));
            return x;
        },
    };
    fewer(p, x);
    p.n += 1;
    x.k = lsp.Client.start(gpa, c.project.io, .{
        .server = s,
        .command = cmd,
        .root = c.project.root,
        .dir = x.dir,
        .cache = c.cache.?,
        .tmp = try std.fmt.allocPrint(a, "{s}-lsp-{d}-{d}", .{ c.cache.?, @import("../../sys/pc.zig").c.getpid(), p.n }),
        .home = c.home,
        .held = c.held,
        .mem_mb = @min(s.most_mb, free, @max(fit.mb * 2, 1024)),
        .init = fit.init,
        .own_crates = fit.own_crates,
    }) catch |e| {
        x.fell += 1;
        try Pool.refuse(x, gpa, @errorName(e));
        return x;
    };
    return x;
}

/// The one that was not needed for longest makes room.
fn fewer(p: *Pool, for_: *const Pool.Live) void {
    var n: usize = 0;
    var old: ?*Pool.Live = null;
    for (p.live.items) |*x| if (x.k != null and x != for_) {
        n += 1;
        if (old == null or x.asked < old.?.asked) old = x;
    };
    if (n < most) return;
    old.?.k.?.deinit();
    old.?.k = null;
}

/// The outermost folder from the project's own down to the file that has a mark of the server's.
fn rootOf(c: *Coder, a: Allocator, s: *const table.Server, rel: []const u8) ![]const u8 {
    var end: usize = 0;
    while (true) {
        const d = if (end == 0) "." else rel[0..end];
        var it = std.mem.tokenizeScalar(u8, s.marks, ' ');
        while (it.next()) |m| if (c.project.dir.access(c.project.io, try std.fs.path.join(a, &.{ d, m }), .{})) |_| return d else |_| {};
        end = std.mem.indexOfScalarPos(u8, rel, if (end == 0) 0 else end + 1, '/') orelse return ".";
    }
}

/// MB that a server may have: what is free without the pages of the model's files, which are free
/// only by name, and without what the user's other programs should find.
fn room(c: *Coder, a: Allocator) u32 {
    const free = (if (@import("../../sys/os.zig").macMem()) |m| m.avail else shell.available(c.project.io)) >> 20;
    const model = if (c.chat) |x| modelMb(a, c.project.io, x.server.port) else 0;
    return @intCast(@min(free -| model -| spare_mb, std.math.maxInt(u32)));
}

fn modelMb(a: Allocator, io: std.Io, port: u16) u64 {
    const running = @import("../running.zig");
    const h = running.probe(a, port) orelse return 0;
    const pid = h.get("pid") orelse return 0;
    if (pid != .integer or pid.integer <= 0 or pid.integer > std.math.maxInt(i32) or !running.alive(@intCast(pid.integer))) return 0; // on another computer
    var b: [4096]u8 = undefined;
    const path = std.fmt.allocPrint(a, "/proc/{d}/status", .{pid.integer}) catch return 0;
    const s = std.Io.Dir.cwd().readFile(io, path, &b) catch return 0;
    return (field(s, "RssFile:") -| field(s, "VmLck:")) >> 10;
}

fn field(s: []const u8, name: []const u8) u64 {
    const at = std.mem.indexOf(u8, s, name) orelse return 0;
    var it = std.mem.tokenizeAny(u8, s[at + name.len ..], " \t");
    return std.fmt.parseInt(u64, it.next() orelse return 0, 10) catch 0;
}

test "servers: what the model hears of what one finds" {
    var h: @import("ground_test.zig").House = undefined;
    try h.init();
    defer h.deinit();
    const a = h.ar.allocator();
    const eq = std.testing.expectEqualStrings;
    try eq("[clangd finds nothing new. 1 error from before is still there: a.c:3]", try say(&h.k, a, "clangd", .{ .still = "a.c:3", .still_n = 1, .whole = true }, false));
    try eq("[clangd finds no errors any more. No test has run]", try say(&h.k, a, "clangd", .{ .clear = true, .whole = true }, false));
    for ([_]lsp.News{ .{ .whole = true }, .{ .still = "a.c:3", .still_n = 1 } }) |n| try eq("", try say(&h.k, a, "clangd", n, false));
    const s = try say(&h.k, a, "clangd", .{ .raw = "x.c:2:5: error: no such name\nx.c:9:1: error: too few arguments\n", .n = 2, .still = "a.c:3", .still_n = 1, .whole = true }, true);
    try std.testing.expect(std.mem.startsWith(u8, s, "[clangd finds 2 errors that were not there before your last change]\nx.c:2:5: error: no such name\n"));
    try std.testing.expect(std.mem.endsWith(u8, s, "\n[1 error from before is still there: a.c:3]"));
}

test {
    _ = @import("servers_test.zig");
}
