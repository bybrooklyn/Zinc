const std = @import("std");
const vmem = @import("../sys/vmem.zig");
const diag = @import("diag.zig");
const safetensors = @import("../pack/safetensors.zig");
const mat_zig = @import("mat.zig");
const Mat = mat_zig.Mat;

pub const Dtype = safetensors.Dtype;

pub const Error = error{
    MissingTensor,
    ShapeMismatch,
    UnsupportedDtype,
    InvalidCheckpoint,
};

pub const Tensor = struct {
    dtype: Dtype,
    shape: []const usize,
    data: []const u8,
    /// Stored as q8r64 rows (ZIR); `dtype` is then the source dtype.
    q8: bool = false,

    pub fn numElements(self: Tensor) usize {
        var n: usize = 1;
        for (self.shape) |d| n *= d;
        return n;
    }
};

/// A shard named by the index: a bare *.safetensors file name, no directories.
fn shardName(s: []const u8) bool {
    return std.mem.endsWith(u8, s, ".safetensors") and s.len > ".safetensors".len and
        s[0] != '.' and std.mem.indexOfAny(u8, s, "/\\\x00") == null;
}

/// A tensor of the routed experts, which an experts file replaces.
fn routedExpert(name: []const u8) bool {
    return std.mem.indexOf(u8, name, ".mlp.experts.") != null;
}

threadlocal var last_stat: [3]u64 = .{ 0, 0, 0 }; // mapFile's file, for addFile

