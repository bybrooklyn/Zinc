const std = @import("std");

pub const Dtype = enum {
    bf16,
    f16,
    f32,
    f64,
    i64,
    i32,
    u8,

    pub fn size(d: Dtype) usize {
        return switch (d) {
            .bf16, .f16 => 2,
            .f32, .i32 => 4,
            .f64, .i64 => 8,
            .u8 => 1,
        };
    }
};

pub const TensorEntry = struct {
    name: []u8,
    dtype: Dtype,
    shape: []usize,
    data_start: u64, // relative to payload start (8 + header_len)
    data_end: u64,

    pub fn byteLen(self: *const TensorEntry) usize {
        return @intCast(self.data_end - self.data_start);
    }

    pub fn numElements(self: *const TensorEntry) usize {
        var n: usize = 1;
        for (self.shape) |d| n *= d;
        return n;
    }
};

/// Largest header accepted (the real shards' are a few hundred KiB).
pub const max_header = 64 * 1024 * 1024;

pub const SafetensorsIndex = struct {
    header_len: u64,
    payload_offset: u64,
    file_size: u64,
    entries: []TensorEntry,
    allocator: std.mem.Allocator,

    pub fn find(self: *const SafetensorsIndex, name: []const u8) ?*const TensorEntry {
        for (self.entries) |*e| {
            if (std.mem.eql(u8, e.name, name)) return e;
        }
        return null;
    }

    pub fn deinit(self: *SafetensorsIndex) void {
        for (self.entries) |e| {
            self.allocator.free(e.name);
            self.allocator.free(e.shape);
        }
        self.allocator.free(self.entries);
        self.* = undefined;
    }
};

pub inline fn bf16ToF32(b: u16) f32 {
    return @bitCast(@as(u32, b) << 16);
}

pub inline fn f32ToBf16(f: f32) u16 {
    const bits: u32 = @bitCast(f);
    if (std.math.isNan(f)) return @truncate((bits >> 16) | 0x0040);
    // Round to nearest even
    const lsb = (bits >> 16) & 1;
    return @truncate((bits + 0x7FFF + lsb) >> 16);
}

fn parseDtype(s: []const u8) !Dtype {
    if (std.mem.eql(u8, s, "BF16")) return .bf16;
    if (std.mem.eql(u8, s, "F16")) return .f16;
    if (std.mem.eql(u8, s, "F32")) return .f32;
    if (std.mem.eql(u8, s, "F64")) return .f64;
    if (std.mem.eql(u8, s, "I64")) return .i64;
    if (std.mem.eql(u8, s, "I32")) return .i32;
    if (std.mem.eql(u8, s, "U8") or std.mem.eql(u8, s, "BOOL")) return .u8;
    return error.UnsupportedDtype;
}

