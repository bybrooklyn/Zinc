//! The clipboard of Windows, by its own calls: text to it, and from it a file, a picture or text.
//! The old console knows no OSC 52, no terminal can say what else is in there, and PowerShell
//! takes a second to start. The calls are looked up when needed: a server never loads user32.
const std = @import("std");
const builtin = @import("builtin");
const picture = @import("../../../agent_tools/files/picture.zig");
const image = @import("../../../engine/vision/image.zig");
const Clip = @import("attach.zig").Clip;
const Allocator = std.mem.Allocator;
const win = builtin.os.tag == .windows;
const H = *anyopaque;

const none: Clip = .{ .no = "no picture and no text in the clipboard" };
const busy: Clip = .{ .no = "Windows did not hand over the clipboard" };

const Format = struct {
    const dib = 8;
    const text = 13; // UTF-16
    const files = 15;
};

const k = struct {
    extern "kernel32" fn LoadLibraryExW(name: [*:0]const u16, file: ?H, flags: u32) callconv(.winapi) ?H;
    extern "kernel32" fn GetProcAddress(m: H, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    extern "kernel32" fn GlobalAlloc(flags: u32, n: usize) callconv(.winapi) ?H;
    extern "kernel32" fn GlobalFree(h: H) callconv(.winapi) ?H;
    extern "kernel32" fn GlobalLock(h: H) callconv(.winapi) ?[*]u8;
    extern "kernel32" fn GlobalUnlock(h: H) callconv(.winapi) c_int;
    extern "kernel32" fn GlobalSize(h: H) callconv(.winapi) usize;
    extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
};

const Calls = struct {
    OpenClipboard: *const fn (?H) callconv(.winapi) c_int,
    CloseClipboard: *const fn () callconv(.winapi) c_int,
    EmptyClipboard: *const fn () callconv(.winapi) c_int,
    SetClipboardData: *const fn (u32, H) callconv(.winapi) ?H,
    GetClipboardData: *const fn (u32) callconv(.winapi) ?H,
    RegisterClipboardFormatW: *const fn ([*:0]const u16) callconv(.winapi) u32,

    fn get() ?Calls {
        const m = k.LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("user32.dll"), null, 0x800) orelse return null; // from System32 only
        var c: Calls = undefined;
        inline for (@typeInfo(Calls).@"struct".field_names) |n| @field(c, n) = @ptrCast(k.GetProcAddress(m, n) orelse return null);
        return c;
    }

    /// Another program can have it open for a moment.
    fn open(c: Calls) bool {
        for (0..20) |_| {
            if (c.OpenClipboard(null) != 0) return true;
            k.Sleep(10);
        }
        return false;
    }

    /// What is there in a format, copied.
    fn data(c: Calls, a: Allocator, format: u32) !?[]const u8 {
        const h = c.GetClipboardData(format) orelse return null;
        const n = k.GlobalSize(h);
        if (n == 0 or n > 4 * picture.max_file) return null;
        const p = k.GlobalLock(h) orelse return null;
        defer _ = k.GlobalUnlock(h);
        return try a.dupe(u8, p[0..n]);
    }
};

/// `s` to the clipboard. False: it did not get there.
pub fn put(a: Allocator, s: []const u8) bool {
    if (comptime !win or builtin.is_test) return false; // (a test leaves the user's alone)
    const w = wide(a, s) catch return false;
    defer a.free(w);
    const c = Calls.get() orelse return false;
    if (!c.open()) return false;
    defer _ = c.CloseClipboard();
    const bytes = std.mem.sliceAsBytes(w);
    const h = k.GlobalAlloc(2, bytes.len) orelse return false; // GMEM_MOVEABLE
    const p = k.GlobalLock(h) orelse return false;
    @memcpy(p[0..bytes.len], bytes);
    _ = k.GlobalUnlock(h);
    _ = c.EmptyClipboard();
    if (c.SetClipboardData(Format.text, h) != null) return true; // it is the system's now
    _ = k.GlobalFree(h);
    return false;
}

