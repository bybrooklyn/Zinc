//! One build against itself over one text, where there is no reference to be had (a package on a Mac):
//! ZINC_KLD_SELF=write saves the logits of every 8th position after reading the text as a prompt.
//! Two such files are compared byte for byte, for ways of computing that must give the same bits.
const std = @import("std");
const Model = @import("../engine/model.zig").Model;
const State = @import("../engine/model.zig").State;
const hyper = @import("../engine/hyper.zig");
const prefill = @import("../engine/prefill.zig");

pub const Mode = enum { write };
const every = 8;
const piece = 1024; // (ZINC_PREFILL_CHUNK decides otherwise)

pub fn mode() ?Mode {
    const v = std.c.getenv("ZINC_KLD_SELF") orelse return null;
    return std.meta.stringToEnum(Mode, std.mem.span(v));
}

pub fn run(io: std.Io, gpa: std.mem.Allocator, m: *const Model, st: *State, ids: []const u32, path: []const u8, out: *std.Io.Writer) !u8 {
    const c = &m.cfg;
    const H = c.hidden_size;
    const H4 = H * c.hc_count;
    const streams = try gpa.alloc(f32, ids.len * H4);
    defer gpa.free(streams);
    try prefill.run(m, st, ids, piece, null, streams, null);
    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buf: [1 << 16]u8 = undefined;
    var writer = file.writer(io, &buf);
    const rows = (ids.len - 1) / every;
    const own = st.streams;
    defer st.streams = own;
    for (0..rows) |i| {
        st.streams = streams[(i * every + every - 1) * H4 ..][0..H4];
        hyper.pre(c, st, &m.mixer, st.x[0..H], null);
        try writer.interface.writeAll(std.mem.sliceAsBytes(m.headLogits(st, null)));
    }
    try writer.interface.flush();
    try out.print("zn kld: {d} positions of {d} tokens written\n", .{ rows, ids.len });
    try out.flush();
    return 0;
}
