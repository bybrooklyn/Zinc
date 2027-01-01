//! show's parse, sniff and chart forms: no files, no network.
const std = @import("std");
const show = @import("show.zig");
const picture = @import("../files/picture.zig");
const t = std.testing;

fn parsed(a: std.mem.Allocator, s: []const u8) !show.Parsed {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, s, .{});
    return show.parse(a, v.object);
}

fn noText(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    return switch (try parsed(a, s)) {
        .ok => error.TestUnexpectedResult,
        .no => |why| why,
    };
}

test "show parse: gallery, compare and choose as meant" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const g = switch (try parsed(a, "{\"mode\":\"gallery\",\"items\":[{\"path\":\"a.png\",\"caption\":\"A\\ncat\"}]}")) {
        .ok => |r| r,
        .no => return error.TestUnexpectedResult,
    };
    try t.expectEqual(show.Mode.gallery, g.mode);
    try t.expectEqualStrings("a.png", g.items[0].path.?);
    try t.expectEqualStrings("A cat", g.items[0].caption); // one line, or the list breaks
    const c = switch (try parsed(a, "{\"mode\":\"compare\",\"items\":[{\"url\":\"https://x.example/a.jpg\"},{\"path\":\"b.png\",\"label\":\"B\"}]}")) {
        .ok => |r| r,
        .no => return error.TestUnexpectedResult,
    };
    try t.expectEqual(@as(usize, 2), c.items.len);
    try t.expect(c.items[0].isUrl() and !c.items[1].isUrl());
    const ch = switch (try parsed(a, "{\"mode\":\"choose\",\"question\":\"Which door?\",\"items\":[{\"path\":\"a.png\",\"label\":\"Red\"},{\"path\":\"b.png\",\"label\":\"Blue\"}]}")) {
        .ok => |r| r,
        .no => return error.TestUnexpectedResult,
    };
    try t.expectEqualStrings("Which door?", ch.question);
    // the list the model and the person read carries numbers, names and sources
    const entries = [_]show.Entry{ .{ .source = "a.png", .name = "A cat" }, .{ .source = "https://x.example/b.jpg", .name = "https://x.example/b.jpg" } };
    try t.expectEqualStrings("Shown to the person:\n1. A cat (a.png)\n2. https://x.example/b.jpg", try show.shownText(a, .gallery, &entries));
}

test "show parse: what is no picture or no choice says how" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{
        "{}",
        "{\"mode\":\"slideshow\"}",
        "{\"mode\":\"gallery\"}",
        "{\"mode\":\"gallery\",\"items\":[]}",
        "{\"mode\":\"gallery\",\"items\":[{}]}",
        "{\"mode\":\"gallery\",\"items\":[{\"path\":\"a.png\",\"url\":\"https://x.example/a.png\"}]}",
        "{\"mode\":\"gallery\",\"items\":[{\"url\":\"ftp://x.example/a.png\"}]}",
        "{\"mode\":\"gallery\",\"items\":[{\"url\":\"https://user@x.example/a.png\"}]}",
        "{\"mode\":\"compare\",\"items\":[{\"path\":\"a.png\"}]}",
        "{\"mode\":\"choose\",\"question\":\"Which?\",\"items\":[{\"path\":\"a.png\",\"label\":\"A\"}]}",
        "{\"mode\":\"choose\",\"question\":\"Which?\",\"items\":[{\"path\":\"a.png\"},{\"path\":\"b.png\",\"label\":\"B\"}]}",
        "{\"mode\":\"choose\",\"items\":[{\"path\":\"a.png\",\"label\":\"A\"},{\"path\":\"b.png\",\"label\":\"B\"}]}",
        "{\"mode\":\"draw\"}",
        "{\"mode\":\"draw\",\"chart\":{\"kind\":\"bar\",\"labels\":[\"a\"],\"series\":[{\"values\":[1,2]}]}}",
        "{\"mode\":\"draw\",\"chart\":{\"kind\":\"pie\",\"labels\":[\"a\"],\"series\":[{\"values\":[1]}]}}",
        "{\"mode\":\"draw\",\"mermaid\":\"graph TD\",\"chart\":{\"kind\":\"bar\",\"labels\":[\"a\"],\"series\":[{\"values\":[1]}]}}",
    }) |s| {
        const why = try noText(a, s);
        try t.expect(why.len > 0);
    }
    // thirteen pictures are too many in one call
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, "{\"mode\":\"gallery\",\"items\":[");
    for (0..13) |i| try many.print(a, "{s}{{\"path\":\"p{d}.png\"}}", .{ if (i > 0) "," else "", i });
    try many.appendSlice(a, "]}");
    try t.expect((try noText(a, many.items)).len > 0);
}

