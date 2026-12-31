//! A package's file pages in memory: what is kept, advised and given back.
const std = @import("std");
const zb = @import("build.zig");
const zv = @import("verify.zig");
const mount = @import("mount.zig");
const engine = @import("../../engine/models/qwen4/model.zig");
pub const load = @import("../../app/commands/server/load.zig");
const mount_test = @import("mount_test.zig");
pub const testing = mount_test.testing;
pub const Checkpoint = mount_test.Checkpoint;
const fixture = mount_test.fixture;
const opts = mount_test.opts;
const logits = mount_test.logits;
const rawLogits = mount_test.rawLogits;

/// Resident pages of a mapping, Linux /proc/self/pagemap present bits over [ptr,ptr+len);
/// null elsewhere. (mincore reports page-cache presence for file mappings, which
/// readahead fills without faulting the PTEs — not residency.)
fn residentPages(ptr: [*]const u8, len: usize) ?usize {
    if (@import("builtin").os.tag != .linux) return null;
    const page = std.heap.pageSize();
    const npages = len / page;
    if (npages == 0) return 0;
    const io = testing.io;
    var f = std.Io.Dir.cwd().openFile(io, "/proc/self/pagemap", .{}) catch return null;
    defer f.close(io);
    var buf: [8192]u8 = undefined;
    var at: usize = @intFromPtr(ptr) / page * 8;
    var n: usize = 0;
    while (at < (@intFromPtr(ptr) / page + npages) * 8) {
        const want: usize = @min(buf.len, (@intFromPtr(ptr) / page + npages) * 8 - at);
        const got = f.readPositionalAll(io, buf[0..want], at) catch return null;
        if (got != want) return null;
        for (0..want / 8) |i| if (buf[i * 8 + 7] & 0x80 != 0) {
            n += 1;
        };
        at += want;
    }
    return n;
}

/// A total split() accepts whose experts share is below a file of `len` bytes: down 1 MiB at a time
/// from where the room (n - fixed - ple - kv) is safely positive.
fn cappingBudget(len: usize) !u64 {
    var z = engine.placement.qwen4;
    z.experts_file = len;
    const p = engine.ram_budget.Params{};
    const ctx = engine.placement.want.ctx;
    const base: u64 = p.fixed + p.ple_max + z.conv_fixed + @min(ctx, engine.placement.working) * z.conv_tok + 2 * len;
    var probe: u64 = base + base / 31; // covers sess0 = n/32 at the result
    while ((try engine.ram_budget.split(z, probe, ctx, p)).experts >= len) probe -= 1 << 20;
    return probe;
}

test "zir load: a tier of file pages holds the budget and gives the checkpoint's logits" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const xtier = @import("../../engine/experts/loading/small_ram/xtier.zig");
    const env = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    if (std.c.getenv("ZINC_XTIER") != null) return error.SkipZigTest;
    _ = env.setenv("ZINC_XTIER", "paged", 1); // (what a Mac does by itself)
    defer _ = env.unsetenv("ZINC_XTIER");
    var f = try fixture();
    defer f.deinit();
    const io = testing.io;
    const gpa = testing.allocator;
    const a = f.arena.allocator();
    const o = opts(&f, "ppaged", false);
    _ = try zb.build(io, gpa, &o, null);
    _ = try zv.verify(io, gpa, o.out_dir, null);
    var sink: std.Io.Writer.Allocating = .init(a);
    var ck: Checkpoint = undefined;
    var model = try load.model(io, gpa, a, o.out_dir, &ck, &sink.writer);
    defer ck.deinit();
    defer model.deinit();
    const rb = engine.ram_budget;
    const saved = .{ rb.request, rb.current };
    defer rb.request, rb.current = saved;
    rb.current = null;
    rb.request = try cappingBudget(ck.experts.?.bytes.len);
    _ = try load.useExperts(io, a, &ck, &model, null, &sink.writer);
    const t = xtier.current orelse return error.NoTier;
    defer {
        xtier.stop();
        t.destroy(std.heap.page_allocator);
        xtier.current = null;
    }
    try testing.expect(t.paged != null);
    try testing.expect(std.mem.indexOf(u8, sink.written(), "stay in memory as pages of the model file") != null);
    var raw = Checkpoint.init(gpa);
    defer raw.deinit();
    try raw.addSafetensors(f.st);
    const want = try rawLogits(&f, &raw);
    try testing.expectEqualSlices(f32, want, try logits(a, &model));
    try testing.expect(t.resident.load(.acquire) <= t.budget.load(.acquire));
    t.setBudget(0); // everything given back: read from the file again, the same
    try testing.expectEqualSlices(f32, want, try logits(a, &model));
}

