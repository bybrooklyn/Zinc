//! Tests of pdf.zig.
const std = @import("std");
const libc = @import("../../operating_systems/pc.zig").c;
const pdf = @import("pdf.zig");
const max_total = pdf.max_total;
const max_cmap = pdf.max_cmap;
const max_content = pdf.max_content;
const Obj = pdf.Obj;
const CMap = pdf.CMap;
const text = pdf.text;
const decode = pdf.decode;
const objStream = pdf.objStream;
const parseCMap = pdf.parseCMap;
const content = pdf.content;

test "text from a Flate page with a ToUnicode CMap and an object stream" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const t = try text(arena.allocator(), @embedFile("../testdata/sample.pdf"));
    try std.testing.expect(std.mem.indexOf(u8, t, "Hello PDF world") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "Second line (é)") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "Mapped: AB") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "Page two").? > std.mem.indexOf(u8, t, "Hello PDF world").?);
}

test "decode: a zlib stream whose Adler-32 ends in a newline still inflates (tools2 #9)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var body: [8]u8 = "payload0".*;
    var sum: u32 = 0;
    for (0..256) |i| { // a payload whose checksum low byte is '\n'
        body[7] = @intCast(i);
        sum = std.hash.Adler32.hash(&body);
        if (sum & 0xff == '\n') break;
    }
    var z: std.ArrayList(u8) = .empty;
    try z.appendSlice(a, &.{ 0x78, 0x01, 0x01, 8, 0, 0xF7, 0xFF });
    try z.appendSlice(a, &body);
    try z.appendSlice(a, &.{ @intCast(sum >> 24), @intCast((sum >> 16) & 0xff), @intCast((sum >> 8) & 0xff), @intCast(sum & 0xff) });
    var budget: usize = 1 << 20;
    const out = (try decode(a, "<< /Filter /FlateDecode >>", z.items, &budget, true)).?;
    try std.testing.expectEqualSlices(u8, &body, out);
}

test "hostile PDFs: object stream offsets that go back, and a CMap range with a long value (tools2 #10 #11)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var objs: std.AutoHashMapUnmanaged(u32, Obj) = .empty;
    const hdr = "1 0 2 100 3 0 4 100 5 0 ";
    const s = try std.mem.concat(a, u8, &.{ hdr, try rep(a, "x", 200) });
    try objStream("<< /N 5 /First 24 >>", s, &objs, a);
    try std.testing.expect(objs.count() <= 2); // stops at the first offset that goes back
    var w: usize = 0;
    const m = try parseCMap(a, try std.mem.concat(a, u8, &.{ "beginbfrange\n<0000> <ffff> <", try rep(a, "0041", 40), ">\nendbfrange" }), &w);
    try std.testing.expectEqual(@as(usize, 0), m.map.count());
}

test "hostile PDFs: cut and mutated copies never crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = @embedFile("../testdata/sample.pdf");
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    var n: usize = 0;
    while (n < 300) : (n += 1) {
        const buf = try a.dupe(u8, src[0 .. r.uintLessThan(usize, src.len) + 1]);
        for (0..r.uintLessThan(usize, 8)) |_| buf[r.uintLessThan(usize, buf.len)] = r.int(u8);
        _ = text(a, buf) catch {};
    }
    // object streams: an offset that would overflow first + off, a number past u32
    var objs: std.AutoHashMapUnmanaged(u32, Obj) = .empty;
    const body = "7 0 8 18446744073709551615 99999999999 0 xxxxxxxx";
    try objStream("/N 3 /First 41", body, &objs, a);
    try std.testing.expectEqual(@as(u32, 1), objs.count());
    try std.testing.expectEqualStrings("xxxxxxxx", objs.get(7).?.dict);
    // a page tree that lists itself
    _ = try text(a, "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj 2 0 obj << /Kids [2 0 R 2 0 R] >> endobj");
}

test "hostile PDFs: a content stream with no operators does not grow the operand stack without bound" {
    var buf: [16 << 20]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const a = fba.allocator();
    const stream = try rep(a, "0 ", 2 << 20); // 4 MiB
    var cmaps: std.StringHashMapUnmanaged(*CMap) = .empty;
    var out: std.ArrayList(u8) = .empty;
    try content(a, stream, &cmaps, &out, max_total);
}

test "hostile PDFs: one big CMap named by many fonts is parsed once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc: std.ArrayList(u8) = .empty;
    try doc.appendSlice(a, "9 0 obj << /ToUnicode 8 0 R >> endobj 8 0 obj << >> stream\nbeginbfrange\n");
    try doc.appendSlice(a, try rep(a, "<0000> <ffff> <0041>\n", 4));
    try doc.appendSlice(a, "endbfrange\nendstream endobj 7 0 obj << /Font << ");
    for (0..60) |k| try doc.print(a, "/F{d} 9 0 R ", .{k});
    try doc.appendSlice(a, ">> >> endobj");
    _ = try text(a, doc.items);
    try std.testing.expect(arena.queryCapacity() < 256 << 20); // was 2.5 GiB
}

test "hostile PDFs: one range's destination array stops at the map's budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: usize = 0;
    const arr = try std.mem.concat(a, u8, &.{ "beginbfrange\n<0000> <ffff> [", try rep(a, "<0041>", max_cmap + 5000), "]\nendbfrange" });
    try std.testing.expect((try parseCMap(a, arr, &w)).map.count() <= max_cmap and w <= max_cmap);
}

fn rep(a: std.mem.Allocator, s: []const u8, n: usize) ![]const u8 {
    const out = try a.alloc(u8, s.len * n);
    for (0..n) |k| @memcpy(out[k * s.len ..][0..s.len], s);
    return out;
}

test "hostile PDFs finish in linear time (a fetched page holds the model)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ts: libc.timespec = undefined;
    _ = libc.clock_gettime(.MONOTONIC, &ts);
    const t0 = ts.sec;
    // many objects, none closed: each scanned to the end was quadratic
    _ = try text(a, try rep(a, "1 0 obj stream ", 60_000));
    // a CMap of many full-width ranges: 65536 entries each
    const cm = try rep(a, "<0000> <ffff> <0041>\n", 4000);
    var w: usize = 0;
    const m = try parseCMap(a, try std.mem.concat(a, u8, &.{ "beginbfrange\n", cm, "endbfrange" }), &w);
    try std.testing.expect(m.map.count() <= 65536);
    _ = libc.clock_gettime(.MONOTONIC, &ts);
    try std.testing.expect(ts.sec - t0 < 4);
    // one big content stream listed by many pages, and many objects naming one big font dict
    var doc: std.ArrayList(u8) = .empty;
    try doc.appendSlice(a, "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj 2 0 obj << /Kids [3 0 R] >> endobj 3 0 obj << /Contents [");
    try doc.appendSlice(a, try rep(a, "5 0 R ", 200));
    try doc.appendSlice(a, "] >> endobj 5 0 obj << /Length 0 >> stream\n");
    try doc.appendSlice(a, try rep(a, "(ab) Tj\n", 128 << 10)); // 1 MiB
    try doc.appendSlice(a, "endstream endobj 6 0 obj << ");
    try doc.appendSlice(a, try rep(a, "/F 9 0 R ", 50_000));
    try doc.appendSlice(a, ">> endobj ");
    for (10..20_010) |k| try doc.print(a, "{d} 0 obj << /Font 6 0 R >> endobj ", .{k});
    const out = try text(a, doc.items);
    try std.testing.expect(out.len <= max_content / 3); // parsing stopped at the budget
}
