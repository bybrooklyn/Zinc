const std = @import("std");
const pin = @import("ptx_pin.zig");

fn declared(src: []const u8) ![]const u8 {
    var it = std.mem.splitScalar(u8, src[0..@min(src.len, 4096)], '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, ".version ")) return std.mem.trim(u8, l[9..], " \r");
    return error.NoVersion;
}

fn atMost(have: []const u8, cap: []const u8) !bool {
    const h = std.mem.indexOfScalar(u8, have, '.') orelse return error.BadVersion;
    const c = std.mem.indexOfScalar(u8, cap, '.') orelse return error.BadVersion;
    const hm = try std.fmt.parseInt(u32, have[0..h], 10);
    const cm = try std.fmt.parseInt(u32, cap[0..c], 10);
    if (hm != cm) return hm < cm;
    return try std.fmt.parseInt(u32, have[h + 1 ..], 10) <= try std.fmt.parseInt(u32, cap[c + 1 ..], 10);
}

test "no committed PTX declares a .version above its pin (ptx_pin.zig)" {
    const srcs = .{ @embedFile("kernels/matvec.ptx"), @embedFile("kernels/matvec_sm80.ptx"), @embedFile("kernels/matvec_sm120.ptx"), @embedFile("kernels/matvec_sm61.ptx"), @embedFile("kernels/matvec_mix.ptx"), @embedFile("kernels/matvec_mix80.ptx"), @embedFile("kernels/matvec_mix_sm61.ptx"), @embedFile("kernels/matvec_wide.ptx"), @embedFile("kernels/matvec_wide_sm61.ptx"), @embedFile("kernels/matvec_wide80.ptx"), @embedFile("kernels/gptq.ptx") };
    inline for (srcs, 0..) |s, i| {
        const have = try declared(s);
        if (!try atMost(have, pin.pins[i].isa)) {
            std.debug.print("{s} declares .version {s}, above its pin {s}: `zig build ptx` lowers it\n", .{ pin.pins[i].file, have, pin.pins[i].isa });
            return error.PtxVersionAbovePin;
        }
    }
}

test "every committed PTX is the one built from the kernel sources beside it (ptx_sums.zig)" {
    const sums = @import("ptx_sums.zig");
    const io = std.testing.io;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    var dir = std.Io.Dir.cwd().openDir(io, sums.dir_path, .{}) catch return @import("../../../tests/testkit.zig").skip("no sources here", .{});
    defer dir.close(io);
    var have = std.mem.splitScalar(u8, try dir.readFileAlloc(io, sums.file_name, ar.allocator(), .limited(1 << 16)), '\n');
    var want = std.mem.splitScalar(u8, try sums.render(io, ar.allocator(), dir), '\n');
    var stale: usize = 0;
    while (want.next()) |w| if (!std.mem.eql(u8, w, have.next() orelse "")) {
        std.debug.print("{s}: it or its sources changed without the other: run `zig build ptx`\n", .{w[0 .. std.mem.indexOfScalar(u8, w, ' ') orelse w.len]});
        stale += 1;
    };
    try std.testing.expectEqual(@as(usize, 0), stale);
}

test "atMost" {
    try std.testing.expect(try atMost("6.5", "6.5"));
    try std.testing.expect(try atMost("6.5", "7.0"));
    try std.testing.expect(!try atMost("9.5", "6.5"));
    try std.testing.expect(!try atMost("7.0", "6.5"));
    try std.testing.expect(!try atMost("6.10", "6.5"));
}
