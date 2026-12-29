//! Keys for other computers, each with a name so that one can be taken back alone. A key is
//! shown once, when it is made: the file has only its hash, so nobody can read it there, and
//! nothing can print it again. A key is 256 random bits, so a plain hash is enough: there is no
//! guessing it. The file is the user's alone (0600), and is read anew for each request: a key
//! that was taken back is out at once. What a key is for stands with it (`right`): "mcp" gives
//! work to Zinc (cli/mcp_server); one for that is no key to anything else.
const std = @import("std");
const private = @import("../../operating_systems/private.zig");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const start = "zinc_"; // so that a leaked one is known for what it is

pub const Key = struct { name: []const u8, sha256: []const u8, right: []const u8, made: i64 = 0 };
const Disk = struct { keys: []const Key = &.{} };

/// Who a key belongs to. `id` stays its own when a later key gets the same name.
pub const Who = struct { name: []const u8, id: []const u8, right: []const u8 };

pub const Error = error{ BadName, Taken };

pub fn validName(s: []const u8) bool {
    if (s.len == 0 or s.len > 40) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

pub fn list(a: Allocator, io: std.Io, file: []const u8) ![]const Key {
    const s = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(1 << 20)) catch |e| return if (e == error.FileNotFound) &.{} else e;
    return (try std.json.parseFromSliceLeaky(Disk, a, s, .{ .ignore_unknown_fields = true })).keys;
}

fn save(a: Allocator, io: std.Io, file: []const u8, keys: []const Key) !void {
    if (std.fs.path.dirname(file)) |d| try private.dirPath(io, d);
    try private.replace(io, file, try std.json.Stringify.valueAlloc(a, Disk{ .keys = keys }, .{ .whitespace = .indent_2 }));
}

/// A new key. This is the only time it can be seen.
pub fn make(a: Allocator, io: std.Io, file: []const u8, name: []const u8, right: []const u8) ![]const u8 {
    if (!validName(name)) return error.BadName;
    const old = try list(a, io, file);
    for (old) |k| if (std.ascii.eqlIgnoreCase(k.name, name)) return error.Taken;
    var raw: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &raw);
    try io.randomSecure(&raw);
    const key = try std.fmt.allocPrint(a, start ++ "{x}", .{&raw});
    const all = try a.alloc(Key, old.len + 1);
    @memcpy(all[0..old.len], old);
    all[old.len] = .{ .name = name, .sha256 = try a.dupe(u8, &hex(key)), .right = right, .made = @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s)) };
    try save(a, io, file, all);
    return key;
}

/// False: there is none of this name.
pub fn remove(a: Allocator, io: std.Io, file: []const u8, name: []const u8) !bool {
    var left: std.ArrayList(Key) = .empty;
    const old = try list(a, io, file);
    for (old) |k| if (!std.ascii.eqlIgnoreCase(k.name, name)) try left.append(a, k);
    if (left.items.len == old.len) return false;
    try save(a, io, file, left.items);
    return true;
}

fn hex(key: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    Sha256.hash(key, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

/// Whose key this is. Every key is compared, and each in the same time, right or wrong.
pub fn who(a: Allocator, io: std.Io, file: []const u8, given: []const u8) !?Who {
    const h = hex(given);
    var hit: ?Who = null;
    for (try list(a, io, file)) |k| {
        if (k.sha256.len != h.len) continue;
        if (std.crypto.timing_safe.eql([64]u8, h, k.sha256[0..64].*)) hit = .{ .name = k.name, .id = k.sha256[0..16], .right = k.right };
    }
    return hit;
}

/// Whether a key that was let in is still one.
pub fn stands(a: Allocator, io: std.Io, file: []const u8, id: []const u8) bool {
    for (list(a, io, file) catch return false) |k| if (std.mem.startsWith(u8, k.sha256, id) and id.len > 0) return true;
    return false;
}

test "keyring: shown once, kept as a hash in the user's own file, taken back alone" {
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const file = try std.fs.path.join(a, &.{ try t.dir.realPathFileAlloc(io, ".", a), "new/keys.json" });
    try std.testing.expect(try who(a, io, file, "zinc_x") == null);
    const x = try make(a, io, file, "laptop", "mcp");
    const y = try make(a, io, file, "phone", "watch");
    try std.testing.expect(x.len == start.len + 64 and !std.mem.eql(u8, x, y));
    const disk = try std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(1 << 16));
    for ([_][]const u8{ x, x[start.len..], y }) |k| try std.testing.expect(std.mem.indexOf(u8, disk, k) == null);
    if (@import("builtin").os.tag != .windows) try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), (try std.Io.Dir.cwd().statFile(io, file, .{})).permissions.toMode() & 0o777);
    const w = (try who(a, io, file, x)).?;
    try std.testing.expectEqualStrings("laptop", w.name);
    try std.testing.expectEqualStrings("watch", (try who(a, io, file, y)).?.right);
    for ([_][]const u8{ "", "zinc_", x[0 .. x.len - 1], "ZINC_", disk[0..20], w.id, &hex(x) }) |bad| try std.testing.expect(try who(a, io, file, bad) == null);
    try std.testing.expectError(error.Taken, make(a, io, file, "Laptop", "mcp"));
    for ([_][]const u8{ "", "a b", "a/b", "\"" }) |n| try std.testing.expectError(error.BadName, make(a, io, file, n, "mcp"));
    try std.testing.expect(stands(a, io, file, w.id));
    try std.testing.expect(try remove(a, io, file, "laptop") and !try remove(a, io, file, "laptop"));
    try std.testing.expect(try who(a, io, file, x) == null and !stands(a, io, file, w.id) and !stands(a, io, file, ""));
    try std.testing.expect(try who(a, io, file, y) != null);
    // a new key of an old name is another one
    _ = try make(a, io, file, "laptop", "mcp");
    try std.testing.expect(!stands(a, io, file, w.id));
}
