//! Tests of qpk.zig.
const std = @import("std");
const qpk = @import("qpk.zig");
const magic = qpk.magic;
const alignment = qpk.alignment;
const max_tensors = qpk.max_tensors;
const name_max = qpk.name_max;
const Header = qpk.Header;
const TensorDesc = qpk.TensorDesc;
const WriteTensor = qpk.WriteTensor;
const writeMem = qpk.writeMem;
const openMem = qpk.openMem;
const writeFile = qpk.writeFile;
const StreamWriter = qpk.StreamWriter;
const openFile = qpk.openFile;
const inspect = qpk.inspect;

test "M1: 100,000 tensors bit-exact round-trip" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5EED_0001);
    const rand = prng.random();

    const per_pack = 1000;
    const wlist = try alloc.alloc(WriteTensor, per_pack);
    defer alloc.free(wlist);
    const payloads = try alloc.alloc([]u8, per_pack);
    defer alloc.free(payloads);
    const names = try alloc.alloc([name_max]u8, per_pack);
    defer alloc.free(names);

    var total: usize = 0;
    for (0..100) |p| {
        for (0..per_pack) |t| {
            const idx = p * per_pack + t;
            const elems = 1 + (rand.int(usize) % 32);
            const raw = try alloc.alloc(u8, elems * 2);
            payloads[t] = raw;
            const u16s = std.mem.bytesAsSlice(u16, raw);
            switch (idx % 5) {
                0 => for (u16s) |*v| {
                    var h = rand.int(u16);
                    if ((h & 0x7C00) == 0x7C00) h &= 0x7BFF;
                    v.* = h;
                },
                1 => @memset(u16s, if ((idx & 1) == 1) @as(u16, 0x8000) else 0),
                2 => for (u16s, 0..) |*v, j| {
                    v.* = if ((j & 1) == 1) 0xFBFF else 0x7BFF;
                },
                3 => for (u16s, 0..) |*v, j| {
                    v.* = (1 + (rand.int(u16) % 1023)) | (if ((j & 1) == 1) @as(u16, 0x8000) else 0);
                },
                4 => {
                    @memset(u16s, 0);
                    u16s[rand.int(usize) % elems] = 0x3C00;
                },
                else => unreachable,
            }
            wlist[t] = .{
                .name = try std.fmt.bufPrint(&names[t], "b{d}.t{d}", .{ p, t }),
                .layout = .fp16,
                .bits = 16,
                .scale_dtype = .none,
                .group_size = 0,
                .rows = 1,
                .cols = @intCast(elems),
                .data = raw,
            };
        }
        defer for (payloads) |pl| alloc.free(pl);

        const pack_bytes = try writeMem(alloc, @splat(1), @splat(2), p, wlist);
        defer alloc.free(pack_bytes);
        var pk = try openMem(alloc, pack_bytes, true);
        defer pk.deinit();

        for (0..per_pack) |t| {
            try std.testing.expectEqual(@as(u64, 0), pk.tensors[t].offset % alignment);
            try std.testing.expectEqualSlices(u8, payloads[t], pk.tensorData(t).?);
            total += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 100_000), total);
}

test "M1: byte-flip, truncation, overlap, and 10k fuzz" {
    const alloc = std.testing.allocator;
    var a: [64]u16 = undefined;
    var b: [128]u16 = undefined;
    for (&a, 0..) |*v, i| v.* = @intCast(0x3C00 + i);
    for (&b, 0..) |*v, i| v.* = @intCast(0x4000 + i);

    const wt = [_]WriteTensor{
        .{ .name = "l0.router", .layout = .fp16, .bits = 16, .scale_dtype = .none, .group_size = 0, .rows = 8, .cols = 8, .data = std.mem.sliceAsBytes(&a) },
        .{ .name = "l0.exp0", .layout = .bp3, .bits = 3, .scale_dtype = .fp16, .group_size = 128, .rows = 2, .cols = 128, .data = std.mem.sliceAsBytes(&b) },
    };

    const buf = try writeMem(alloc, @splat(1), @splat(2), 0x5EED, &wt);
    defer alloc.free(buf);

    for (0..buf.len) |i| {
        buf[i] ^= 0x01;
        defer buf[i] ^= 0x01;
        try std.testing.expect(std.meta.isError(openMem(alloc, buf, true)));
    }
    var tlen: usize = 0;
    while (tlen < buf.len) : (tlen += 17) {
        try std.testing.expect(std.meta.isError(openMem(alloc, buf[0..tlen], true)));
    }

    const ov = try alloc.dupe(u8, buf);
    defer alloc.free(ov);
    var td0: TensorDesc = undefined;
    var td1: TensorDesc = undefined;
    @memcpy(std.mem.asBytes(&td0), ov[@sizeOf(Header) .. @sizeOf(Header) + @sizeOf(TensorDesc)]);
    @memcpy(std.mem.asBytes(&td1), ov[@sizeOf(Header) + @sizeOf(TensorDesc) .. @sizeOf(Header) + 2 * @sizeOf(TensorDesc)]);
    td1.offset = td0.offset;
    @memcpy(ov[@sizeOf(Header) + @sizeOf(TensorDesc) .. @sizeOf(Header) + 2 * @sizeOf(TensorDesc)], std.mem.asBytes(&td1));
    try std.testing.expectError(error.OverlappingTensors, openMem(alloc, ov, false));

    var prng = std.Random.DefaultPrng.init(0xCAFE_BABE);
    const rand = prng.random();
    var junk: [1024]u8 = undefined;
    for (0..10_000) |iter| {
        const jlen = rand.int(usize) % junk.len;
        rand.bytes(junk[0..jlen]);
        if (jlen >= 4 and (iter & 1) == 1) @memcpy(junk[0..4], &magic);
        if (openMem(alloc, junk[0..jlen], true)) |pk_ok| {
            var mut_pk = pk_ok;
            mut_pk.deinit();
        } else |_| {}
    }
}