test "show draw: chart data as mermaid for the terminal and as zinc-ui for the page" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const r = switch (try parsed(a, "{\"mode\":\"draw\",\"title\":\"Speed\",\"chart\":{\"kind\":\"bar\",\"unit\":\"tok/s\",\"labels\":[\"a\",\"b,c\"],\"series\":[{\"name\":\"raw\",\"values\":[1,2.5]},{\"values\":[3,4]}]}}")) {
        .ok => |x| x,
        .no => return error.TestUnexpectedResult,
    };
    const ch = r.chart.?;
    const mer = try show.chartMermaid(a, ch, r.title);
    try t.expect(std.mem.indexOf(u8, mer, "title Speed") != null);
    try t.expect(std.mem.indexOf(u8, mer, "x-axis [a, b c]") != null); // a comma would split the label
    try t.expect(std.mem.indexOf(u8, mer, "bar \"raw\" [1, 2.5]") != null);
    try t.expect(std.mem.indexOf(u8, mer, "bar [3, 4]") != null);
    const block = try show.chartBlock(a, ch, r.title);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, block, .{});
    try t.expectEqualStrings("chart", v.object.get("type").?.string);
    try t.expectEqualStrings("bar", v.object.get("kind").?.string);
    try t.expectEqualStrings("tok/s", v.object.get("unit").?.string);
    try t.expectEqual(@as(usize, 2), v.object.get("series").?.array.items.len);
    try t.expectEqual(@as(f64, 2.5), v.object.get("series").?.array.items[0].object.get("values").?.array.items[1].float);
    // mermaid as given is kept whole, trimmed
    const m = switch (try parsed(a, "{\"mode\":\"draw\",\"mermaid\":\"  graph TD\\n A-->B  \\n\"}")) {
        .ok => |x| x,
        .no => return error.TestUnexpectedResult,
    };
    try t.expectEqualStrings("graph TD\n A-->B", m.mermaid);
}

test "show sniff: by content, GIF by its header, SVG never" {
    const a = t.allocator;
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const png = try picture.sample(ar.allocator(), 7, 3);
    const got = show.sniff(png).?;
    try t.expectEqual(show.Raster.png, got.kind);
    try t.expectEqual([2]usize{ 7, 3 }, .{ got.w, got.h });
    const jpg = @embedFile("../../engine/vision/testdata/grad16.jpg");
    try t.expectEqual(show.Raster.jpeg, show.sniff(jpg).?.kind);
    const webp = @embedFile("../../engine/vision/testdata/grad16.webp");
    try t.expectEqual(show.Raster.webp, show.sniff(webp).?.kind);
    // GIF89a, 320x200 little-endian in the header
    const gif = "GIF89a\x40\x01\xc8\x00\xf0\x00\x00rest";
    const g = show.sniff(&gif).?;
    try t.expectEqual(show.Raster.gif, g.kind);
    try t.expectEqual([2]usize{ 320, 200 }, .{ g.w, g.h });
    try t.expect(show.sniff("GIF89a\x00\x00\x00\x00") == null); // no screen size
    try t.expect(show.sniff("<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>") == null);
    try t.expect(show.isSvg("  <?xml version=\"1.0\"?><svg/>"));
    try t.expect(show.isSvg("\xef\xbb\xbf<SVG></SVG>"));
    try t.expect(!show.isSvg(png));
    try t.expect(show.sniff("plain text") == null);
    try t.expect(show.sniff(png[0..12]) == null); // a cut PNG is not a picture
}

test "show names and addresses: escapes for the file server, basenames for labels" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try t.expectEqualStrings("x%20y/z%C3%A4.png", try show.esc(a, "x y/z\xc3\xa4.png"));
    try t.expectEqualStrings("pic.jpg", try show.baseName(a, "https://x.example/a/pic.jpg?w=800#top"));
    try t.expectEqualStrings("b.png", try show.baseName(a, "a/b.png"));
    try t.expectEqualStrings("x.example", try show.baseName(a, "https://x.example"));
    const item: show.Item = .{ .path = "deep/pic one.png" };
    try t.expectEqualStrings("deep/pic one.png", item.source());
    try t.expectEqualStrings("pic one.png", try item.shownName(a));
}

test "show: the description and schema are one sound JSON tool, the same everywhere" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    _ = try std.json.parseFromSliceLeaky(std.json.Value, a, show.schema, .{});
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, show.json, .{});
    try t.expectEqualStrings("show", v.object.get("function").?.object.get("name").?.string);
    try t.expectEqualStrings(show.description, v.object.get("function").?.object.get("description").?.string);
    try t.expect(std.mem.indexOf(u8, show.description, "\"") == null and std.mem.indexOf(u8, show.description, "\\") == null);
    try t.expect(show.description.len <= 260);
}