/// Parse a safetensors header from raw header JSON bytes and validate all tensor offsets against `file_size`.
pub fn parseHeader(alloc: std.mem.Allocator, header_json: []const u8, file_size: u64) !SafetensorsIndex {
    @setRuntimeSafety(true);
    const header_len: u64 = header_json.len;
    if (header_len > max_header) return error.InvalidSafetensors;
    const payload_offset = 8 + header_len;
    if (payload_offset > file_size) return error.InvalidSafetensors;
    const payload_len = file_size - payload_offset;

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, header_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidSafetensors;

    var list: std.ArrayList(TensorEntry) = .empty;
    errdefer {
        for (list.items) |e| {
            alloc.free(e.name);
            alloc.free(e.shape);
        }
        list.deinit(alloc);
    }

    var it = parsed.value.object.iterator();
    while (it.next()) |kv| {
        if (std.mem.eql(u8, kv.key_ptr.*, "__metadata__")) continue;
        if (kv.value_ptr.* != .object) return error.InvalidSafetensors;
        const obj = kv.value_ptr.object;

        const dt_val = obj.get("dtype") orelse return error.InvalidSafetensors;
        const sh_val = obj.get("shape") orelse return error.InvalidSafetensors;
        const off_val = obj.get("data_offsets") orelse return error.InvalidSafetensors;
        if (dt_val != .string or sh_val != .array or off_val != .array or off_val.array.items.len != 2) {
            return error.InvalidSafetensors;
        }

        const dtype = try parseDtype(dt_val.string);
        const s_val = off_val.array.items[0];
        const e_val = off_val.array.items[1];
        if (s_val != .integer or e_val != .integer or s_val.integer < 0 or e_val.integer < 0) {
            return error.InvalidSafetensors;
        }
        const start: u64 = @intCast(s_val.integer);
        const end: u64 = @intCast(e_val.integer);
        if (end < start or end > payload_len) return error.OutOfBounds;

        const shape = try alloc.alloc(usize, sh_val.array.items.len);
        errdefer alloc.free(shape);
        var bytes: u64 = dtype.size();
        for (sh_val.array.items, 0..) |dim, i| {
            if (dim != .integer or dim.integer < 0) return error.InvalidSafetensors;
            shape[i] = @intCast(dim.integer);
            bytes = std.math.mul(u64, bytes, shape[i]) catch return error.InvalidSafetensors;
        }
        if (bytes != end - start) return error.InvalidSafetensors;

        const name = try alloc.dupe(u8, kv.key_ptr.*);
        errdefer alloc.free(name);
        try list.append(alloc, .{
            .name = name,
            .dtype = dtype,
            .shape = shape,
            .data_start = start,
            .data_end = end,
        });
    }

    // tensors may leave gaps but must not share bytes
    const order = try alloc.alloc(usize, list.items.len);
    defer alloc.free(order);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, list.items, struct {
        fn lt(es: []const TensorEntry, a: usize, b: usize) bool {
            return es[a].data_start < es[b].data_start;
        }
    }.lt);
    var prev_end: u64 = 0;
    for (order) |i| {
        const e = list.items[i];
        if (e.data_start < prev_end) return error.InvalidSafetensors;
        prev_end = @max(prev_end, e.data_end);
    }

    return .{
        .header_len = header_len,
        .payload_offset = payload_offset,
        .file_size = file_size,
        .entries = try list.toOwnedSlice(alloc),
        .allocator = alloc,
    };
}

/// Open a .safetensors file and parse only its header (zero weight RAM allocated).
pub fn openIndex(io: std.Io, alloc: std.mem.Allocator, path: []const u8) !SafetensorsIndex {
    @setRuntimeSafety(true);
    const f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const st = try f.stat(io);
    if (st.size < 8) return error.InvalidSafetensors;

    var len_buf: [8]u8 = undefined;
    if (try f.readPositionalAll(io, &len_buf, 0) != 8) return error.IoFailed;
    const hlen = std.mem.readInt(u64, &len_buf, .little);
    if (hlen == 0 or hlen > max_header or 8 + hlen > st.size) return error.InvalidSafetensors;

    const hbuf = try alloc.alloc(u8, @intCast(hlen));
    defer alloc.free(hbuf);
    if (try f.readPositionalAll(io, hbuf, 8) != hbuf.len) return error.IoFailed;
    return parseHeader(alloc, hbuf, st.size);
}

/// Convert raw tensor bytes (BF16, F16, or F32) directly into caller-owned f32 buffer.
pub fn decodeToF32(dtype: Dtype, raw: []const u8, out: []f32) !void {
    switch (dtype) {
        .bf16 => {
            if (raw.len != out.len * 2) return error.SizeMismatch;
            for (out, 0..) |*o, i| o.* = bf16ToF32(std.mem.readInt(u16, raw[i * 2 ..][0..2], .little));
        },
        .f16 => {
            if (raw.len != out.len * 2) return error.SizeMismatch;
            for (out, 0..) |*o, i| o.* = @floatCast(@as(f16, @bitCast(std.mem.readInt(u16, raw[i * 2 ..][0..2], .little))));
        },
        .f32 => {
            if (raw.len != out.len * 4) return error.SizeMismatch;
            @memcpy(std.mem.sliceAsBytes(out), raw);
        },
        else => return error.UnsupportedDtype,
    }
}