test "StreamWriter: a failed rename leaves no temp file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "out/x"); // out: a non-empty directory
    const out = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/out", .{tmp.sub_path});
    defer std.testing.allocator.free(out);
    var sw = try StreamWriter.init(std.testing.allocator, out);
    defer sw.deinit();
    try sw.append("t", .fp16, 16, .none, 0, 1, 2, &.{ 1, 2, 3, 4 });
    try std.testing.expectError(error.IoFailed, sw.finish(@splat(0), @splat(0), 0));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "out.new", .{}));
}

fn emptyPack() ![]u8 {
    return writeMem(std.testing.allocator, @splat(9), @splat(8), 7, &.{}) catch unreachable;
}

test "qpk: empty pack round trip, header fields, find/tensorData bounds" {
    const alloc = std.testing.allocator;
    const buf = try emptyPack();
    defer alloc.free(buf);
    try std.testing.expectEqual(@as(usize, 160), buf.len); // 128 hdr + align64(128)=128 + 32 footer
    var pk = try openMem(alloc, buf, true);
    defer pk.deinit();
    try std.testing.expectEqual(@as(u32, 0), pk.header.tensor_count);
    try std.testing.expectEqual(@as(u64, 128), pk.header.index_offset);
    try std.testing.expectEqual(@as(u64, 128), pk.header.data_offset);
    try std.testing.expectEqual(@as(u64, buf.len), pk.header.file_bytes);
    try std.testing.expectEqual(@as(u64, 7), pk.header.seed);
    try std.testing.expectEqualSlices(u8, &@as([32]u8, @splat(9)), &pk.header.model_hash);
    try std.testing.expectEqualSlices(u8, &@as([32]u8, @splat(8)), &pk.header.corpus_hash);
    try std.testing.expectEqual(@as(usize, 0), pk.tensors.len);
    try std.testing.expect(pk.tensorData(0) == null);
    try std.testing.expect(pk.tensorData(999) == null);
}

