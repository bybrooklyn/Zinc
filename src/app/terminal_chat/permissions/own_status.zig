//! Parts of the status line that are the user's own commands: ~/.zinc/status.json, {"name": "command"}.
//! A command runs only once the user has allowed it in /config, for this project, with the scripts it
//! names as they were then (as a hook: hooks.zig). Anyone may write status.json; allowed.json is asked for.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const allowed = @import("allowed.zig");
const hooks = @import("../extensions/hooks.zig");
const text = @import("../screen/text.zig");
const term = @import("../screen/term.zig");
const Part = @import("status.zig").Part;

pub const most = 4;
const often = 10_000; // ms between two runs of a command
const first: usize = @backingInt(Part.own1);

pub const Def = struct { name: []const u8, command: []const u8 };

/// The part that `w` names.
pub fn named(mine: []const Def, w: []const u8) ?Part {
    for (mine, 0..) |d, i| if (std.mem.eql(u8, d.name, w)) return @fromBackingInt(@intCast(first + i));
    return null;
}

fn plain(name: []const u8) bool {
    if (name.len == 0 or name.len > 20 or std.meta.stringToEnum(Part, name) != null) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return false;
    return true;
}

/// What allowed.json holds for it: the command and the sum of the scripts in the project that it names.
fn rule(a: Allocator, io: std.Io, d: Def, root: []const u8) ![]const u8 {
    const files = try hooks.filesOf(a, io, root, d.command);
    return std.fmt.allocPrint(a, "the status part {s} ({x}): {s}", .{ d.name, hooks.sumOf(io, files), d.command });
}

fn may(a: Allocator, io: std.Io, d: Def, root: []const u8, allow: []const u8) bool {
    if (root.len == 0 or allow.len == 0) return false;
    const r = rule(a, io, d, root) catch return false;
    return allowed.has(allowed.list(a, io, allow, root) catch return false, r, true);
}

pub fn permit(a: Allocator, io: std.Io, d: Def, root: []const u8, allow: []const u8) !void {
    try allowed.add(a, io, allow, root, .{ .text = try rule(a, io, d, root), .outside = true });
}

const State = enum(u8) { idle, running, done };

/// One per place on the line. The thread writes `next` while `state` is running and nobody else does.
const Slot = struct {
    state: std.atomic.Value(State) = .init(.idle),
    next: [128]u8 = undefined,
    nn: usize = 0,
    cmd: [512]u8 = undefined,
    dir: [std.fs.max_path_bytes]u8 = undefined,
};
var slots: [most]Slot = @splat(.{});

