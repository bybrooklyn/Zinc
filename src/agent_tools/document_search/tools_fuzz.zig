//! Fuzz targets for the parsers of fetched and uploaded bytes (#154): pdf, zip/docx, html,
//! reader, passages, extract, MCP JSON-RPC. Each input must also finish in a few seconds.
const std = @import("std");
const fuzz = @import("../../tests/broken_input/fuzz.zig");
const pdf = @import("pdf.zig");
const zipr = @import("zipr.zig");
const html = @import("../web/html.zig");
const reader = @import("../web/reader.zig");
const passages = @import("../web/passages.zig");
const extract = @import("extract.zig");
const rpc = @import("../mcp/mcp_rpc.zig");

const slow_ms = 3000;
const opts: fuzz.Options = .{ .iters = 300, .cap = 256 << 20 };

/// An arena over the capped allocator (parsers here leak into one), and a time limit.
const Run = struct {
    arena: std.heap.ArenaAllocator,
    t0: std.Io.Timestamp,
    fn start(a: std.mem.Allocator) Run {
        return .{ .arena = .init(a), .t0 = std.Io.Clock.awake.now(std.testing.io) };
    }
    fn end(r: *Run) !void {
        r.arena.deinit();
        if (r.t0.durationTo(std.Io.Clock.awake.now(std.testing.io)).nanoseconds > slow_ms * 1_000_000) {
            std.debug.print("fuzz: input took over {d} ms\n", .{slow_ms});
            return error.Invariant;
        }
    }
};

const plain_pdf = "%PDF-1.4\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n" ++
    "3 0 obj\n<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>\nendobj\n" ++
    "4 0 obj\n<< /Length 44 >>\nstream\nBT /F1 12 Tf 72 700 Td (Hello PDF) Tj [(a) -20 (b)] TJ ET\nendstream\nendobj\n" ++
    "5 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\ntrailer\n<< /Root 1 0 R >>\n%%EOF\n";
const cmap = "/CIDInit begin\n1 begincodespacerange\n<00> <ff>\nendcodespacerange\n2 beginbfchar\n<01> <0041>\n<02> <00420043>\nendbfchar\n" ++
    "1 beginbfrange\n<10> <1f> <0061>\n<20> <22> [<0058> <0059> <005a>]\nendbfrange\nend\n";
const pdf_seeds = [_][]const u8{ @embedFile("../testdata/sample.pdf"), plain_pdf, "5 0 obj\n<< /ToUnicode 6 0 R >>\nendobj\n6 0 obj\n<< /Length 200 >>\nstream\n" ++ cmap ++ "\nendstream\nendobj\n" };

fn pdfOne(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    var r: Run = .start(gpa);
    _ = pdf.text(r.arena.allocator(), in) catch {};
    _ = pdf.textLimited(r.arena.allocator(), in, 1 << 16) catch {};
    try r.end();
}

test "fuzz: pdf" {
    try fuzz.run("pdf", &pdf_seeds, opts, {}, pdfOne);
}

const zip_seeds = [_][]const u8{ @embedFile("../testdata/two.zip"), @embedFile("../testdata/sample.docx") };

fn zipOne(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    var r: Run = .start(gpa);
    const a = r.arena.allocator();
    if (zipr.Zip.open(a, in)) |z| {
        for (z.entries) |x| _ = z.read(a, x, 1 << 20) catch {};
    } else |_| {}
    _ = zipr.inflate(a, in, .raw, 1 << 20) catch {};
    _ = zipr.inflate(a, in, .zlib, 1 << 20) catch {};
    _ = extract.docxLimited(a, in, 1 << 20) catch {};
    try r.end();
}

test "fuzz: zip, inflate, docx" {
    try fuzz.run("zip", &zip_seeds, opts, {}, zipOne);
}