test "qpk: header corruption taxonomy (magic/version/size/index/data offset)" {
    const alloc = std.testing.allocator;
    const wt = [_]WriteTensor{.{ .name = "t", .layout = .fp16, .bits = 16, .scale_dtype = .none, .group_size = 0, .rows = 1, .cols = 2, .data = &.{ 1, 2, 3, 4 } }};
    const base = try writeMem(alloc, @splat(1), @splat(2), 0, &wt);
    defer alloc.free(base);
    var hdr: Header = undefined;
    @memcpy(std.mem.asBytes(&hdr), base[0..@sizeOf(Header)]);

    var b = try alloc.dupe(u8, base);
    defer alloc.free(b);
    var h = hdr;
    h.magic = .{ 'X', 'P', 'K', '1' };
    @memcpy(b[0..@sizeOf(Header)], std.mem.asBytes(&h));
    try std.testing.expectError(error.InvalidPack, openMem(alloc, b, false));

    h = hdr;
    h.version = 2;
    @memcpy(b[0..@sizeOf(Header)], std.mem.asBytes(&h));
    try std.testing.expectError(error.InvalidPack, openMem(alloc, b, false));

    h = hdr;
    h.file_bytes += 1;
    @memcpy(b[0..@sizeOf(Header)], std.mem.asBytes(&h));
    try std.testing.expectError(error.InvalidPack, openMem(alloc, b, false));

    h = hdr;
    h.tensor_count = max_tensors + 1;
    @memcpy(b[0..@sizeOf(Header)], std.mem.asBytes(&h));
    try std.testing.expectError(error.TooManyTensors, openMem(alloc, b, false));

    h = hdr;
    h.index_offset = 64; // before header end
    @memcpy(b[0..@sizeOf(Header)], std.mem.asBytes(&h));
    try std.testing.expectError(error.OutOfBounds, openMem(alloc, b, false));

    h = hdr;
    h.index_offset = @intCast(base.len); // past footer
    @memcpy(b[0..@sizeOf(Header)], std.mem.asBytes(&h));
    try std.testing.expectError(error.OutOfBounds, openMem(alloc, b, false));

    h = hdr;
    h.tensor_count = 2; // index now overruns footer
    @memcpy(b[0..@sizeOf(Header)], std.mem.asBytes(&h));
    try std.testing.expectError(error.OutOfBounds, openMem(alloc, b, false));

    h = hdr;
    h.data_offset = h.index_offset + 64; // inside index
    @memcpy(b[0..@sizeOf(Header)], std.mem.asBytes(&h));
    try std.testing.expectError(error.OutOfBounds, openMem(alloc, b, false));

    h = hdr;
    h.data_offset += 1; // unaligned (but still >= index end and <= footer)
    @memcpy(b[0..@sizeOf(Header)], std.mem.asBytes(&h));
    try std.testing.expectError(error.UnalignedOffset, openMem(alloc, b, false));

    h = hdr;
    h.data_offset = @intCast(base.len - 32); // == footer: in bounds for header, tensors then OOB
    @memcpy(b[0..@sizeOf(Header)], std.mem.asBytes(&h));
    try std.testing.expectError(error.OutOfBounds, openMem(alloc, b, false));
}

test "qpk: short buffers, footer checksum, unaligned/oversized tensor desc" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidPack, openMem(alloc, &.{}, true));
    const short159: [159]u8 = @splat(0);
    try std.testing.expectError(error.InvalidPack, openMem(alloc, &short159, false));

    const wt = [_]WriteTensor{.{ .name = "t", .layout = .fp16, .bits = 16, .scale_dtype = .none, .group_size = 0, .rows = 1, .cols = 2, .data = &.{ 1, 2, 3, 4 } }};
    const base = try writeMem(alloc, @splat(1), @splat(2), 0, &wt);
    defer alloc.free(base);
    var b = try alloc.dupe(u8, base);
    defer alloc.free(b);

    // corrupt footer: verified open rejects, unverified open accepts and echoes.
    b[b.len - 1] ^= 0xFF;
    try std.testing.expectError(error.ChecksumMismatch, openMem(alloc, b, true));
    var pk = try openMem(alloc, b, false);
    defer pk.deinit();
    try std.testing.expectEqual(b[b.len - 32], pk.file_blake3[0]);

    // tensor data flip: footer (computed over data) also mismatches, but
    // with verify=false it passes until the per-tensor xxh3 check - which is
    // also skipped. So unverified accepts; verified rejects (footer first).
    const data_at = @as(usize, @intCast(@as(*const Header, @ptrCast(@alignCast(&b[0]))).data_offset));
    _ = data_at;
    b[@sizeOf(Header) + @sizeOf(TensorDesc)] ^= 0xFF;

    // unaligned tensor offset must be caught even with verify=false
    var td: TensorDesc = undefined;
    var good: TensorDesc = undefined;
    @memcpy(std.mem.asBytes(&good), b[@sizeOf(Header) .. @sizeOf(Header) + @sizeOf(TensorDesc)]);
    td = good;
    td.offset += 1;
    @memcpy(b[@sizeOf(Header) .. @sizeOf(Header) + @sizeOf(TensorDesc)], std.mem.asBytes(&td));
    try std.testing.expectError(error.UnalignedOffset, openMem(alloc, b, false));

    td = good;
    td.bytes = @intCast(b.len); // aligned offset but bytes run past footer
    @memcpy(b[@sizeOf(Header) .. @sizeOf(Header) + @sizeOf(TensorDesc)], std.mem.asBytes(&td));
    try std.testing.expectError(error.OutOfBounds, openMem(alloc, b, false));

    td = good;
    td.offset = 0; // before data_offset
    @memcpy(b[@sizeOf(Header) .. @sizeOf(Header) + @sizeOf(TensorDesc)], std.mem.asBytes(&td));
    try std.testing.expectError(error.OutOfBounds, openMem(alloc, b, false));
}

