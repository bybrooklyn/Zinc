//! "Always" for a command, per project: kept in the user's own ~/.zinc, never in the project,
//! or a repository could allow itself something. {"/path": {"outside": ["git push"], ...}}
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const win = @import("builtin").os.tag == .windows;

pub const Rule = struct {
    text: []const u8, // rules.zig's name for a command: "git push"
    outside: bool, // of the sandbox, with the user's logins

    fn where(r: Rule) []const u8 {
        return if (r.outside) "outside" else "sandbox";
    }
};

pub const damaged_text = "~/.zinc/allowed.json cannot be read, so it is asked as if nothing were saved, and nothing is saved over it. Mend the file, or delete it.";

fn load(a: Allocator, io: std.Io, file: []const u8) !Value {
    const none: Value = .{ .object = .empty };
    const s = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(1 << 20)) catch |e| return if (e == error.FileNotFound) none else e;
    if (std.mem.trim(u8, s, " \t\r\n").len == 0) return none;
    const v = std.json.parseFromSliceLeaky(Value, a, s, .{}) catch return error.Damaged;
    return if (v == .object) v else error.Damaged;
}

/// The file is there and cannot be read: said at the start, as of settings.json.
pub fn damaged(a: Allocator, io: std.Io, file: []const u8) bool {
    return if (load(a, io, file)) |_| false else |e| e == error.Damaged;
}

/// A project's rules; `project` is its real path.
pub fn list(a: Allocator, io: std.Io, file: []const u8, project: []const u8) ![]const Rule {
    var out: std.ArrayList(Rule) = .empty;
    const all = load(a, io, file) catch |e| return if (e == error.Damaged) &.{} else e;
    const p = all.object.get(project) orelse return &.{};
    if (p != .object) return &.{};
    for ([_]bool{ true, false }) |o| if (p.object.get((Rule{ .text = "", .outside = o }).where())) |l| if (l == .array) for (l.array.items) |x| if (x == .string) try out.append(a, .{ .text = x.string, .outside = o });
    return out.items;
}

pub fn has(rules: []const Rule, text: []const u8, outside: bool) bool {
    for (rules) |r| if (r.outside == outside and std.mem.eql(u8, r.text, text)) return true;
    return false;
}

pub fn add(a: Allocator, io: std.Io, file: []const u8, project: []const u8, r: Rule) !void {
    return change(a, io, file, project, r, true);
}

pub fn remove(a: Allocator, io: std.Io, file: []const u8, project: []const u8, r: Rule) !void {
    return change(a, io, file, project, r, false);
}

fn change(a: Allocator, io: std.Io, file: []const u8, project: []const u8, r: Rule, keep: bool) !void {
    var all = try load(a, io, file);
    var p: Value = all.object.get(project) orelse .null;
    if (p != .object) p = .{ .object = .empty };
    var l: std.json.Array = .init(a);
    if (p.object.get(r.where())) |old| if (old == .array) for (old.array.items) |x| if (x == .string and !std.mem.eql(u8, x.string, r.text)) try l.append(x);
    if (keep) try l.append(.{ .string = r.text });
    try p.object.put(a, r.where(), .{ .array = l });
    try all.object.put(a, project, p);
    const tmp = try std.fmt.allocPrint(a, "{s}.{d}", .{ file, std.Io.Clock.real.now(io).nanoseconds });
    {
        const f = try std.Io.Dir.cwd().createFile(io, tmp, .{ .exclusive = true, .permissions = if (win) .default_file else .fromMode(0o600) });
        defer f.close(io);
        errdefer std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
        try f.writeStreamingAll(io, try std.json.Stringify.valueAlloc(a, all, .{ .whitespace = .indent_1 }));
    }
    try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), file, io);
}

test "allowed: by project, in and out of the sandbox, 0600, and gone again" {
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const file = try std.fs.path.join(a, &.{ try t.dir.realPathFileAlloc(io, ".", a), "allowed.json" });
    try std.testing.expectEqual(@as(usize, 0), (try list(a, io, file, "/p")).len);
    for ([_]Rule{ .{ .text = "git push", .outside = true }, .{ .text = "npm test", .outside = false }, .{ .text = "git push", .outside = true } }) |r| try add(a, io, file, "/p", r);
    try add(a, io, file, "/q", .{ .text = "make install", .outside = true });
    const l = try list(a, io, file, "/p");
    try std.testing.expectEqual(@as(usize, 2), l.len);
    try std.testing.expect(has(l, "git push", true) and !has(l, "git push", false) and has(l, "npm test", false) and !has(l, "make install", true));
    if (!win) try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try t.dir.statFile(io, "allowed.json", .{})).permissions.toMode())) & 0o777);
    try remove(a, io, file, "/p", .{ .text = "git push", .outside = true });
    try std.testing.expectEqual(@as(usize, 1), (try list(a, io, file, "/p")).len);
    try t.dir.writeFile(io, .{ .sub_path = "allowed.json", .data = "not json" });
    try std.testing.expectEqual(@as(usize, 0), (try list(a, io, file, "/p")).len);
    // what cannot be read is not written over: the rules in it are the user's
    for ([_][]const u8{ "{\"/q\": {\"outside\": [\"make\"", "[]" }) |bad| {
        try t.dir.writeFile(io, .{ .sub_path = "allowed.json", .data = bad });
        if (add(a, io, file, "/p", .{ .text = "git push", .outside = true })) |_| return error.TestUnexpectedResult else |_| {}
        try std.testing.expectEqualStrings(bad, try t.dir.readFileAlloc(io, "allowed.json", a, .limited(1 << 10)));
    }
    try t.dir.writeFile(io, .{ .sub_path = "allowed.json", .data = "\n" }); // (nothing in it: nothing to lose)
    try add(a, io, file, "/p", .{ .text = "git push", .outside = true });
}