const html_seeds = [_][]const u8{
    @embedFile("../testdata/web/blog.html"),
    @embedFile("../testdata/web/news.html"),
    @embedFile("../testdata/ddg.html"),
    "<html><head><title>T &amp; &#x41;&#65;&bogus;</title></head><body><article><h1>H</h1><p>One <b>two</b> <a href=x>link</a></p>" ++
        "<ul><li>a<li>b</ul><table><tr><td>1<td>2</table><pre>  code\n  x</pre><script>if (a<b) {}</script><!-- c --></article></body></html>",
};

fn htmlOne(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    var r: Run = .start(gpa);
    const a = r.arena.allocator();
    _ = html.title(in);
    _ = html.text(a, in) catch {};
    const t = html.text(a, in) catch "";
    var out: std.ArrayList(u8) = .empty;
    html.entities(a, t, &out) catch {};
    try r.end();
}

test "fuzz: html" {
    try fuzz.run("html", &html_seeds, opts, {}, htmlOne);
}

fn readerOne(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    var r: Run = .start(gpa);
    const a = r.arena.allocator();
    if (reader.read(a, in)) |p| {
        _ = reader.join(a, p.blocks) catch {};
        const secs = passages.sections(a, p.blocks, 400) catch &.{};
        for ([_]?usize{ null, 1, 0, std.math.maxInt(usize) }) |from| {
            const pk = passages.pick(a, secs, "the story 2 §", from, 600) catch continue;
            _ = pk;
        }
    } else |_| {}
    const blocks = reader.fromText(a, in) catch &.{};
    _ = reader.join(a, blocks) catch {};
    _ = passages.sections(a, blocks, 50) catch {};
    _ = reader.collapse(a, in) catch {};
    try r.end();
}

const words = "word word word word word word word word word word " ++ "word word word word word word word word word word " ++ "word word word word word word word word word word ";
const text_seeds = [_][]const u8{
    "# Title\n\nFirst paragraph. It has two sentences.\n\n## Part two\n\nBody text here with more words, enough to split.\n\n### \n\n#\n\n",
    "plain\n\n\n\nlines\r\n\r\nof text " ++ words,
};

test "fuzz: reader and passages on html and text" {
    try fuzz.run("reader", &(html_seeds ++ text_seeds), opts, {}, readerOne);
}

const names = [_][]const u8{ "a.pdf", "b.docx", "c.html", "d.txt", "e.zip", "f.png", "g.rs", "h" };

fn extractOne(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    var r: Run = .start(gpa);
    const a = r.arena.allocator();
    for (names) |n| {
        _ = extract.text(a, null, n, in, null) catch {};
        _ = extract.textLimited(a, null, n, in, null, 1 << 16) catch {};
    }
    try r.end();
}

test "fuzz: extract by file name" {
    try fuzz.run("extract", &(pdf_seeds ++ zip_seeds ++ [_][]const u8{html_seeds[3]} ++ text_seeds), .{ .iters = 150, .cap = 256 << 20 }, {}, extractOne);
}

const rpc_seeds = [_][]const u8{
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"tools\":[]}}",
    "{\"jsonrpc\":\"2.0\",\"id\":\"s1\",\"method\":\"ping\"}",
    "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"roots/list\",\"params\":{}}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"n\":1}}",
    "{\"jsonrpc\":\"2.0\",\"id\":1.5e300,\"error\":{\"code\":-1,\"message\":\"x\"}}",
};

fn rpcOne(_: void, gpa: std.mem.Allocator, in: []const u8) !void {
    var r: Run = .start(gpa);
    for ([_]u64{ 0, 3, std.math.maxInt(u64) }) |want| {
        const act = rpc.handle(gpa, in, want) catch continue;
        switch (act) {
            .reply => |m| {
                defer gpa.free(m);
                try fuzz.expectJson(gpa, m);
            },
            else => {},
        }
    }
    try r.end();
}

test "fuzz: mcp json-rpc handle" {
    try fuzz.run("mcp_rpc", &rpc_seeds, .{ .iters = 1000, .json = true }, {}, rpcOne);
}
