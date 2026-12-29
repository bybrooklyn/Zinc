//! git's index, read as it lies on disk: gitbox.zig looks for repositories in it, listing.zig
//! for files that git holds as they are.
const std = @import("std");

pub const Entry = struct {
    path: []const u8, // from the top of the repository
    mode: u32,
    size: u32, // of the file, as it was when git last looked: with the times below git knows it again
    ino: u32,
    mtime: i64, // ns
    ctime: i64,
    oid: []const u8,

    pub fn isRepo(e: Entry) bool {
        return e.mode & 0o170000 == 0o160000;
    }
};

pub const Index = struct {
    a: std.mem.Allocator, // for the names of a version 4 index, which stand in it in pieces
    s: []const u8,
    hash: usize, // bytes of a name: 20, or 32 with SHA-256
    i: usize = 12,
    left: u32 = 0,
    ver: u32 = 0,
    name: []const u8 = "",

    pub fn init(a: std.mem.Allocator, s: []const u8, hash: usize) Index {
        if (s.len < 12 or !std.mem.startsWith(u8, s, "DIRC")) return .{ .a = a, .s = "", .hash = hash };
        return .{ .a = a, .s = s, .hash = hash, .ver = big(s, 4), .left = big(s, 8) };
    }

    pub fn next(x: *Index) !?Entry {
        if (x.left == 0) return null;
        x.left -= 1;
        const s = x.s;
        const at = x.i;
        if (at + 44 + x.hash > s.len) return null;
        const flags = std.mem.readInt(u16, s[at + 40 + x.hash ..][0..2], .big);
        var i = at + 42 + x.hash + @as(usize, if (x.ver >= 3 and flags & 0x4000 != 0) 2 else 0);
        var keep: usize = 0;
        if (x.ver == 4) { // how much of the name before it goes, then what comes instead
            if (i >= s.len) return null;
            var n: usize = s[i] & 127;
            while (s[i] & 128 != 0 and i + 1 < s.len) {
                i += 1;
                n = ((n +% 1) << 7) + (s[i] & 127);
            }
            i += 1;
            keep = x.name.len -| n;
        }
        const end = std.mem.indexOfScalarPos(u8, s, @min(i, s.len), 0) orelse return null;
        x.name = if (x.ver == 4) try std.mem.concat(x.a, u8, &.{ x.name[0..keep], s[i..end] }) else s[i..end];
        x.i = if (x.ver == 4) end + 1 else at + ((end - at + 8) & ~@as(usize, 7));
        return .{
            .path = x.name,
            .ctime = time(s, at),
            .mtime = time(s, at + 8),
            .ino = big(s, at + 20),
            .mode = big(s, at + 24),
            .size = big(s, at + 36),
            .oid = s[at + 40 ..][0..x.hash],
        };
    }
};

fn big(s: []const u8, i: usize) u32 {
    return std.mem.readInt(u32, s[i..][0..4], .big);
}

fn time(s: []const u8, i: usize) i64 {
    return @as(i64, big(s, i)) * std.time.ns_per_s + big(s, i + 4);
}

test "git's index, version 4: an entry that ends the file where its name should begin" {
    var s: [12 + 64]u8 = @splat(0);
    s[0..12].* = "DIRC\x00\x00\x00\x04\x00\x00\x00\x01".*;
    s[12 + 60] = 0x40; // more flags follow, and take the last two bytes
    var x: Index = .init(std.testing.allocator, &s, 20);
    try std.testing.expect(try x.next() == null);
}