test "M4 safetensors: BF16 header parsing and exact streaming decode" {
    const alloc = std.testing.allocator;
    const vals = [_]f32{ -1.5, 0.0, 0.25, 3.5, 12.0, -0.125, 42.0, 1.0 };
    var bf16s: [8]u16 = undefined;
    for (vals, 0..) |v, i| bf16s[i] = f32ToBf16(v);

    const json =
        \\{"__metadata__":{"format":"pt"},"model.layers.0.mlp.gate.weight":{"dtype":"BF16","shape":[2,4],"data_offsets":[0,16]}}
    ;
    const total_size: u64 = 8 + json.len + 16;

    var idx = try parseHeader(alloc, json, total_size);
    defer idx.deinit();

    const e = idx.find("model.layers.0.mlp.gate.weight") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Dtype.bf16, e.dtype);
    try std.testing.expectEqual(@as(usize, 8), e.numElements());
    try std.testing.expectEqual(@as(usize, 16), e.byteLen());

    var decoded: [8]f32 = undefined;
    try decodeToF32(e.dtype, std.mem.sliceAsBytes(&bf16s), &decoded);
    for (vals, 0..) |v, i| try std.testing.expectEqual(v, decoded[i]);
}

test "f32ToBf16: a NaN with high mantissa bits stays a NaN and does not overflow" {
    const nan_bits = [_]u32{ 0xFFFF8000, 0x7FFF8000, 0xFFFFFFFF, 0x7FFFFFFF, 0x7FC00000, 0xFFC00000, 0x7F800001 };
    for (nan_bits) |bits| {
        const f: f32 = @bitCast(bits);
        const b = f32ToBf16(f);
        try std.testing.expect(std.math.isNan(bf16ToF32(b)));
        try std.testing.expectEqual(bits >> 31, @as(u32, b) >> 15);
    }

    // Ordinary values still round to nearest, ties to even.
    try std.testing.expectEqual(@as(u16, 0x3F80), f32ToBf16(1.0));
    try std.testing.expectEqual(@as(u16, 0x3F80), f32ToBf16(@bitCast(@as(u32, 0x3F808000))));
    try std.testing.expectEqual(@as(u16, 0x3F82), f32ToBf16(@bitCast(@as(u32, 0x3F818000))));
    try std.testing.expectEqual(@as(u16, 0x7F80), f32ToBf16(std.math.inf(f32)));
    try std.testing.expectEqual(@as(u16, 0xFF80), f32ToBf16(-std.math.inf(f32)));
    try std.testing.expectEqual(@as(u16, 0x7F80), f32ToBf16(@bitCast(@as(u32, 0x7F7FFFFF))));
}

