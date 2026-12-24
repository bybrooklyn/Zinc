//! A copy of a file that shares its blocks (reflink): on btrfs, XFS, bcachefs and ZFS it takes a
//! third of a millisecond at any size, and room only once one of the two changes. For the files
//! that undo_copies.zig cannot copy byte by byte.
const std = @import("std");
const linux = std.os.linux;
const Dir = std.Io.Dir;
const File = std.Io.File;

pub const Got = enum { yes, no, never }; // never: this drive has none, or it is another drive

/// `to` becomes a copy of all of `from`.
pub fn clone(from: File.Handle, to: File.Handle) Got {
    if (comptime @import("builtin").os.tag != .linux) return .never;
    return switch (linux.errno(linux.ioctl(to, 0x40049409, @intCast(from)))) { // FICLONE
        .SUCCESS => .yes,
        .OPNOTSUPP, .XDEV, .NOTTY, .NOSYS => .never,
        else => .no, // this one file: without copy on write, a swap file
    };
}

/// The same with a copy where it has to be, a piece at a time.
pub fn all(io: std.Io, from: File, to: File, size: u64) !void {
    if (clone(from.handle, to.handle) == .yes) return;
    var b: [64 << 10]u8 = undefined;
    var at: u64 = 0;
    while (at < size) {
        const n = try from.readPositionalAll(io, b[0..@intCast(@min(b.len, size - at))], at);
        if (n == 0) return error.NotKept;
        try to.writePositionalAll(io, b[0..n], at);
        at += n;
    }
}
