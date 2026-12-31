//! What a Mac's clipboard holds, a picture first. No terminal can say it, and pbpaste knows only
//! text, so macOS' own osascript is asked. A file copied in the Finder comes as its path.
const std = @import("std");
const picture = @import("../../../agent_tools/files/picture.zig");
const Clip = @import("attach.zig").Clip;
const Allocator = std.mem.Allocator;

/// The answer: "picture " and base64, "text " and the text, or nothing. A picture that is there
/// only as TIFF (Preview, other programs) is made a PNG.
pub const script =
    \\ObjC.import("AppKit");
    \\(function () {
    \\  const p = $.NSPasteboard.generalPasteboard;
    \\  const file = p.stringForType("public.file-url");
    \\  if (!file.isNil()) return "text " + $.NSURL.URLWithString(file).path.js;
    \\  let d = p.dataForType("public.png");
    \\  const t = p.dataForType("public.tiff");
    \\  if (d.isNil() && !t.isNil()) d = $.NSBitmapImageRep.imageRepWithData(t).representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $({}));
    \\  if (!d.isNil()) return "picture " + d.base64EncodedStringWithOptions(0).js;
    \\  const s = p.stringForType("public.utf8-plain-text");
    \\  return s.isNil() ? "" : "text " + s.js;
    \\})();
;

pub fn read(a: Allocator, io: std.Io) Clip {
    const desktop = @import("../../../operating_systems/desktop.zig");
    var b: [desktop.most][]const u8 = undefined;
    const r = std.process.run(a, io, .{
        .argv = desktop.may(&b, &.{ "/usr/bin/osascript", "-l", "JavaScript", "-e", script }) orelse return failed,
        .stdout_limit = .limited(picture.max_file / 3 * 4 + 64),
        .stderr_limit = .limited(1 << 16),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    }) catch return failed;
    return if (r.term.success()) of(a, r.stdout) catch failed else failed;
}

const failed: Clip = .{ .no = "macOS did not hand over the clipboard" };

fn of(a: Allocator, said: []const u8) !Clip {
    const s = if (std.mem.endsWith(u8, said, "\n")) said[0 .. said.len - 1] else said; // (osascript's own)
    if (std.mem.startsWith(u8, s, "picture ")) {
        const dec = std.base64.standard.Decoder;
        const b = try a.alloc(u8, try dec.calcSizeForSlice(s[8..]));
        try dec.decode(b, s[8..]);
        return .{ .picture = b };
    }
    if (std.mem.startsWith(u8, s, "text ") and s.len > 5) return .{ .text = s[5..] };
    return .{ .no = "no picture and no text in the clipboard" };
}

test "a Mac's clipboard: a picture, a text with its line breaks, nothing, and an answer that is none" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try std.testing.expectEqualStrings("\x89PNG", (try of(a, "picture iVBORw==\n")).picture);
    try std.testing.expectEqualStrings("a\n\nb\n", (try of(a, "text a\n\nb\n\n")).text);
    try std.testing.expectEqualStrings("/Users/u/a b.png", (try of(a, "text /Users/u/a b.png\n")).text);
    for ([_][]const u8{ "", "\n", "text \n" }) |s| try std.testing.expect((try of(a, s)) == .no);
    try std.testing.expect(std.meta.isError(of(a, "picture ?\n")));
}
