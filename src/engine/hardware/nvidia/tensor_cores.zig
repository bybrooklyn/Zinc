//! NVIDIA cards without tensor cores. The compute capability does not say: TU116 and TU117
//! (GTX 16 series, some laptop MX and small workstation cards) report 7.5 like the RTX 20
//! series and seem to run its `mma` instructions all the same, on their FP16 units
//! (AnandTech's reading of its GTX 1660 Ti measurements, 2019; NVIDIA's PTX manual asks for
//! sm_75 only). Which of the two int8 GEMMs is faster there is not known: no such card has
//! been measured with zn. Both give the same floats, so zn times them on the card
//! (gpu.zig tcFaster). ZINC_TC=1 or 0 decides instead.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;

pub const Gemm = enum { tensor, dp4a, timed };

/// The prefill GEMMs for a card called `name` of compute capability `cc` (major * 10 + minor).
pub fn gemm(name: []const u8, cc: i32) Gemm {
    if (libc.getenv("ZINC_TC")) |v| {
        if (std.mem.eql(u8, std.mem.span(v), "1")) return .tensor;
        if (std.mem.eql(u8, std.mem.span(v), "0")) return .dp4a;
    }
    return if (has(name, cc)) .tensor else .timed;
}

/// Whether the card has tensor cores.
pub fn has(name: []const u8, cc: i32) bool {
    return cc >= 70 and (cc != 75 or !tu11x(name));
}

/// A TU116 or TU117 by its product name ("NVIDIA GeForce GTX 1660 Ti", "Quadro T1000").
fn tu11x(name: []const u8) bool {
    const models = [_][]const u8{ "1630", "1650", "1660", "MX450", "MX550", "T400", "T500", "T550", "T600", "T1000", "T1200", "T2000" };
    var words = std.mem.tokenizeAny(u8, name, " -");
    while (words.next()) |w| for (models) |m| if (std.ascii.eqlIgnoreCase(w, m)) return true;
    return false;
}

test "GTX 16 cards have no tensor cores, though they report the RTX 20 series' capability" {
    const t = std.testing;
    for ([_][]const u8{ "NVIDIA GeForce GTX 1660 Ti", "GeForce GTX 1650", "NVIDIA GeForce GTX 1660 SUPER", "NVIDIA GeForce GTX 1650 Ti with Max-Q Design", "NVIDIA GeForce MX450", "Quadro T1000", "NVIDIA T400 4GB" }) |n| {
        try t.expect(!has(n, 75));
        if (libc.getenv("ZINC_TC") == null) try t.expectEqual(Gemm.timed, gemm(n, 75));
    }
    for ([_][]const u8{ "NVIDIA GeForce RTX 2060", "NVIDIA GeForce RTX 2070 SUPER", "Tesla T4", "NVIDIA TITAN RTX", "Quadro RTX 4000" }) |n| {
        try t.expect(has(n, 75));
        if (libc.getenv("ZINC_TC") == null) try t.expectEqual(Gemm.tensor, gemm(n, 75));
    }
    try t.expect(has("NVIDIA GeForce RTX 3070 Ti", 86) and has("NVIDIA RTX A2000", 86) and has("Tesla V100", 70));
    try t.expect(!has("NVIDIA GeForce GTX 1080", 61));
}