pub const Checkpoint = struct {
    arena: std.heap.ArenaAllocator,
    map: std.StringHashMapUnmanaged(Tensor) = .empty,
    file_bytes: u64 = 0,
    /// The weight files' sizes, times and inodes, in any order (the trunk cache's key);
    /// not experts files or PLE extracts mapped beside them.
    ident: u64 = 0,
    mappings: std.ArrayList([]align(std.heap.page_size_min) const u8) = .empty,
    /// From a ZIR package (src/zir/mount.zig): its file entries and its Q4ZB experts. A
    /// package has no BF16 routed experts.
    files: std.StringHashMapUnmanaged([]const u8) = .empty,
    experts: ?Experts = null,
    /// Files the index names that are not in the directory: they hold routed experts only
    /// (openDir refuses a missing file with anything else in it), so an experts file must be attached.
    absent: []const []const u8 = &.{},
    /// A package's mapped shards and their files, for reads past the mapping (ple_direct.zig).
    shard_files: std.ArrayList(ShardFile) = .empty,
    /// From a ZIR package (zir/mount.zig): the trunk disk cache must not rewrite
    /// bytes the package already holds in the uploaded format.
    package: bool = false,
    /// The package experts' lazy window (src/zir/mount.zig), when multi-part: its
    /// resident-page budget from --ram. Null: a single-part (whole-shard) experts.
    experts_window: ?ExpertsWindow = null,

    pub const ExpertsWindow = struct {
        ptr: [*]const u8,
        len: usize,
        budget: usize,
        /// File-backed [lo,hi) byte ranges relative to `ptr`, whole pages only
        /// (mount.zig interiors): capResident may hand back only these; copied
        /// edge pages are never released. Null: unknown parts (whole-page release
        /// as before).
        file_ranges: ?[]const [2]usize = null,
    };

    pub const Experts = struct { bytes: []const u8, fingerprint: u64 };
    pub const ShardFile = struct { map: []const u8, path: [:0]const u8 };

    /// The package shard that holds `b`, and b's offset in it.
    pub fn fileOf(self: *const Checkpoint, b: []const u8) ?struct { path: [:0]const u8, off: u64 } {
        const p = @intFromPtr(b.ptr);
        for (self.shard_files.items) |s| {
            const lo = @intFromPtr(s.map.ptr);
            if (p >= lo and p + b.len <= lo + s.map.len) return .{ .path = s.path, .off = p - lo };
        }
        return null;
    }

    pub fn init(gpa: std.mem.Allocator) Checkpoint {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *Checkpoint) void {
        for (self.mappings.items) |m| {
            @import("filemap.zig").remove(m);
            vmem.munmap(m);
        }
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn addSafetensors(self: *Checkpoint, bytes: []const u8) !void {
        @setRuntimeSafety(true);
        const alloc = self.arena.allocator();
        if (bytes.len < 8) return Error.InvalidCheckpoint;
        const hdr_len = std.mem.readInt(u64, bytes[0..8], .little);
        if (hdr_len > bytes.len - 8) return Error.InvalidCheckpoint;
        const hlen: usize = @intCast(hdr_len);
        var idx = try safetensors.parseHeader(alloc, bytes[8 .. 8 + hlen], bytes.len);
        const payload = bytes[8 + hlen ..];
        // parseHeader checked each range: in the payload, and shape * dtype size bytes long
        for (idx.entries) |e| {
            const t: Tensor = .{
                .dtype = e.dtype,
                .shape = e.shape,
                .data = payload[@intCast(e.data_start)..@intCast(e.data_end)],
            };
            const gop = try self.map.getOrPut(alloc, e.name);
            if (gop.found_existing) {
                diag.set("checkpoint has tensor '{s}' twice", .{e.name});
                return Error.InvalidCheckpoint;
            }
            gop.value_ptr.* = t;
        }
        _ = &idx; // entries stay alive in the arena
    }

    /// Map a file read-only for as long as the checkpoint lives.
    pub fn mapFile(self: *Checkpoint, io: std.Io, path: []const u8) ![]const u8 {
        const f = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer f.close(io);
        const st = try f.stat(io);
        if (st.size < 8) return Error.InvalidCheckpoint;
        const len: usize = @intCast(st.size);
        last_stat = .{ st.size, @bitCast(@as(i64, @truncate(st.mtime.nanoseconds))), @as(u64, @bitCast(st.inode)) };
        const m = try vmem.mmap(null, len, .{ .READ = true }, .{ .TYPE = vmem.file_map }, f.handle, 0);
        errdefer vmem.munmap(m);
        try self.mappings.append(self.arena.allocator(), m);
        @import("filemap.zig").add(m, f.handle, 0);
        self.file_bytes += len;
        return m;
    }

    /// mapFile for the experts file: its view gets the same viewAdvice as mount's.
    pub fn mapFileExperts(self: *Checkpoint, io: std.Io, path: []const u8) ![]const u8 {
        const m = try self.mapFile(io, path);
        @import("filemap.zig").viewAdvice(@intFromPtr(m.ptr), m.len);
        return m;
    }

    pub fn addFile(self: *Checkpoint, io: std.Io, path: []const u8) !void {
        try self.addSafetensors(try self.mapFile(io, path));
        self.ident +%= std.hash.Wyhash.hash(0, std.mem.asBytes(&last_stat));
    }

    pub fn openDir(io: std.Io, gpa: std.mem.Allocator, dir: []const u8) !Checkpoint {
        @setRuntimeSafety(true);
        var self = Checkpoint.init(gpa);
        errdefer self.deinit();
        const alloc = self.arena.allocator();

        const index_path = try std.fmt.allocPrint(alloc, "{s}/model.safetensors.index.json", .{dir});
        if (std.Io.Dir.cwd().readFileAlloc(io, index_path, alloc, .limited(64 * 1024 * 1024))) |raw| {
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
            defer parsed.deinit();
            if (parsed.value != .object) return Error.InvalidCheckpoint;
            const wm = parsed.value.object.get("weight_map") orelse return Error.InvalidCheckpoint;
            if (wm != .object) return Error.InvalidCheckpoint;
            var seen: std.StringHashMapUnmanaged(bool) = .empty; // file -> is it here
            var absent: std.ArrayList([]const u8) = .empty;
            var it = wm.object.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.* != .string) return Error.InvalidCheckpoint;
                const shard = kv.value_ptr.string;
                if (!shardName(shard)) {
                    diag.set("checkpoint index names shard '{s}': not a .safetensors file in the model directory", .{shard});
                    return Error.InvalidCheckpoint;
                }
                if (seen.contains(shard)) continue;
                const file = try alloc.dupe(u8, shard);
                const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, shard });
                const here = if (self.addFile(io, path)) true else |e| if (e == error.FileNotFound) false else return e;
                try seen.put(alloc, file, here);
                if (!here) try absent.append(alloc, file);
            }
            if (absent.items.len > 0) {
                it = wm.object.iterator();
                while (it.next()) |kv| if (!seen.get(kv.value_ptr.string).? and !routedExpert(kv.key_ptr.*)) {
                    diag.set("{d} of the model's {d} files are not there; '{s}' is needed: it holds {s}", .{ absent.items.len, seen.count(), kv.value_ptr.string, kv.key_ptr.* });
                    return error.MissingModelFile;
                };
                self.absent = absent.items;
            }
        } else |e| {
            if (e != error.FileNotFound) {
                diag.set("cannot read {s}: {s}", .{ index_path, @errorName(e) });
                return e;
            }
            const path = try std.fmt.allocPrint(alloc, "{s}/model.safetensors", .{dir});
            try self.addFile(io, path);
        }
        return self;
    }

    pub fn get(self: *const Checkpoint, name: []const u8) ?Tensor {
        return self.map.get(name);
    }

    /// The tensors of a safetensors file in place of the ones with the same name, shape and type (`zn kld --trunk-from`).
    pub fn replaceFrom(self: *Checkpoint, io: std.Io, path: []const u8) !usize {
        var other = Checkpoint.init(self.arena.child_allocator);
        defer other.arena.deinit(); // (the mapping itself is ours, below)
        const m = try self.mapFile(io, path);
        self.ident +%= std.hash.Wyhash.hash(1, std.mem.asBytes(&last_stat));
        try other.addSafetensors(m);
        var it = other.map.iterator();
        while (it.next()) |kv| {
            const mine = self.map.getPtr(kv.key_ptr.*) orelse {
                diag.set("'{s}' is not in the model", .{kv.key_ptr.*});
                return Error.MissingTensor;
            };
            if (mine.dtype != kv.value_ptr.dtype or !std.mem.eql(usize, mine.shape, kv.value_ptr.shape)) {
                diag.set("'{s}' has another shape or type than the model's", .{kv.key_ptr.*});
                return Error.ShapeMismatch;
            }
            mine.data = kv.value_ptr.data;
        }
        return other.map.count();
    }

    fn floatEnc(dtype: Dtype) Error!Mat.Enc {
        return switch (dtype) {
            .bf16 => .bf16,
            .f16 => .f16,
            .f32 => .f32,
            else => Error.UnsupportedDtype,
        };
    }

    pub fn mat(self: *const Checkpoint, name: []const u8, shape: []const usize) Error!Mat {
        @setRuntimeSafety(true);
        const t = self.get(name) orelse {
            diag.set("checkpoint is missing tensor '{s}'", .{name});
            return Error.MissingTensor;
        };
        if (!std.mem.eql(usize, t.shape, shape)) {
            diag.set("tensor '{s}' has shape {any}, expected {any}", .{ name, t.shape, shape });
            return Error.ShapeMismatch;
        }
        if (shape.len == 0 or shape[shape.len - 1] == 0) {
            diag.set("tensor '{s}' has shape {any}, not a matrix", .{ name, t.shape });
            return Error.ShapeMismatch;
        }
        const cols = shape[shape.len - 1];
        const enc: Mat.Enc = if (t.q8) .q8r64 else try floatEnc(t.dtype);
        return .{ .enc = enc, .rows = t.numElements() / cols, .cols = cols, .data = t.data };
    }

    pub fn vecF32(self: *const Checkpoint, alloc: std.mem.Allocator, name: []const u8, shape: []const usize) ![]f32 {
        const m = try self.mat(name, shape);
        const out = try alloc.alloc(f32, m.rows * m.cols);
        for (0..m.rows) |r| m.row(r, out[r * m.cols ..][0..m.cols]);
        return out;
    }

    pub fn vecU64(self: *const Checkpoint, alloc: std.mem.Allocator, name: []const u8, len: usize) ![]u64 {
        @setRuntimeSafety(true);
        const t = self.get(name) orelse {
            diag.set("checkpoint is missing tensor '{s}'", .{name});
            return Error.MissingTensor;
        };
        if (t.dtype != .i64) return Error.UnsupportedDtype;
        if (t.shape.len != 1 or t.shape[0] != len) {
            diag.set("tensor '{s}' has shape {any}, expected {{ {d} }}", .{ name, t.shape, len });
            return Error.ShapeMismatch;
        }
        const out = try alloc.alloc(u64, len);
        errdefer alloc.free(out);
        for (out, 0..) |*o, i| {
            const v = std.mem.readInt(i64, t.data[i * 8 ..][0..8], .little);
            if (v < 0) return Error.InvalidCheckpoint;
            o.* = @intCast(v);
        }
        return out;
    }
};

