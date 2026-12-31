//! PLE rows read with direct I/O (operating_systems/dio.zig) from the extract or a package's shards
//! instead of through their mapping, so the table's pages never sit in the page cache: RAM
//! holds the row cache and the BF16 hot rows only. The read-ahead and warmer threads block in
//! pread (queue depth = threads). A row straddles two pages with odds (row_bytes-1)/4096 (3%
//! for q8g32's 136 bytes): it reads both, cheaper than a new padded file format.
//! ZINC_PLE_IO=mmap: off.
const std = @import("std");
const dio = @import("../../operating_systems/dio.zig");
const pf = @import("ple_file.zig");

/// Where a table's row 0 is.
pub const Part = struct { path: [:0]const u8, off: u64 };

pub const Direct = struct {
    files: []dio.File, // the extract, or the package's shards that hold tables
    at: []const At, // of each table
    per: u64, // rows a table
    row_bytes: usize,
    keep: dio.KeepAlive,
    reads: std.atomic.Value(u64) = .init(0),
    fails: std.atomic.Value(u64) = .init(0),

    const At = struct { file: u32, off: u64 };
    const a = std.heap.page_allocator;

    /// Direct reads of the extract at `path` (ple_file.use checked it).
    pub fn open(path: [*:0]const u8) !*Direct {
        const f = try dio.File.open(path);
        errdefer f.close();
        var hb: [pf.header_size]u8 align(dio.page) = undefined;
        if (try f.readPages(0, &hb) != hb.len) return error.Mismatch;
        const h = pf.read(&hb) orelse return error.Mismatch;
        if (f.size < h.fileBytes() or h.row_bytes > dio.page or h.pending != 0) return error.Mismatch;
        const files = try a.dupe(dio.File, &.{f});
        errdefer a.free(files);
        const at = try a.dupe(At, &.{.{ .file = 0, .off = pf.header_size }});
        errdefer a.free(at);
        return make(files, at, h.rows(), h.row_bytes);
    }

    /// Direct reads of tables of `per` rows each at `parts` (a package's shards).
    pub fn openParts(parts: []const Part, per: u64, row_bytes: usize) !*Direct {
        if (parts.len == 0 or per == 0 or row_bytes == 0 or row_bytes > dio.page) return error.Mismatch;
        const at = try a.alloc(At, parts.len);
        errdefer a.free(at);
        var files: std.ArrayList(dio.File) = .empty;
        errdefer {
            for (files.items) |f| f.close();
            files.deinit(a);
        }
        for (parts, at, 0..) |p, *t, i| {
            // tables lie in shard order: a new file only where the path changes
            if (i == 0 or !std.mem.eql(u8, p.path, parts[i - 1].path)) {
                try files.ensureUnusedCapacity(a, 1);
                files.appendAssumeCapacity(if (i == 0) try .open(p.path) else try .openLike(p.path, files.items[0]));
            }
            t.* = .{ .file = @intCast(files.items.len - 1), .off = p.off };
            if (files.items[t.file].size < p.off + per * row_bytes) return error.Mismatch;
        }
        const fs = try files.toOwnedSlice(a);
        errdefer {
            for (fs) |f| f.close();
            a.free(fs);
        }
        return make(fs, at, per, row_bytes);
    }

    fn make(files: []dio.File, at: []const At, per: u64, row_bytes: usize) !*Direct {
        const d = try a.create(Direct);
        d.* = .{ .files = files, .at = at, .per = per, .row_bytes = row_bytes, .keep = .{ .f = files[0], .period_ms = 200 } };
        d.keep.start();
        return d;
    }

    pub fn close(d: *Direct) void {
        d.keep.stop();
        for (d.files) |f| f.close();
        a.free(d.files);
        a.free(d.at);
        a.destroy(d);
    }

    threadlocal var tmp: [2 * dio.page]u8 align(dio.page) = undefined;

    /// Row r's stored bytes into out (row_bytes); false on a read error (use the mapping).
    pub fn fetch(d: *Direct, r: usize, out: []u8) bool {
        std.debug.assert(out.len == d.row_bytes and r < d.per * d.at.len);
        const t = d.at[@intCast(r / d.per)];
        const ok = d.files[t.file].readAt(t.off + (r % d.per) * d.row_bytes, out, &tmp);
        _ = (if (ok) &d.reads else &d.fails).fetchAdd(1, .monotonic);
        d.keep.touch();
        return ok;
    }
};

/// Whether to read PLE rows directly (ZINC_PLE_IO unset or "direct"; "mmap": no).
pub fn wanted() bool {
    const v = std.c.getenv("ZINC_PLE_IO") orelse return true;
    return !std.mem.eql(u8, std.mem.span(v), "mmap");
}
