//! Tests of rag.zig.
const std = @import("std");
const embed = @import("embed.zig");
const rag = @import("rag.zig");
const Mode = rag.Mode;
const Chunk = rag.Chunk;
const Budget = rag.Budget;
const chunkLines = rag.chunkLines;
const indexZip = rag.indexZip;
const indexZipBudget = rag.indexZipBudget;
const indexDir = rag.indexDir;
const indexDirSubBudget = rag.indexDirSubBudget;
const isSafeSubdir = rag.isSafeSubdir;
const search = rag.search;
const searchCtl = rag.searchCtl;
const buildTestZip = rag.buildTestZip;

test "rag indexes zip archive with exact file:line citations and skips binary/traversal entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const zip_bytes = try buildTestZip(a, &.{
        .{ .name = "docs/guide.md", .body = "line one intro\nline two setup\nline three zinc router uses GDN recurrence\nline four outro\n" },
        .{ .name = "src/other.txt", .body = "completely unrelated notes\nabout baking bread\n" },
        .{ .name = "../escape.txt", .body = "should never be indexed GDN recurrence\n" },
        .{ .name = "img/logo.png", .body = "\x89PNG\x00\x01\x02GDN recurrence" },
    });

    var chunks: std.ArrayList(Chunk) = .empty;
    try indexZip(a, std.testing.io, zip_bytes, "", .{ .chunk_bytes = 64 }, &chunks);
    const res = try search(a, chunks.items, "GDN recurrence", 3, null);
    try std.testing.expectEqual(Mode.bm25, res.mode);
    try std.testing.expect(res.hits.len >= 1);
    try std.testing.expectEqualStrings("docs/guide.md", res.hits[0].path);
    try std.testing.expect(res.hits[0].start_line <= 3 and res.hits[0].end_line >= 3);
    const cite = try res.hits[0].citation(a);
    try std.testing.expect(std.mem.startsWith(u8, cite, "docs/guide.md:"));
    for (res.hits) |h| {
        try std.testing.expect(std.mem.indexOf(u8, h.path, "escape") == null);
        try std.testing.expect(std.mem.indexOf(u8, h.path, "logo.png") == null);
    }
}

test "rag rejects Windows drive/ADS/device names and bounds failing zip entries" {
    try std.testing.expect(isSafeSubdir("docs/sub"));
    try std.testing.expect(!isSafeSubdir("C:/Windows"));
    try std.testing.expect(!isSafeSubdir("foo:stream"));
    try std.testing.expect(!isSafeSubdir("sub/NUL"));
    try std.testing.expect(!isSafeSubdir("con.txt"));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big_body = try a.alloc(u8, 256);
    @memset(big_body, 'x');
    const zip_bytes = try buildTestZip(a, &.{
        .{ .name = "a.txt", .body = big_body },
        .{ .name = "b.txt", .body = big_body },
        .{ .name = "c.txt", .body = "small ok\n" },
    });
    var budget: Budget = .{};
    var chunks: std.ArrayList(Chunk) = .empty;
    // max_file_bytes=64, max_total_bytes=128: two failing oversized entries exhaust the budget
    try indexZipBudget(a, std.testing.io, zip_bytes, "", .{ .max_file_bytes = 64, .max_total_bytes = 128 }, &budget, &chunks);
    try std.testing.expectEqual(@as(usize, 2), budget.entries_tried);
    try std.testing.expectEqual(@as(usize, 0), chunks.items.len);
    try std.testing.expect(budget.truncated);
}

test "rag enforces size budget during PDF extraction and deduplicates/caps query terms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    // craft a tiny valid PDF whose extracted text exceeds the tight 64-byte RAG budget
    const big_text = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi chi psi omega";
    const pdf_bytes = try std.fmt.allocPrint(
        a,
        "%PDF-1.4\n" ++
            "4 0 obj << /Type /Catalog /Pages 1 0 R >> endobj\n" ++
            "1 0 obj << /Type /Pages /Kids [2 0 R] /Count 1 >> endobj\n" ++
            "2 0 obj << /Type /Page /Parent 1 0 R /Contents 3 0 R >> endobj\n" ++
            "3 0 obj << /Length {d} >>\nstream\nBT ({s}) Tj ET\nendstream\nendobj\n",
        .{ big_text.len + 12, big_text },
    );

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "big.pdf", .data = pdf_bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "ok.txt", .data = "small needle\n" });

    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = pbuf[0..try tmp.dir.realPath(io, &pbuf)];

    var budget: Budget = .{};
    var chunks: std.ArrayList(Chunk) = .empty;
    try indexDirSubBudget(a, io, root, "", &.{}, .{ .max_file_bytes = 64, .max_total_bytes = 256 }, &budget, &chunks);
    try std.testing.expect(budget.truncated);
    for (chunks.items) |ch| try std.testing.expect(!std.mem.eql(u8, ch.path, "big.pdf"));

    // direct PDF extraction budget: parses cleanly at 4096B, rejects at 64B
    const pdf_mod = @import("pdf.zig");
    const parsed_pdf = try pdf_mod.textLimited(a, pdf_bytes, 4096);
    try std.testing.expect(std.mem.indexOf(u8, parsed_pdf, "alpha beta") != null);
    try std.testing.expectError(error.TooLarge, pdf_mod.textLimited(a, pdf_bytes, 64));

    // query with 200 repeated/distinct terms stays bounded and deduplicated
    var long_q: std.ArrayList(u8) = .empty;
    for (0..200) |i| try long_q.print(a, "term{d} needle ", .{i});
    var list: std.ArrayList(Chunk) = .empty;
    try chunkLines(a, "ok.txt", "small needle\n", 128, &list);
    const r = try search(a, list.items, long_q.items, 3, null);
    try std.testing.expectEqual(@as(usize, 1), r.hits.len);
}