// A 4-page experts file of byte 3, written and mapped; checks the view advice only.
test "mapFileExperts: random_views advises the experts view itself (smaps rr)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pg = std.heap.pageSize();
    const io = std.testing.io;
    const data = try std.testing.allocator.alloc(u8, 4 * pg);
    defer std.testing.allocator.free(data);
    @memset(data, 3);
    try tmp.dir.writeFile(io, .{ .sub_path = "x.q4x", .data = data });
    const filemap = @import("filemap.zig");
    const saved = filemap.random_views;
    defer filemap.random_views = saved;
    for ([_]bool{ true, false }) |on| {
        filemap.random_views = on;
        var ck = Checkpoint.init(std.testing.allocator);
        defer ck.deinit();
        const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/x.q4x", .{tmp.sub_path});
        defer std.testing.allocator.free(path);
        const m = try ck.mapFileExperts(io, path);
        try std.testing.expectEqual(@as(?bool, on), filemap.randomAt(std.testing.allocator, @intFromPtr(m.ptr)));
    }
}

fn testFile(a: std.mem.Allocator, header: []const u8, payload: usize) ![]u8 {
    const b = try a.alloc(u8, 8 + header.len + payload);
    std.mem.writeInt(u64, b[0..8], header.len, .little);
    @memcpy(b[8..][0..header.len], header);
    @memset(b[8 + header.len ..], 0);
    return b;
}

