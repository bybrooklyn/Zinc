//! An upload's kind and its text: PDF, DOCX, HTML, Markdown/text/code as they are.
const std = @import("std");
const pdf = @import("pdf.zig");
const html = @import("../web/html.zig");
const zipr = @import("zipr.zig");

pub const Kind = enum { image, document, code, archive };

const images = [_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp" };
const archives = [_][]const u8{ ".zip", ".tar", ".tgz", ".tar.gz" };
const docs = [_][]const u8{ ".pdf", ".docx", ".md", ".markdown", ".txt", ".rst", ".html", ".htm", ".csv", ".log", ".org", ".tex" };

fn endsWithAny(name: []const u8, list: []const []const u8) bool {
    for (list) |e| if (std.ascii.endsWithIgnoreCase(name, e)) return true;
    return false;
}

pub fn kindOf(name: []const u8) Kind {
    if (endsWithAny(name, &images)) return .image;
    if (endsWithAny(name, &archives)) return .archive;
    if (endsWithAny(name, &docs)) return .document;
    return .code;
}

/// The text of a document or code file ("" for images and archives). A PDF the built-in
/// reader cannot read falls back to pdftotext, in the sandbox, on the bytes already here.
pub fn text(a: std.mem.Allocator, io: ?std.Io, name: []const u8, data: []const u8, path: ?[]const u8) ![]const u8 {
    _ = path;
    switch (kindOf(name)) {
        .image, .archive => return "",
        else => {},
    }
    if (std.ascii.endsWithIgnoreCase(name, ".pdf") or std.mem.startsWith(u8, data, "%PDF")) {
        const t = pdf.text(a, data) catch "";
        if (readable(t)) return t;
        if (io != null) if (pdftotext(a, io.?, data)) |x| return x else |_| {};
        return t;
    }
    if (std.ascii.endsWithIgnoreCase(name, ".docx")) return docx(a, data);
    if (std.ascii.endsWithIgnoreCase(name, ".html") or std.ascii.endsWithIgnoreCase(name, ".htm")) return html.text(a, data);
    return utf8(a, data);
}

/// Bounded text extraction for RAG and untrusted files: never inflates PDF/DOCX streams or
/// returns extracted text beyond `limit` bytes.
pub fn textLimited(a: std.mem.Allocator, io: ?std.Io, name: []const u8, data: []const u8, path: ?[]const u8, limit: usize) ![]const u8 {
    _ = path;
    switch (kindOf(name)) {
        .image, .archive => return "",
        else => {},
    }
    if (std.ascii.endsWithIgnoreCase(name, ".pdf") or std.mem.startsWith(u8, data, "%PDF")) {
        const t = try pdf.textLimited(a, data, limit);
        if (readable(t)) return t;
        if (io != null) if (pdftotextLimited(a, io.?, data, limit)) |x| return x else |_| {};
        return t;
    }
    if (std.ascii.endsWithIgnoreCase(name, ".docx")) {
        const t = try docxLimited(a, data, limit);
        if (t.len > limit) return error.TooLarge;
        return t;
    }
    if (std.ascii.endsWithIgnoreCase(name, ".html") or std.ascii.endsWithIgnoreCase(name, ".htm")) {
        const t = try html.text(a, data);
        if (t.len > limit) return error.TooLarge;
        return t;
    }
    const t = try utf8(a, data);
    if (t.len > limit) return error.TooLarge;
    return t;
}

/// Mostly letters and spaces: the extractor understood the file.
fn readable(t: []const u8) bool {
    if (t.len < 16) return false;
    var good: usize = 0;
    for (t) |c| good += @intFromBool(std.ascii.isAlphanumeric(c) or c == ' ' or c == '\n' or c >= 0x80);
    return good * 10 >= t.len * 8;
}

fn pdftotext(a: std.mem.Allocator, io: std.Io, data: []const u8) ![]const u8 {
    return pdftotextLimited(a, io, data, 64 << 20);
}

/// System pdftotext on an untrusted PDF, as the user, is two risks: poppler bugs run with
/// the user's rights, and a crafted file hangs the thread. So it runs only inside the
/// run_code sandbox (no host files but /usr and a throwaway workspace holding the PDF),
/// with a wall-clock cap; where there is no sandbox it does not run at all.
fn pdftotextLimited(a: std.mem.Allocator, io: std.Io, data: []const u8, limit: usize) ![]const u8 {
    return pdftotextWithin(a, io, data, limit, 30_000); // the deadline: a crafted PDF must not hang the thread
}

fn pdftotextWithin(a: std.mem.Allocator, io: std.Io, data: []const u8, limit: usize, wall_ms: u32) ![]const u8 {
    const sandbox = @import("../sandbox/sandbox.zig");
    const libc = @import("../../operating_systems/pc.zig").c;
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const dir = try std.fmt.allocPrint(a, "{s}/zinc-pdf-{x}", .{ std.mem.span(libc.getenv("TMPDIR") orelse "/tmp"), rnd });
    defer a.free(dir);
    const is_win = @import("builtin").os.tag == .windows;
    try std.Io.Dir.cwd().createDir(io, dir, if (is_win) .default_dir else .fromMode(0o700));
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/in.pdf", .{dir}), .data = data, .flags = .{ .permissions = if (is_win) .default_file else .fromMode(0o600) } });
    var r = sandbox.run(a, io, .{
        .workspace = dir,
        .language = .bash,
        .code = "pdftotext -layout in.pdf -",
        .limits = .{ .wall_ms = wall_ms, .cpu_s = 30, .output_bytes = limit },
    }) catch |e| return if (e == error.OutOfMemory) e else error.PdftotextFailed;
    defer r.deinit(a);
    if (r.timed_out or r.exit_code != 0) return error.PdftotextFailed;
    return a.dupe(u8, r.stdout);
}

/// Bad bytes become U+FFFD.
pub fn utf8(a: std.mem.Allocator, data: []const u8) ![]const u8 {
    @setRuntimeSafety(true);
    if (std.unicode.utf8ValidateSlice(data)) return data;
    return std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(data)});
}