/// A file copied in the Explorer comes as its path.
pub fn read(a: Allocator) Clip {
    if (comptime !win or builtin.is_test) return none;
    const c = Calls.get() orelse return busy;
    if (!c.open()) return busy;
    defer _ = c.CloseClipboard();
    return from(a, c) catch busy;
}

fn from(a: Allocator, c: Calls) !Clip {
    if (try c.data(a, Format.files)) |b| if (try firstFile(a, b)) |p| return .{ .text = p };
    if (try c.data(a, c.RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("PNG")))) |b| if (picture.kindOf(b) == .png) return .{ .picture = b };
    if (try c.data(a, Format.dib)) |b| if (try fromDib(a, b)) |x| return .{ .picture = x };
    if (try c.data(a, Format.text)) |b| {
        const t = try narrow(a, b);
        if (t.len > 0) return .{ .text = t };
    }
    return none;
}

/// UTF-16 with its end, and lines that end as Windows' programs want them.
fn wide(a: Allocator, s: []const u8) ![:0]u16 {
    var t: std.ArrayList(u8) = .empty;
    defer t.deinit(a);
    for (s, 0..) |ch, i| {
        if (ch == '\n' and (i == 0 or s[i - 1] != '\r')) try t.append(a, '\r');
        try t.append(a, ch);
    }
    return std.unicode.wtf8ToWtf16LeAllocZ(a, t.items);
}

/// Text up to its end, with plain line ends.
fn narrow(a: Allocator, b: []const u8) ![]const u8 {
    var u: std.ArrayList(u16) = .empty;
    defer u.deinit(a);
    var i: usize = 0;
    while (i + 2 <= b.len) : (i += 2) {
        const x = std.mem.readInt(u16, b[i..][0..2], .little);
        if (x == 0) break;
        try u.append(a, x);
    }
    const t = try std.unicode.wtf16LeToWtf8Alloc(a, u.items);
    defer a.free(t);
    return std.mem.replaceOwned(u8, a, t, "\r\n", "\n");
}

/// DROPFILES: where the names begin, a point, a flag, whether they are UTF-16; then each name with
/// its end.
fn firstFile(a: Allocator, b: []const u8) !?[]const u8 {
    if (b.len < 20 or std.mem.readInt(u32, b[16..20], .little) == 0) return null;
    const at = std.mem.readInt(u32, b[0..4], .little);
    if (at >= b.len) return null;
    const p = try narrow(a, b[at..]);
    return if (p.len > 0) p else null;
}

/// A picture as GDI has it (BITMAPINFO and rows of blue, green, red from the bottom up) as a PNG;
/// null: one of a kind that no program of today makes.
fn fromDib(a: Allocator, b: []const u8) !?[]const u8 {
    if (b.len < 40) return null;
    const head = std.mem.readInt(u32, b[0..4], .little);
    const w_ = std.mem.readInt(i32, b[4..8], .little);
    const h_ = std.mem.readInt(i32, b[8..12], .little);
    const bits = std.mem.readInt(u16, b[14..16], .little);
    const packing = std.mem.readInt(u32, b[16..20], .little);
    if (head < 40 or w_ <= 0 or h_ == 0 or h_ == std.math.minInt(i32) or (bits != 24 and bits != 32)) return null;
    if (packing != 0 and packing != 3) return null;
    const w: usize = @intCast(w_);
    const h: usize = @intCast(@abs(h_));
    if (w > image.max_dim or h > image.max_dim or w * h > image.max_area) return null;
    var at: usize = head;
    if (packing == 3) { // three masks, in the larger heads or behind the small one
        if (bits != 32 or b.len < 52) return null;
        const masks = [_]u32{ 0xff0000, 0xff00, 0xff };
        for (masks, 0..) |m, i| if (std.mem.readInt(u32, b[40 + 4 * i ..][0..4], .little) != m) return null;
        if (head == 40) at += 12;
    }
    const px: usize = bits / 8;
    const row = std.mem.alignForward(usize, w * px, 4);
    if (b.len < at or b.len - at < row * h) return null;
    const planes = try a.alloc(u8, 3 * w * h);
    defer a.free(planes);
    for (0..h) |y| {
        const r = b[at + row * (if (h_ > 0) h - 1 - y else y) ..][0..row];
        for (0..w) |x| for (0..3) |ch| {
            planes[ch * w * h + y * w + x] = r[x * px + 2 - ch];
        };
    }
    return try picture.png(a, planes, w, h);
}