test "checkpoint: overflowing or empty shapes are errors, not panics" {
    const a = std.testing.allocator;
    const huge = try testFile(a,
        \\{"w":{"dtype":"BF16","shape":[4611686018427387904,8],"data_offsets":[0,0]}}
    , 0);
    defer a.free(huge);
    var c1 = Checkpoint.init(a);
    defer c1.deinit();
    try std.testing.expectError(error.InvalidSafetensors, c1.addSafetensors(huge));

    const odd = try testFile(a,
        \\{"s":{"dtype":"BF16","shape":[],"data_offsets":[0,2]},"z":{"dtype":"BF16","shape":[4,0],"data_offsets":[2,2]}}
    , 2);
    defer a.free(odd);
    var c2 = Checkpoint.init(a);
    defer c2.deinit();
    try c2.addSafetensors(odd);
    try std.testing.expectError(Error.ShapeMismatch, c2.mat("s", &.{}));
    try std.testing.expectError(Error.ShapeMismatch, c2.mat("z", &.{ 4, 0 }));
}

test "checkpoint: an unreadable index is named, not treated as missing" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "m/model.safetensors.index.json");
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/m", .{tmp.sub_path});
    defer a.free(dir);
    if (Checkpoint.openDir(io, a, dir)) |c| {
        var cc = c;
        cc.deinit();
        return error.TestUnexpectedResult;
    } else |e| {
        try std.testing.expect(e != error.FileNotFound);
    }
    try std.testing.expect(std.mem.indexOf(u8, diag.last, "model.safetensors.index.json") != null);
}

test "checkpoint index: shard names stay in the directory, tensors appear once" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const shard = try testFile(a,
        \\{"w":{"dtype":"BF16","shape":[2],"data_offsets":[0,4]}}
    , 4);
    defer a.free(shard);
    try tmp.dir.writeFile(io, .{ .sub_path = "x.safetensors", .data = shard });
    try tmp.dir.writeFile(io, .{ .sub_path = "y.safetensors", .data = shard });
    try tmp.dir.createDirPath(io, "m");
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/m", .{tmp.sub_path});
    defer a.free(dir);

    const cases = [_][]const u8{
        \\{"weight_map":{"w":"../x.safetensors"}}
        ,
        \\{"weight_map":{"w":"/etc/passwd"}}
        ,
        \\{"weight_map":{"w":"config.json"}}
        ,
        \\{"weight_map":{"w":"..\\x.safetensors"}}
        ,
        \\{"weight_map":{"w":"x.safetensors","v":"y.safetensors"}}
        ,
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "m/x.safetensors", .data = shard });
    try tmp.dir.writeFile(io, .{ .sub_path = "m/y.safetensors", .data = shard });
    for (cases) |idx| {
        try tmp.dir.writeFile(io, .{ .sub_path = "m/model.safetensors.index.json", .data = idx });
        if (Checkpoint.openDir(io, a, dir)) |c| {
            var cc = c;
            cc.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "m/model.safetensors.index.json", .data =
        \\{"weight_map":{"w":"x.safetensors"}}
    });
    var ok = try Checkpoint.openDir(io, a, dir);
    ok.deinit();
}