test "zir load: experts stay demand-faulted under a small --ram budget" {
    var f = try fixture();
    defer f.deinit();
    const io = testing.io;
    const gpa = testing.allocator;
    const page = std.heap.pageSize();
    const o = opts(&f, "plazy", false);
    _ = try zb.build(io, gpa, &o, null);
    _ = try zv.verify(io, gpa, o.out_dir, null);
    var sink: std.Io.Writer.Allocating = .init(f.arena.allocator());
    defer sink.deinit();
    var ck: Checkpoint = undefined;
    var model = try load.model(io, gpa, f.arena.allocator(), o.out_dir, &ck, &sink.writer);
    defer ck.deinit();
    defer model.deinit();
    const w = ck.experts_window orelse return error.SkipZigTest; // single part: already lazy
    const pages = w.len / page;
    // Before attach: mount copied only edge pages (<=2 per 64 KiB part); the
    // file-backed interiors must still be cold. A whole-file copy (the macOS
    // flood) would fault every page here. (Linux mincore; null elsewhere.)
    if (residentPages(w.ptr, w.len)) |rp| {
        var interior_pages: usize = 0;
        for (w.file_ranges orelse &.{}) |r| interior_pages += (r[1] - r[0]) / page;
        try testing.expect(rp <= pages - interior_pages); // only copied edges resident
    }
    // Attach under a budget smaller than the file: the plan must really cap
    // resident experts (rb.current.experts < w.len), capResident must release
    // the tail, and the logits must stay bit-exact (demand faults read back).
    const rb = engine.ram_budget;
    const saved = .{ rb.request, rb.current };
    defer rb.request, rb.current = saved;
    // 4 GiB was larger than the tiny file and capped nothing.
    rb.request = null;
    rb.current = null;
    rb.request = try cappingBudget(w.len);
    rb.current = null;
    _ = try load.useExperts(io, f.arena.allocator(), &ck, &model, null, &sink.writer);
    try testing.expect(rb.current != null);
    try testing.expect(rb.current.?.experts < w.len); // the budget really caps this file
    // Per-page present check: no run of 4+ resident pages past `keep` in a file range.
    if (residentPages(w.ptr, w.len)) |_| {
        const keep = @as(usize, @intCast(std.mem.alignBackward(u64, rb.current.?.experts, page)));
        const vec = try testing.allocator.alloc(u8, w.len / page * 8);
        defer testing.allocator.free(vec);
        var pm = std.Io.Dir.cwd().openFile(io, "/proc/self/pagemap", .{}) catch return error.SkipZigTest;
        defer pm.close(io);
        _ = try pm.readPositionalAll(io, vec, @intFromPtr(w.ptr) / page * 8);
        for (w.file_ranges orelse &.{}) |r| {
            const a: usize = @max(r[0], keep);
            if (r[1] <= a) continue;
            var run: usize = 0;
            var i: usize = a;
            while (i < r[1]) : (i += page) {
                const pno = i / page;
                run = if (vec[pno * 8 + 7] & 0x80 != 0) run + 1 else 0;
                try testing.expect(run < 4);
            }
        }
    }
    // Demand-faulted bytes read back exact: logits match the raw checkpoint's.
    var raw = Checkpoint.init(gpa);
    defer raw.deinit();
    try raw.addSafetensors(f.st);
    const want = try rawLogits(&f, &raw);
    const got = try logits(f.arena.allocator(), &model);
    // useExperts installed expert tiers (load_tier.setup) over this model: stop
    // their driver thread and clear the global before the model goes, so no
    // later test rebalances over freed layers.
    @import("../../engine/experts/loading/small_ram/xtier.zig").stop();
    if (@import("../../engine/experts/loading/small_ram/xtier.zig").current) |t| t.destroy(std.heap.page_allocator);
    @import("../../engine/experts/loading/small_ram/xtier.zig").current = null;
    try testing.expectEqualSlices(f32, want, got);
}

test "zir load: random_views advises the experts' file views themselves (smaps rr)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var f = try fixture();
    defer f.deinit();
    const io = testing.io;
    const o = opts(&f, "prand", false);
    _ = try zb.build(io, testing.allocator, &o, null);
    _ = try zv.verify(io, testing.allocator, o.out_dir, null);
    const filemap = @import("../../engine/hardware/filemap.zig");
    const saved = filemap.random_views;
    defer filemap.random_views = saved;
    for ([_]bool{ true, false }) |on| {
        filemap.random_views = on;
        var sink: std.Io.Writer.Allocating = .init(f.arena.allocator());
        defer sink.deinit();
        var ck: Checkpoint = undefined;
        var model = try load.model(io, testing.allocator, f.arena.allocator(), o.out_dir, &ck, &sink.writer);
        defer ck.deinit();
        defer model.deinit();
        if (ck.experts_window) |w| {
            const r = (w.file_ranges orelse return error.SkipZigTest)[0];
            try testing.expectEqual(@as(?bool, on), filemap.randomAt(testing.allocator, @intFromPtr(w.ptr) + r[0]));
        } else {
            const b = ck.experts.?.bytes; // single part: bytes() view, advised in experts()
            try testing.expectEqual(@as(?bool, on), filemap.randomAt(testing.allocator, @intFromPtr(b.ptr)));
        }
    }
}

