//! Fitted weights in their file format, and the file's head.
const std = @import("std");
const qmat = @import("../../formats/qmat.zig");
pub const bpx = @import("../../../../engine/experts/loading/bpx.zig");
pub const xfile = @import("../../../../engine/experts/loading/file/xfile.zig");
const gptq_layer = @import("../gptq_layer.zig");
pub const Format = gptq_layer.Format;
pub const Options = gptq_layer.Options;
pub const Target = gptq_layer.Target;

extern "c" fn zinc_tcq3r_pack_row(codes: [*]const u8, r: usize, tile: [*]u8) void;

/// Codes [rows][cols] and scales [rows][cols/128] into kernel tiles of format k.
pub fn packBpx(k: bpx.Kind, rows: usize, cols: usize, codes: []const u8, scales: []const f16, data: []u8, sc: []u16) void {
    const G = 128;
    const ng = cols / G;
    const tb = k.tileBytes();
    for (0..rows / 8) |rt| for (0..ng) |g| {
        var tc: [8][G]u8 = undefined;
        for (0..8) |rr| @memcpy(&tc[rr], codes[(rt * 8 + rr) * cols + g * G ..][0..G]);
        const tile = data[(rt * ng + g) * tb ..][0..tb];
        if (k == .tcq3r) { // the codes are the path and picks, the scales already the file's u16s
            for (0..8) |rr| {
                zinc_tcq3r_pack_row(&tc[rr], rr, tile.ptr);
                sc[(rt * ng + g) * 8 + rr] = @bitCast(scales[(rt * 8 + rr) * ng + g]);
            }
            continue;
        }
        bpx.xmat.pack(k, &tc, tile);
        // kernel: w = s (c - zp); ours: w = d (2c - (L-1)), so s = 2d
        for (0..8) |rr| sc[(rt * ng + g) * 8 + rr] = @bitCast(@as(f16, @floatCast(2.0 * @as(f32, scales[(rt * 8 + rr) * ng + g]))));
    };
}

/// Expert e's gate_up (or down) codes and scales into layer li's bytes (buf starts at the layer).
pub fn putBpx(l: bpx.Layout, li: usize, e: usize, down: bool, codes: []const u8, scales: []const f16, buf: []u8) void {
    const at = bpxAt(l, li, e, down, buf);
    packBpx(if (down) l.dnKind(li, e) else l.guKind(li, e), if (down) l.hidden else 2 * l.inter, if (down) l.inter else l.hidden, codes, scales, at.data, at.scales);
}

/// Expert e's gate_up (or down) tiles and scales in layer li's bytes (buf starts at the layer).
pub fn bpxAt(l: bpx.Layout, li: usize, e: usize, down: bool, buf: []u8) struct { data: []u8, scales: []u16 } {
    const at = l.layerOffset(li);
    if (!down) return .{ .data = buf[l.guPlanesAt(li, e) - at ..][0..l.guExp(li, e)], .scales = @alignCast(std.mem.bytesAsSlice(u16, buf[l.guScalesAt(li, e) - at ..][0 .. 2 * l.guScales()])) };
    return .{ .data = buf[l.dnDataAt(li, e) - at ..][0..l.dnExp(li, e)], .scales = @alignCast(std.mem.bytesAsSlice(u16, buf[l.dnScalesAt(li, e) - at ..][0 .. 2 * l.dnScales()])) };
}

/// Codes [rows][padded cols] and scales into qmat rows (xfile).
pub fn packRows(fmt: Format, rows: usize, cols: usize, codes: []const u8, scales: []const f16, out: []u8) void {
    const pc = fmt.paddedCols(cols);
    const ng = pc / fmt.group;
    var p: usize = 0;
    for (0..rows) |r| for (0..ng) |g| {
        std.mem.writeInt(u16, out[p..][0..2], @bitCast(scales[r * ng + g]), .little);
        p += 2;
        for (0..fmt.group / qmat.block) |b| {
            qmat.packBlock(fmt.bits, codes[r * pc + g * fmt.group + b * qmat.block ..][0..qmat.block], out[p..]);
            p += fmt.blockBytes();
        }
    };
}

pub const header_max = @max(@sizeOf(bpx.Header) + 4096, @sizeOf(xfile.Header));

/// A per-expert plan's kind table fits header()'s buffer (layers x experts <= 2048).
pub fn tableFits(target: Target) bool {
    return switch (target) {
        .bpx => |l| l.kindTableBytes() <= header_max - @sizeOf(bpx.Header),
        .xfile => true,
    };
}

/// Bytes naming this run's file for the .progress record: the header plus, for a
/// per-expert plan, its (padded) kind table (the record must hash the
/// per-expert kinds, not only expert 0's). `buf` must be header_max bytes.
pub fn header(o: Options, target: Target, fp: u64, buf: *[header_max]u8) []const u8 {
    switch (target) {
        .bpx => |l| {
            const h = bpx.Header.make(fp, l, o.rot_seed);
            @memcpy(buf[0..@sizeOf(bpx.Header)], std.mem.asBytes(&h));
            if (l.plan.perExpert()) {
                @memset(buf[@sizeOf(bpx.Header)..][0..l.kindTableBytes()], 0);
                bpx.Header.writeKindTable(l, buf[@sizeOf(bpx.Header)..][0..l.kindTableBytes()]);
                return buf[0 .. @sizeOf(bpx.Header) + l.kindTableBytes()];
            }
            return buf[0..@sizeOf(bpx.Header)];
        },
        .xfile => |l| {
            const h = l.header(fp);
            @memcpy(buf[0..@sizeOf(xfile.Header)], std.mem.asBytes(&h));
            return buf[0..@sizeOf(xfile.Header)];
        },
    }
}

/// Write header (+ kind table for per-expert plans) to sink. Every finish path
/// goes through here so no path can forget the table.
pub fn putHeader(sink: anytype, o: Options, target: Target, fp: u64, gpa: std.mem.Allocator) !void {
    _ = gpa;
    var hbuf: [header_max]u8 = undefined;
    const head = header(o, target, fp, &hbuf);
    switch (target) {
        .bpx => |l| {
            try sink.put(0, head[0..@sizeOf(bpx.Header)]);
            if (l.plan.perExpert()) try sink.put(@sizeOf(bpx.Header), head[@sizeOf(bpx.Header)..]);
        },
        .xfile => try sink.put(0, head),
    }
}
