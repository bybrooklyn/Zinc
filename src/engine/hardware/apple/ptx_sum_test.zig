//! The committed PTX goes with the committed CUDA source: ptx.sha256 (tools/ptx_sum.sh, run last by
//! `zig build ptx`) holds the hash of every source and every PTX file as they were committed together. CI
//! has no CUDA toolkit, so this is what stops a .cu change that ships yesterday's kernels, and a PTX change
//! that nobody recorded. It does not say that one compiler run gives the file: a kernel's text compiled
//! alone may be put in place of the old one, so that the other kernels stay as measured. Such a change is
//! recorded like any other: tools/ptx_sum.sh, and the commit names the kernel and the compiler.
const std = @import("std");
const pin = @import("../nvidia/ptx_pin.zig");

const list = @embedFile("ptx.sha256");
const Entry = struct { sum: []const u8, file: []const u8 };

const entries = blk: {
    @setEvalBranchQuota(100_000);
    var out: []const Entry = &.{};
    var it = std.mem.tokenizeScalar(u8, list, '\n');
    while (it.next()) |l| out = out ++ [_]Entry{.{ .sum = l[0..64], .file = l[66..] }};
    break :blk out;
};

fn listed(file: []const u8) bool {
    for (entries) |e| if (std.mem.eql(u8, e.file, file)) return true;
    return false;
}

test "no PTX or CUDA source changed since ptx.sha256 recorded them" {
    var stale = false;
    inline for (entries) |e| {
        var d: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(@embedFile(e.file), &d, .{});
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(d, .lower), e.sum)) {
            std.debug.print("src/gpu/{s} changed since ptx.sha256 was written: run `just ptx` (one kernel placed by hand, or only a comment: tools/ptx_sum.sh)\n", .{e.file});
            stale = true;
        }
    }
    if (stale) return error.StalePtx;
}

test "ptx.sha256 names every PTX the engine loads, and every file its source includes" {
    for (pin.pins) |p| try std.testing.expect(listed(p.file));
    inline for (entries) |e| if (comptime !std.mem.endsWith(u8, e.file, ".ptx")) {
        var it = std.mem.splitScalar(u8, @embedFile(e.file), '\n');
        while (it.next()) |l| if (std.mem.startsWith(u8, l, "#include \"")) {
            const end = std.mem.indexOfScalarPos(u8, l, 10, '"') orelse continue;
            const name = l[10..end];
            if (std.mem.eql(u8, name, "zinc_hip_compat.h")) continue; // hip/: AMD only, compiled at start
            if (!listed(name)) std.debug.print("src/gpu/{s} includes {s}, which ptx.sha256 does not name\n", .{ e.file, name });
            try std.testing.expect(listed(name));
        };
    };
}