test "zir load: random_views advises a single-part package's experts view (smaps rr)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var f = try fixture();
    defer f.deinit();
    const io = testing.io;
    var o = opts(&f, "prand1", false);
    o.shard_max = 1 << 30; // one part: experts() takes bytes(), not the window
    _ = try zb.build(io, testing.allocator, &o, null);
    _ = try zv.verify(io, testing.allocator, o.out_dir, null);
    const filemap = @import("../../engine/hardware/filemap.zig");
    const saved = filemap.random_views;
    defer filemap.random_views = saved;
    for ([_]bool{ true, false }) |on| {
        filemap.random_views = on;
        var sink: std.Io.Writer.Allocating = .init(f.arena.allocator());
        defer sink.deinit();
        var ck: Checkpoint = undefined;
        var model = try load.model(io, testing.allocator, f.arena.allocator(), o.out_dir, &ck, &sink.writer);
        defer ck.deinit();
        defer model.deinit();
        try testing.expect(ck.experts_window == null); // the single-part path
        try testing.expectEqual(@as(?bool, on), filemap.randomAt(testing.allocator, @intFromPtr(ck.experts.?.bytes.ptr)));
    }
}

test "zir load: capResident never releases copied (non-file-backed) pages" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: no anonymous mmap
    const page = std.heap.pageSize();
    const len = page * 64;
    const m = try std.posix.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(m);
    for (0..len / page) |i| m[i * page] = @truncate(i + 1); // copied bytes: only copy
    // Window whose file-backed range is pages [32,48): budget keeps 8 pages.
    // The copied tail past the budget must stay resident and exact; only the
    // file-backed range may go cold.
    const ranges = [_][2]usize{.{ page * 32, page * 48 }};
    mount.capResident(.{ .ptr = m.ptr, .len = len, .budget = page * 8, .file_ranges = &ranges });
    if (residentPages(m.ptr, len)) |rp| {
        try testing.expectEqual(@as(usize, len / page - 16), rp); // only [32,48) released
        for (48..64) |i| try testing.expectEqual(@as(u8, @truncate(i + 1)), m[i * page]); // copied tail intact
        for (0..8) |i| try testing.expectEqual(@as(u8, @truncate(i + 1)), m[i * page]);
    }
}

test "zir load: partEdges clamps a short mid-page congruent part" {
    const pg: usize = 4096;
    const addr: usize = pg + 100; // mid-page
    // 50-byte part, congruent (off % pg == addr % pg): no interior, whole part copied
    try std.testing.expectEqual([2]usize{ 50, 50 }, mount.partEdges(addr, 50, pg, true));
    // part ending exactly at the next page boundary: lead may reach n, tail=lead
    try std.testing.expectEqual([2]usize{ pg - 100, pg - 100 }, mount.partEdges(addr, pg - 100, pg, true));
    // longer congruent part: interior [lead, aligned tail)
    try std.testing.expectEqual([2]usize{ pg - 100, 2 * pg - 100 }, mount.partEdges(addr, 2 * pg, pg, true));
    // non-congruent: whole part copied
    try std.testing.expectEqual([2]usize{ 5000, 5000 }, mount.partEdges(addr, 5000, pg, false));
    // page-aligned start: no lead copy
    try std.testing.expectEqual([2]usize{ 0, pg }, mount.partEdges(0, pg + 10, pg, true));
}

test "zir load: capResident hands back pages past the budget without reading" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Windows: no anonymous mmap
    const page = std.heap.pageSize();
    const len = page * 64;
    const m = try std.posix.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(m);
    // Fault every page in, then cap to 8 pages: the tail must go cold again.
    for (0..len / page) |i| m[i * page] = 1;
    if (residentPages(m.ptr, len)) |rp| try testing.expectEqual(@as(usize, len / page), rp);
    mount.capResident(.{ .ptr = m.ptr, .len = len, .budget = page * 8 });
    if (residentPages(m.ptr, len)) |rp| try testing.expect(rp <= 8);
    // Untouched mapping: capResident faults nothing in.
    const m2 = try std.posix.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(m2);
    mount.capResident(.{ .ptr = m2.ptr, .len = len, .budget = page * 8 });
    if (residentPages(m2.ptr, len)) |rp| try testing.expectEqual(@as(usize, 0), rp);
}