test "checkpoint index: a missing file is fine when it holds routed experts only, else it is named" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const shard = try testFile(a,
        \\{"w":{"dtype":"BF16","shape":[2],"data_offsets":[0,4]}}
    , 4);
    defer a.free(shard);
    try tmp.dir.writeFile(io, .{ .sub_path = "x.safetensors", .data = shard });
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "model.safetensors.index.json", .data =
        \\{"weight_map":{"w":"x.safetensors","m.layers.0.mlp.experts.down_proj":"e1.safetensors","m.layers.1.mlp.experts.gate_up_proj":"e1.safetensors","m.layers.1.mlp.experts.down_proj":"e2.safetensors"}}
    });
    var ck = try Checkpoint.openDir(io, a, dir);
    defer ck.deinit();
    try std.testing.expectEqual(@as(usize, 2), ck.absent.len);
    try std.testing.expect(ck.get("w") != null and ck.get("m.layers.0.mlp.experts.down_proj") == null);
    // the same file with one tensor zn needs
    try tmp.dir.writeFile(io, .{ .sub_path = "model.safetensors.index.json", .data =
        \\{"weight_map":{"w":"x.safetensors","m.layers.0.mlp.experts.down_proj":"e1.safetensors","m.layers.0.mlp.gate.weight":"e1.safetensors"}}
    });
    try std.testing.expectError(error.MissingModelFile, Checkpoint.openDir(io, a, dir));
    try std.testing.expectEqualStrings("1 of the model's 2 files are not there; 'e1.safetensors' is needed: it holds m.layers.0.mlp.gate.weight", diag.last);
}

test "replaceFrom: tensors of the same name and shape are swapped, others refused" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const st = struct {
        fn f(comptime head: []const u8, data: []const u8, buf: []u8) []const u8 {
            std.mem.writeInt(u64, buf[0..8], head.len, .little);
            @memcpy(buf[8..][0..head.len], head);
            @memcpy(buf[8 + head.len ..][0..data.len], data);
            return buf[0 .. 8 + head.len + data.len];
        }
    }.f;
    var b: [3][256]u8 = undefined;
    const dir = try std.fmt.allocPrint(t.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer t.allocator.free(dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "model.safetensors", .data = st("{\"a\":{\"dtype\":\"BF16\",\"shape\":[1,2],\"data_offsets\":[0,4]},\"b\":{\"dtype\":\"BF16\",\"shape\":[1,2],\"data_offsets\":[4,8]}}", "AAAABBBB", &b[0]) });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "new.safetensors", .data = st("{\"b\":{\"dtype\":\"BF16\",\"shape\":[1,2],\"data_offsets\":[0,4]}}", "CCCC", &b[1]) });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "bad.safetensors", .data = st("{\"b\":{\"dtype\":\"BF16\",\"shape\":[2,1],\"data_offsets\":[0,4]}}", "CCCC", &b[2]) });
    var ck = try Checkpoint.openDir(t.io, t.allocator, dir);
    defer ck.deinit();
    var pb: [128]u8 = undefined;
    try t.expectEqual(1, try ck.replaceFrom(t.io, try std.fmt.bufPrint(&pb, "{s}/new.safetensors", .{dir})));
    try t.expectEqualStrings("AAAA", ck.get("a").?.data);
    try t.expectEqualStrings("CCCC", ck.get("b").?.data);
    try t.expectError(error.ShapeMismatch, ck.replaceFrom(t.io, try std.fmt.bufPrint(&pb, "{s}/bad.safetensors", .{dir})));
}