/// word/document.xml's runs: paragraphs as lines, tabs and breaks kept.
pub fn docx(a: std.mem.Allocator, data: []const u8) ![]const u8 {
    return docxLimited(a, data, 64 << 20);
}

pub fn docxLimited(a: std.mem.Allocator, data: []const u8, limit: usize) ![]const u8 {
    @setRuntimeSafety(true);
    const z = try zipr.Zip.open(a, data);
    const x = try z.read(a, z.find("word/document.xml") orelse return error.NotDocx, limit);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, x, i, '<')) |lt| {
        const gt = std.mem.indexOfScalarPos(u8, x, lt, '>') orelse break;
        const tag = x[lt + 1 .. gt];
        i = gt + 1;
        if (std.mem.startsWith(u8, tag, "w:t") and (tag.len == 3 or tag[3] == ' ' or tag[3] == '>')) {
            if (tag[tag.len - 1] == '/') continue;
            const end = std.mem.indexOfPos(u8, x, i, "</w:t>") orelse break;
            try html.entities(a, x[i..end], &out);
            i = end + 6;
        } else if (std.mem.eql(u8, tag, "/w:p")) {
            try out.append(a, '\n');
        } else if (std.mem.startsWith(u8, tag, "w:tab")) {
            try out.append(a, '\t');
        } else if (std.mem.startsWith(u8, tag, "w:br") or std.mem.startsWith(u8, tag, "w:cr")) {
            try out.append(a, '\n');
        }
    }
    return out.items;
}

test "kinds by name" {
    try std.testing.expectEqual(Kind.image, kindOf("a.PNG"));
    try std.testing.expectEqual(Kind.archive, kindOf("x.tar.gz"));
    try std.testing.expectEqual(Kind.document, kindOf("r.pdf"));
    try std.testing.expectEqual(Kind.code, kindOf("main.zig"));
}