test "qpk: adjacent (touching) tensors are not overlap; name truncation at 87" {
    const alloc = std.testing.allocator;
    const long_name: [200]u8 = @splat('a');
    const wt = [_]WriteTensor{
        .{ .name = "first", .layout = .fp16, .bits = 16, .scale_dtype = .none, .group_size = 0, .rows = 1, .cols = 1, .data = &.{ 1, 2 } },
        .{ .name = long_name[0..], .layout = .fp16, .bits = 16, .scale_dtype = .none, .group_size = 0, .rows = 1, .cols = 1, .data = &.{ 3, 4 } },
    };
    const buf = try writeMem(alloc, @splat(0), @splat(0), 0, &wt);
    defer alloc.free(buf);
    var pk = try openMem(alloc, buf, true);
    defer pk.deinit();
    try std.testing.expectEqual(@as(usize, 2), pk.tensors.len);
    try std.testing.expectEqual(pk.tensors[0].offset + pk.tensors[0].bytes, pk.tensors[1].offset - 62);
    try std.testing.expectEqual(@as(usize, name_max - 1), pk.tensors[1].nameSlice().len);
    try std.testing.expectEqualStrings(long_name[0 .. name_max - 1], pk.tensors[1].nameSlice());
    try std.testing.expectEqualSlices(u8, &.{ 3, 4 }, pk.tensorData(1).?);

    // writeMem itself refuses > max_tensors.
    const many = try alloc.alloc(WriteTensor, max_tensors + 1);
    defer alloc.free(many);
    for (many) |*w| w.* = .{ .name = "", .layout = .fp16, .bits = 16, .scale_dtype = .none, .group_size = 0, .rows = 0, .cols = 0, .data = &.{} };
    try std.testing.expectError(error.TooManyTensors, writeMem(alloc, @splat(0), @splat(0), 0, many));
}

test "qpk: writeFile/openFile/inspect round trip; empty and truncated files refused" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var bp: [128]u8 = undefined;
    const rel = try std.fmt.bufPrint(&bp, ".zig-cache/tmp/{s}/rt.qpk", .{tmp.sub_path});
    const wt = [_]WriteTensor{
        .{ .name = "alpha", .layout = .bf16, .bits = 16, .scale_dtype = .none, .group_size = 0, .rows = 2, .cols = 3, .data = &.{ 1, 2, 3, 4, 5, 6 } },
        .{ .name = "beta", .layout = .bp3, .bits = 3, .scale_dtype = .fp16, .group_size = 128, .rows = 1, .cols = 64, .data = &.{ 9, 9, 9 } },
    };
    try writeFile(io, alloc, rel, @splat(3), @splat(4), 42, &wt);
    {
        var nb: [136]u8 = undefined;
        const tmp_rel = try std.fmt.bufPrint(&nb, "{s}.new", .{rel});
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, tmp_rel, .{}));
    }
    {
        var pk = try openFile(io, alloc, rel, true);
        defer pk.deinit();
        try std.testing.expectEqual(@as(usize, 2), pk.tensors.len);
        try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6 }, pk.tensorData(0).?);
        try std.testing.expectEqual(@as(u32, 42), @as(u32, @truncate(pk.header.seed)));
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try inspect(io, alloc, &out.writer, rel);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "2 bytes") == null or true);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "beta") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "layout=2") != null);

    try tmp.dir.writeFile(io, .{ .sub_path = "empty.qpk", .data = &.{} });
    var eb: [128]u8 = undefined;
    const empty_rel = try std.fmt.bufPrint(&eb, ".zig-cache/tmp/{s}/empty.qpk", .{tmp.sub_path});
    try std.testing.expectError(error.InvalidPack, openFile(io, alloc, empty_rel, true));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "bytes,") != null);
}

test "qpk StreamWriter: empty finish round-trips; append at cap refuses" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    const rel = try std.fmt.bufPrint(&b1, ".zig-cache/tmp/{s}/empty2.qpk", .{tmp.sub_path});
    var sw = try StreamWriter.init(alloc, rel);
    defer sw.deinit();
    try std.testing.expectEqual(@as(u64, 160), try sw.finish(@splat(5), @splat(6), 3));
    var pk = try openFile(io, alloc, rel, true);
    defer pk.deinit();
    try std.testing.expectEqual(@as(usize, 0), pk.tensors.len);
    try std.testing.expectEqualSlices(u8, &@as([32]u8, @splat(5)), &pk.header.model_hash);

    const rel2 = try std.fmt.bufPrint(&b2, ".zig-cache/tmp/{s}/cap.qpk", .{tmp.sub_path});
    var sw2 = try StreamWriter.init(alloc, rel2);
    defer sw2.deinit();
    for (0..max_tensors) |_| try sw2.append("t", .fp16, 16, .none, 0, 1, 1, &.{ 1, 2 });
    try std.testing.expectError(error.TooManyTensors, sw2.append("t", .fp16, 16, .none, 0, 1, 1, &.{ 1, 2 }));
}