test "rag indexes local folder, ignores symlinks, and hybrid mode finds semantic matches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "corpus/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "corpus/sub/animals.txt", .data = "cat\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "corpus/tools.txt", .data = "zinc zip\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "cat secret outside corpus\n" });
    if (@import("builtin").os.tag != .windows) {
        tmp.dir.symLink(io, "../secret.txt", "corpus/leak.txt", .{}) catch {};
    }

    var em_dir = std.testing.tmpDir(.{});
    defer em_dir.cleanup();
    try embed.bert.writeSyntheticDir(io, a, em_dir.dir);
    var ebuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const e_root = ebuf[0..try em_dir.dir.realPath(io, &ebuf)];
    var model = try embed.Model.loadDir(std.testing.allocator, io, e_root, 1);
    defer model.deinit();

    var cbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const c_root = try std.fmt.allocPrint(a, "{s}/corpus", .{cbuf[0..try tmp.dir.realPath(io, &cbuf)]});
    var chunks: std.ArrayList(Chunk) = .empty;
    try indexDir(a, io, c_root, &.{}, .{}, &chunks);
    for (chunks.items) |ch| try std.testing.expect(std.mem.indexOf(u8, ch.path, "leak.txt") == null);

    // pure semantic query ("feline") has zero lexical overlap with "cat", yet hybrid ranks sub/animals.txt first
    const res = try search(a, chunks.items, "feline", 2, &model);
    try std.testing.expectEqual(Mode.hybrid, res.mode);
    try std.testing.expect(res.hits.len >= 1);
    try std.testing.expectEqualStrings("sub/animals.txt", res.hits[0].path);
    try std.testing.expectEqual(@as(usize, 1), res.hits[0].start_line);
}

test "chunkLines never splits a UTF-8 character and cites the first real line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cjk: std.ArrayList(u8) = .empty;
    for (0..100) |_| try cjk.appendSlice(a, "漢字"); // 600 bytes, no newline
    var out: std.ArrayList(Chunk) = .empty;
    try chunkLines(a, "c.txt", cjk.items, 64, &out);
    var total: usize = 0;
    for (out.items) |c| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(c.text));
        total += c.text.len;
    }
    try std.testing.expectEqual(cjk.items.len, total);
    // invalid bytes still make progress
    const bad = try a.alloc(u8, 300);
    @memset(bad, 0x80);
    var out2: std.ArrayList(Chunk) = .empty;
    try chunkLines(a, "b.bin", bad, 64, &out2);
    try std.testing.expect(out2.items.len > 0);

    var out3: std.ArrayList(Chunk) = .empty;
    try chunkLines(a, "l.txt", "\n\n\nfoo\nbar\n", 128, &out3);
    try std.testing.expectEqual(@as(usize, 4), out3.items[0].start_line);
    try std.testing.expectEqual(@as(usize, 5), out3.items[0].end_line);
    var out4: std.ArrayList(Chunk) = .empty;
    try chunkLines(a, "w.txt", "\r\n  \r\nfoo\r\n", 128, &out4);
    try std.testing.expectEqual(@as(usize, 3), out4.items[0].start_line);
}

test "unreadable zip entries do not hide the files after them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zb = try buildTestZip(a, &.{
        .{ .name = "b1.txt", .body = "x" }, .{ .name = "b2.txt", .body = "x" },
        .{ .name = "b3.txt", .body = "x" }, .{ .name = "ok.txt", .body = "needle here\n" },
    });
    // break the local headers of the first three entries: z.read fails with NotZip
    var at: usize = 0;
    for (0..3) |_| {
        at = std.mem.indexOfPos(u8, zb, at, "PK\x03\x04").?;
        zb[at] = 'X';
        at += 4;
    }
    var budget: Budget = .{};
    var chunks: std.ArrayList(Chunk) = .empty;
    try indexZipBudget(a, std.testing.io, zb, "", .{ .max_file_bytes = 64, .max_total_bytes = 128 }, &budget, &chunks);
    try std.testing.expectEqual(@as(usize, 1), chunks.items.len);
}

test "hybrid search falls back to BM25 when the embed gate is taken or cancelled" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var em_dir = std.testing.tmpDir(.{});
    defer em_dir.cleanup();
    try embed.bert.writeSyntheticDir(io, a, em_dir.dir);
    var ebuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const e_root = ebuf[0..try em_dir.dir.realPath(io, &ebuf)];
    var model = try embed.Model.loadDir(std.testing.allocator, io, e_root, 1);
    defer model.deinit();
    var list: std.ArrayList(Chunk) = .empty;
    try chunkLines(a, "a.txt", "cat needle\n", 128, &list);
    {
        try std.testing.expect(embed.tryAcquire());
        defer embed.release();
        const r = try searchCtl(a, list.items, "needle", 3, &model, .{});
        try std.testing.expectEqual(Mode.bm25, r.mode);
        try std.testing.expectEqual(@as(usize, 1), r.hits.len);
    }
    var flag: std.atomic.Value(bool) = .init(true);
    const r = try searchCtl(a, list.items, "needle", 3, &model, .{ .cancel = &flag });
    try std.testing.expectEqual(Mode.bm25, r.mode);
    try std.testing.expectEqual(@as(usize, 1), r.hits.len);
}