fn expectBadHeader(json: []const u8, payload: u64) !void {
    if (parseHeader(std.testing.allocator, json, 8 + json.len + payload)) |idx| {
        var i = idx;
        i.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "safetensors header: malformed offsets are rejected" {
    // wrong type, fractional, negative, reversed, past the end, overlapping, not an object
    try expectBadHeader(
        \\{"a":{"dtype":"U8","shape":[4],"data_offsets":["0",4]}}
    , 8);
    try expectBadHeader(
        \\{"a":{"dtype":"U8","shape":[4],"data_offsets":[0,4.5]}}
    , 8);
    try expectBadHeader(
        \\{"a":{"dtype":"U8","shape":[4],"data_offsets":[-4,0]}}
    , 8);
    try expectBadHeader(
        \\{"a":{"dtype":"U8","shape":[4],"data_offsets":[4,0]}}
    , 8);
    try expectBadHeader(
        \\{"a":{"dtype":"U8","shape":[4],"data_offsets":[6,10]}}
    , 8);
    try expectBadHeader(
        \\{"a":{"dtype":"U8","shape":[4],"data_offsets":[0,4]},"b":{"dtype":"U8","shape":[4],"data_offsets":[2,6]}}
    , 8);
    try expectBadHeader(
        \\{"a":"x"}
    , 8);
    // a header past the cap is refused before parsing
    const big = try std.testing.allocator.alloc(u8, max_header + 1);
    defer std.testing.allocator.free(big);
    @memset(big, ' ');
    big[0] = '{';
    big[big.len - 1] = '}';
    try std.testing.expectError(error.InvalidSafetensors, parseHeader(std.testing.allocator, big, 8 + big.len));
}

test "safetensors header: dtype/shape/field validation" {
    try expectBadHeader(
        \\{"a":{"shape":[4],"data_offsets":[0,4]}}
    , 8); // missing dtype
    try expectBadHeader(
        \\{"a":{"dtype":"BF16","data_offsets":[0,8]}}
    , 8); // missing shape
    try expectBadHeader(
        \\{"a":{"dtype":"BF16","shape":[4]}}
    , 8); // missing data_offsets
    try expectBadHeader(
        \\{"a":{"dtype":5,"shape":[4],"data_offsets":[0,8]}}
    , 8); // dtype not a string
    try expectBadHeader(
        \\{"a":{"dtype":"BF16","shape":4,"data_offsets":[0,8]}}
    , 8); // shape not an array
    try expectBadHeader(
        \\{"a":{"dtype":"BF16","shape":[4],"data_offsets":[0]}}
    , 8); // offsets len != 2
    try expectBadHeader(
        \\{"a":{"dtype":"BF16","shape":[4],"data_offsets":[0,4,8]}}
    , 8);
    try expectBadHeader(
        \\{"a":{"dtype":"XX","shape":[4],"data_offsets":[0,8]}}
    , 8); // unknown dtype
    try expectBadHeader(
        \\{"a":{"dtype":"bf16","shape":[4],"data_offsets":[0,8]}}
    , 8); // case-sensitive
    try expectBadHeader(
        \\{"a":{"dtype":"BF16","shape":[-1,4],"data_offsets":[0,8]}}
    , 8); // negative dim
    try expectBadHeader(
        \\{"a":{"dtype":"BF16","shape":[1.5,4],"data_offsets":[0,8]}}
    , 8); // fractional dim
    try expectBadHeader(
        \\{"a":{"dtype":"BF16","shape":[4],"data_offsets":[0,4]}}
    , 8); // byte size mismatch (BF16 x4 = 8 != 4)
    try expectBadHeader(
        \\{"a":{"dtype":"U8","shape":[18446744073709551615,2],"data_offsets":[0,8]}}
    , 8); // dim product overflows u64 mul -> InvalidSafetensors
    try expectBadHeader(
        \\[1,2]
    , 8); // top-level not an object
    try expectBadHeader("not json", 8);
    try expectBadHeader("", 8);
}

test "safetensors header: gaps ok, adjacency ok, out-of-order ok, dup key rejected as overlap" {
    const alloc = std.testing.allocator;
    // note: std.json keeps object order; a and b entries in decreasing offset order still parse,
    // and a gap between them is allowed; touching ranges do not overlap.
    const json =
        \\{"b":{"dtype":"F32","shape":[2],"data_offsets":[16,24]},"a":{"dtype":"U8","shape":[4],"data_offsets":[0,4]},"c":{"dtype":"I64","shape":[0],"data_offsets":[24,24]}}
    ;
    var idx = try parseHeader(alloc, json, 8 + json.len + 24);
    defer idx.deinit();
    try std.testing.expectEqual(@as(usize, 3), idx.entries.len);
    try std.testing.expectEqual(@as(u64, 8 + json.len), idx.payload_offset);
    try std.testing.expect(idx.find("missing") == null);
    try std.testing.expectEqual(@as(usize, 2), idx.find("b").?.numElements());
    try std.testing.expectEqual(@as(usize, 0), idx.find("c").?.numElements());
    try std.testing.expectEqual(@as(usize, 0), idx.find("c").?.byteLen());
    // gaps: start at 8 would overlap a's [0,4]? no - 8..16 is a gap, 16 is b's start
    const dup =
        \\{"a":{"dtype":"U8","shape":[4],"data_offsets":[0,4]},"a":{"dtype":"U8","shape":[2],"data_offsets":[4,6]}}
    ;
    try expectBadHeader(dup, 8); // duplicate key: last wins -> bytes 2 != 4
}

test "safetensors: all dtypes decode/parse/size tables" {
    const alloc = std.testing.allocator;
    const names = [_][]const u8{ "BF16", "F16", "F32", "F64", "I64", "I32", "U8" };
    inline for (.{ Dtype.bf16, Dtype.f16, Dtype.f32, Dtype.f64, Dtype.i64, Dtype.i32, Dtype.u8 }, names) |dt, nm| {
        const sz = dt.size();
        const json = try std.fmt.allocPrint(alloc, "{{\"a\":{{\"dtype\":\"{s}\",\"shape\":[3],\"data_offsets\":[0,{d}]}}}}", .{ nm, 3 * sz });
        defer alloc.free(json);
        var idx = try parseHeader(alloc, json, 8 + json.len + 3 * sz);
        defer idx.deinit();
        try std.testing.expectEqual(dt, idx.entries[0].dtype);
        try std.testing.expectEqual(@as(usize, 3), idx.entries[0].numElements());
    }
    inline for (.{ Dtype.f64, Dtype.i64, Dtype.i32, Dtype.u8 }) |dt| {
        var out = [_]f32{ 1, 2 };
        try std.testing.expectError(error.UnsupportedDtype, decodeToF32(dt, &.{}, &out));
    }
    var out2 = [_]f32{ 1, 2 };
    try std.testing.expectError(error.SizeMismatch, decodeToF32(.bf16, &.{ 0, 0 }, &out2));
    try std.testing.expectError(error.SizeMismatch, decodeToF32(.f16, &.{ 0, 0 }, &out2));
    try std.testing.expectError(error.SizeMismatch, decodeToF32(.f32, &.{ 0, 0 }, &out2));
    // zero-element decode is a no-op success for supported dtypes
    try decodeToF32(.bf16, &.{}, &.{});
    try decodeToF32(.f16, &.{}, &.{});
    try decodeToF32(.f32, &.{}, &.{});
    // f32 memcpy decode
    var dst = [_]f32{ 0, 0 };
    const src = [_]f32{ -3.5, 9.25 };
    try decodeToF32(.f32, std.mem.sliceAsBytes(&src), &dst);
    try std.testing.expectEqualSlices(f32, &src, &dst);
    // f16 decode via std @floatCast (sign, zero, subnormal-ish 2^-14 = 0x0400)
    var hdst: [3]f32 = @splat(0);
    const hsrc = [_]u16{ 0x3C00, 0xC000, 0x0400 };
    try decodeToF32(.f16, std.mem.sliceAsBytes(&hsrc), &hdst);
    try std.testing.expectEqualSlices(f32, &.{ 1, -2, @as(f32, 0.00006103515625) }, &hdst);
}

test "bf16 round trip: exact for values representable in bf16, sign preserved" {
    const cases = [_]f32{ 0, -0.0, 1, -1, 0.5, -0.5, 256, 2.5 };
    // 1e30 is not bf16-exact: it round-trips within half a bf16 ulp (relative 2^-9).
    try std.testing.expect(@abs(bf16ToF32(f32ToBf16(1e30)) - 1e30) / 1e30 < 0.002);
    for (cases) |v| {
        const back = bf16ToF32(f32ToBf16(v));
        try std.testing.expectEqual(v, back);
    }
    try std.testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(bf16ToF32(0x8000))));
    try std.testing.expectEqual(@as(u16, 0x8000), f32ToBf16(-0.0));
}