pub const Parts = struct {
    store: [most * 560]u8 = undefined,
    d: [most]Def = undefined,
    n: usize = 0,
    ok: [most]bool = @splat(false),
    at: [most]i64 = @splat(0),
    out: [most][128]u8 = undefined,
    len: [most]usize = @splat(0),

    pub fn defs(p: *const Parts) []const Def {
        return p.d[0..p.n];
    }

    pub fn of(p: *const Parts, part: Part) ?Def {
        const i = std.math.sub(usize, @backingInt(part), first) catch return null;
        return if (i < p.n) p.d[i] else null;
    }

    /// As written in chat.status.
    pub fn word(p: *const Parts, part: Part) []const u8 {
        return if (p.of(part)) |d| d.name else @tagName(part);
    }

    /// As /config names it; "": a place nothing is in.
    pub fn label(p: *const Parts, part: Part) []const u8 {
        return if (p.of(part)) |d| d.name else part.label();
    }

    pub fn wants(p: *const Parts, a: Allocator, io: std.Io, part: Part, root: []const u8, allow: []const u8) []const u8 {
        const d = p.of(part) orelse return "";
        return if (may(a, io, d, root, allow)) "" else ", not allowed yet";
    }

    pub fn read(p: *Parts, a: Allocator, io: std.Io, file: []const u8) void {
        p.n = 0;
        p.len = @splat(0);
        p.at = @splat(0);
        const s = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(1 << 14)) catch return;
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, s, .{}) catch return;
        if (v != .object) return;
        var used: usize = 0;
        for (v.object.keys(), v.object.values()) |k, c| {
            if (p.n == most) break;
            if (!plain(k) or c != .string or c.string.len == 0 or c.string.len > 512) continue;
            const name = p.store[used..][0..k.len];
            @memcpy(name, k);
            const command = p.store[used + k.len ..][0..c.string.len];
            @memcpy(command, c.string);
            used += k.len + c.string.len;
            p.d[p.n] = .{ .name = name, .command = command };
            p.n += 1;
        }
    }

    /// Starts what is due among the parts that show and are allowed.
    pub fn run(p: *Parts, gpa: Allocator, io: std.Io, root: []const u8, allow: []const u8, shown: []const Part, now: i64) void {
        if (builtin.os.tag == .windows) return;
        var ar: std.heap.ArenaAllocator = .init(gpa);
        defer ar.deinit();
        for (p.defs(), 0..) |d, i| {
            if (std.mem.indexOfScalar(Part, shown, @fromBackingInt(@intCast(first + i))) == null) continue;
            p.ok[i] = may(ar.allocator(), io, d, root, allow);
            const s = &slots[i];
            if (!p.ok[i] or (p.at[i] != 0 and now - p.at[i] < often) or s.state.load(.acquire) != .idle) continue;
            if (root.len > s.dir.len) continue;
            p.at[i] = now;
            @memcpy(s.cmd[0..d.command.len], d.command);
            @memcpy(s.dir[0..root.len], root);
            s.state.store(.running, .release);
            const t = std.Thread.spawn(.{}, ask, .{ io, s, d.command.len, root.len }) catch {
                s.state.store(.idle, .release);
                continue;
            };
            t.detach();
        }
    }

    fn ask(io: std.Io, s: *Slot, cmd: usize, dir: usize) void {
        defer term.ring();
        defer s.state.store(.done, .release);
        s.nn = 0;
        const a = std.heap.smp_allocator;
        const r = std.process.run(a, io, .{
            .argv = &.{ "/bin/sh", "-c", s.cmd[0..cmd] },
            .cwd = .{ .path = s.dir[0..dir] },
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } },
        }) catch return;
        defer a.free(r.stdout);
        defer a.free(r.stderr);
        const line = std.mem.trim(u8, std.mem.sliceTo(r.stdout, '\n'), " \t\r");
        const kept = @import("../screen/wrap.zig").truncate(&s.next, line, 30);
        if (kept.ptr != &s.next) @memcpy(s.next[0..kept.len], kept);
        s.nn = kept.len;
    }

    /// Takes what has come back.
    pub fn take(p: *Parts) void {
        for (&slots, 0..) |*s, i| {
            if (s.state.load(.acquire) != .done) continue;
            @memcpy(p.out[i][0..s.nn], s.next[0..s.nn]);
            p.len[i] = s.nn;
            s.state.store(.idle, .release);
        }
    }

    pub fn write(p: *const Parts, w: *std.Io.Writer, part: Part) void {
        const d = p.of(part) orelse return;
        const i = @backingInt(part) - first;
        if (!p.ok[i]) return w.print("{s}: allow in /config", .{d.name}) catch {};
        if (p.len[i] > 0) w.print("{f}", .{text.safe(p.out[i][0..p.len[i]])}) catch {};
    }
};

test "own status parts: names, and nothing runs until the same command was allowed" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const file = try std.fs.path.join(a, &.{ root, "status.json" });
    const allow = try std.fs.path.join(a, &.{ root, "allowed.json" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "status.json", .data = "{\"model\":\"x\",\"a b\":\"x\",\"stash\":\"./s.sh\"}" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "s.sh", .data = "echo 1\n" });
    var p: Parts = .{};
    p.read(a, t.io, file);
    try t.expectEqual(@as(usize, 1), p.defs().len);
    try t.expectEqual(Part.own1, named(p.defs(), "stash").?);
    const d = p.defs()[0];
    try t.expect(!may(a, t.io, d, root, allow));
    try permit(a, t.io, d, root, allow);
    try t.expect(may(a, t.io, d, root, allow));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "s.sh", .data = "echo 2\n" });
    try t.expect(!may(a, t.io, d, root, allow));
    try t.expect(!may(a, t.io, .{ .name = "stash", .command = "rm x" }, root, allow));
}