const testing = std.testing;

fn dib(a: Allocator, head: u32, w: i32, h: i32, bits: u16, packing: u32, pixels: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    const L = std.mem.nativeToLittle;
    try o.appendSlice(a, std.mem.asBytes(&L(u32, head)));
    try o.appendSlice(a, std.mem.asBytes(&L(i32, w)));
    try o.appendSlice(a, std.mem.asBytes(&L(i32, h)));
    try o.appendSlice(a, &.{ 1, 0 });
    try o.appendSlice(a, std.mem.asBytes(&L(u16, bits)));
    try o.appendSlice(a, std.mem.asBytes(&L(u32, packing)));
    try o.appendNTimes(a, 0, 20);
    if (packing == 3) for ([_]u32{ 0xff0000, 0xff00, 0xff }) |m| try o.appendSlice(a, std.mem.asBytes(&L(u32, m)));
    if (o.items.len < head) try o.appendNTimes(a, 0, head - o.items.len);
    try o.appendSlice(a, pixels);
    return o.items;
}

test "clipboard of Windows: a picture as GDI has it becomes a PNG" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    // red green / blue white, bottom row first; three bytes a pixel and two to fill the row
    const three = [_]u8{ 255, 0, 0, 255, 255, 255, 9, 9, 0, 0, 255, 0, 255, 0, 9, 9 };
    const four = [_]u8{ 255, 0, 0, 0, 255, 255, 255, 0, 0, 0, 255, 0, 0, 255, 0, 0 };
    const down = four[8..].* ++ four[0..8].*;
    for ([_][]const u8{
        try dib(a, 40, 2, 2, 24, 0, &three), try dib(a, 40, 2, 2, 32, 0, &four),  try dib(a, 40, 2, 2, 32, 3, &four),
        try dib(a, 124, 2, 2, 32, 3, &four), try dib(a, 40, 2, -2, 32, 0, &down),
    }) |d| {
        const got = try image.decode((try fromDib(a, d)).?);
        defer got.deinit();
        try testing.expect(got.w == 2 and got.h == 2);
        try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255 }, got.pixels);
    }
    const good = try dib(a, 40, 2, 2, 32, 0, &four);
    for (0..good.len) |n| try testing.expect(try fromDib(a, good[0..n]) == null); // cut anywhere
    for ([_][]const u8{ try dib(a, 40, 1 << 30, 1 << 30, 32, 0, &four), try dib(a, 40, 2, 2, 8, 0, &four), try dib(a, 40, 2, 2, 24, 1, &four), try dib(a, 40, -2, 2, 32, 0, &four), try dib(a, 12, 2, 2, 32, 0, &four) }) |d| try testing.expect(try fromDib(a, d) == null);
}

test "clipboard of Windows: line ends there and back, and the first of the files" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const w = try wide(a, "a\nö\r\n😀");
    try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("a\r\nö\r\n😀"), w);
    try testing.expectEqualStrings("a\nö\n😀", try narrow(a, std.mem.sliceAsBytes(w[0 .. w.len + 1])));
    const names = std.unicode.utf8ToUtf16LeStringLiteral("C:\\a b\\ü.png\x00C:\\two\x00");
    const drop = try std.mem.concat(a, u8, &.{ &[_]u8{ 20, 0, 0, 0 } ++ @as([12]u8, @splat(0)) ++ [_]u8{ 1, 0, 0, 0 }, std.mem.sliceAsBytes(names[0 .. names.len + 1]) });
    try testing.expectEqualStrings("C:\\a b\\ü.png", (try firstFile(a, drop)).?);
    for ([_][]const u8{ "", drop[0..19], &(@as([20]u8, @splat(0))) }) |b| try testing.expect(try firstFile(a, b) == null);
}