test "docx paragraphs and entities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const t = try text(arena.allocator(), null, "r.docx", @embedFile("../testdata/sample.docx"), null);
    try std.testing.expectEqualStrings("Title & more\nSecond\tpara\n", t);
    const u = try text(arena.allocator(), null, "x.txt", "ok \xff", null);
    try std.testing.expectEqualStrings("ok \u{fffd}", u);
}

test "kinds: case, double extensions, unknown and empty names" {
    try std.testing.expectEqual(Kind.archive, kindOf("X.TAR.GZ"));
    try std.testing.expectEqual(Kind.archive, kindOf("a.tgz"));
    try std.testing.expectEqual(Kind.image, kindOf("IMG.JPEG"));
    try std.testing.expectEqual(Kind.document, kindOf("notes.MD"));
    try std.testing.expectEqual(Kind.document, kindOf("page.HTML"));
    try std.testing.expectEqual(Kind.code, kindOf("script.py"));
    try std.testing.expectEqual(Kind.code, kindOf(""));
    try std.testing.expectEqual(Kind.code, kindOf("no-extension"));
    // a name merely containing an image suffix is not an image
    try std.testing.expectEqual(Kind.code, kindOf("photo.png.backup"));
}

test "text: images and archives yield nothing; html is stripped; bad utf8 is healed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("", try text(a, null, "p.png", "\x89PNGgarbage", null));
    try std.testing.expectEqualStrings("", try text(a, null, "a.zip", "PK\x03\x04garbage", null));
    try std.testing.expectEqualStrings("hello world", try text(a, null, "p.html", "<p>hello <b>world</b></p>", null));
    try std.testing.expectEqualStrings("plain", try text(a, null, "n.txt", "plain", null));
    // valid utf8 passes through untouched, invalid bytes become U+FFFD
    try std.testing.expectEqualStrings("caf\u{e9}", try text(a, null, "n.txt", "caf\u{e9}", null));
    try std.testing.expectEqualStrings("a\u{fffd}b", try utf8(a, "a\xffb"));
    // a PDF magic header with no readable text still yields "" (no path, no pdftotext)
    try std.testing.expectEqualStrings("", try text(a, null, "x.bin", "%PDF-1.4 garbage", null));
}

test "pdftotext runs in the sandbox and reads a PDF the built-in passes over" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const sandbox = @import("../sandbox/sandbox.zig");
    if (sandbox.check(aa, io) != null) return error.SkipZigTest;
    if (sandbox.which(aa, io, "pdftotext") == null) return error.SkipZigTest;
    const pdfdata =
        "%PDF-1.4\n" ++
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
        "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >> endobj\n" ++
        "4 0 obj << /Length 46 >> stream\n" ++
        "BT /F1 24 Tf 100 700 Td (Hello sandbox) Tj ET\n" ++
        "endstream endobj\n" ++
        "5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> endobj\n" ++
        "trailer << /Root 1 0 R >>\n%%EOF\n";
    const got = try pdftotext(aa, io, pdfdata);
    try std.testing.expect(std.mem.indexOf(u8, got, "Hello sandbox") != null);
    // junk under the same cap is a failure, not a hang
    try std.testing.expectError(error.PdftotextFailed, pdftotext(aa, io, "%PDF-1.4 garbage"));
    // a 1 ms wall on a good PDF: the deadline fires (spawn alone takes longer)
    try std.testing.expectError(error.PdftotextFailed, pdftotextWithin(aa, io, pdfdata, 1 << 20, 1));
}

test "docx: a zip without word/document.xml is NotDocx; junk is NotZip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sample = @embedFile("../testdata/sample.docx");
    // zip of a.txt and dir/b.txt only (`two.zip`), no word/document.xml
    try std.testing.expectError(error.NotDocx, text(a, null, "r.docx", @embedFile("../testdata/two.zip"), null));
    // truncated and empty inputs are not zips at all
    const half = sample[0 .. sample.len / 2];
    try std.testing.expectError(error.NotZip, text(a, null, "r.docx", half, null));
    try std.testing.expectError(error.NotZip, text(a, null, "r.docx", "", null));
}
