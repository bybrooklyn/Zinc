//! The Windows console: VT colors, raw input, size, waiting for keys, Ctrl+C.
const std = @import("std");

const H = *anyopaque;
const Record = [20]u8; // INPUT_RECORD
const k = struct {
    extern "kernel32" fn GetStdHandle(n: u32) callconv(.winapi) ?H;
    extern "kernel32" fn GetConsoleMode(h: H, m: *u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetConsoleMode(h: H, m: u32) callconv(.winapi) c_int;
    extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) u32;
    extern "kernel32" fn SetConsoleOutputCP(cp: u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetConsoleCtrlHandler(f: ?*const fn (u32) callconv(.winapi) c_int, add: c_int) callconv(.winapi) c_int;
    extern "kernel32" fn GetConsoleScreenBufferInfo(h: H, i: *[22]u8) callconv(.winapi) c_int;
    extern "kernel32" fn WaitForSingleObject(h: H, ms: u32) callconv(.winapi) u32;
    extern "kernel32" fn PeekConsoleInputW(h: H, r: *Record, n: u32, got: *u32) callconv(.winapi) c_int;
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
    extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
    extern "kernel32" fn ReadConsoleInputW(h: H, r: *Record, n: u32, got: *u32) callconv(.winapi) c_int;
};

/// fd 0, 1, 2 to the console handle.
fn std_handle(fd: c_int) ?H {
    const n: u32 = switch (fd) {
        0 => @bitCast(@as(i32, -10)),
        1 => @bitCast(@as(i32, -11)),
        else => @bitCast(@as(i32, -12)),
    };
    const h = k.GetStdHandle(n) orelse return null;
    return if (@intFromPtr(h) == std.math.maxInt(usize)) null else h;
}

pub fn mode(fd: c_int) ?u32 {
    var m: u32 = 0;
    return if (k.GetConsoleMode(std_handle(fd) orelse return null, &m) != 0) m else null;
}

pub fn setMode(fd: c_int, m: u32) bool {
    return k.SetConsoleMode(std_handle(fd) orelse return false, m) != 0;
}

var code_page: u32 = 0;

/// The code page is the window's, not the program's: old programs that run in it later still
/// write in theirs.
pub fn keepCodePage() void {
    code_page = k.GetConsoleOutputCP();
}

pub fn giveCodePage() void {
    if (code_page != 0) _ = k.SetConsoleOutputCP(code_page);
}

/// Escape sequences on (ENABLE_VIRTUAL_TERMINAL_PROCESSING) and UTF-8 output.
pub fn enableVt(fd: c_int) bool {
    const m = mode(fd) orelse return false;
    _ = k.SetConsoleOutputCP(65001);
    return setMode(fd, m | 0x0004);
}

/// Input as VT bytes: no line editing, echo or Ctrl+C processing, and a word when the window
/// changes its size. Returns the old mode.
pub fn rawIn() ?u32 {
    const m = mode(0) orelse return null;
    const raw = (m & ~@as(u32, 0x0001 | 0x0002 | 0x0004)) | 0x0200 | 0x0008; // -PROCESSED -LINE -ECHO +VT +WINDOW
    return if (setMode(0, raw)) m else null;
}

pub fn width(fd: c_int) usize {
    var i: [22]u8 align(4) = undefined;
    if (k.GetConsoleScreenBufferInfo(std_handle(fd) orelse return 80, &i) == 0) return 80;
    const left = std.mem.readInt(i16, i[10..12], .little);
    const right = std.mem.readInt(i16, i[14..16], .little);
    return if (right > left) @intCast(right - left + 1) else 80;
}

pub fn height(fd: c_int) usize {
    var i: [22]u8 align(4) = undefined;
    if (k.GetConsoleScreenBufferInfo(std_handle(fd) orelse return 24, &i) == 0) return 24;
    const top = std.mem.readInt(i16, i[12..14], .little);
    const bottom = std.mem.readInt(i16, i[16..18], .little);
    return if (bottom > top) @intCast(bottom - top + 1) else 24;
}

/// Wait up to `ms` (-1: forever) for something typed on stdin; other console events are dropped,
/// but a new size of the window ends the wait. A pipe or file counts as ready.
pub fn waitKey(ms: i32) bool {
    const h = std_handle(0) orelse return true;
    if (mode(0) == null) return true;
    const t0 = @as(i64, @intCast(k.GetTickCount64()));
    while (true) {
        const left: i64 = if (ms < 0) -1 else ms - (@as(i64, @intCast(k.GetTickCount64())) - t0);
        if (ms >= 0 and left < 0) return false;
        if (k.WaitForSingleObject(h, if (left < 0) 0xFFFFFFFF else @intCast(left)) != 0) return false;
        var r: Record align(4) = undefined;
        var got: u32 = 0;
        if (k.PeekConsoleInputW(h, &r, 1, &got) == 0 or got == 0) continue;
        if (typed(&r) != null) return true;
        _ = k.ReadConsoleInputW(h, &r, 1, &got);
        if (std.mem.readInt(u16, r[0..2], .little) == 4) { // WINDOW_BUFFER_SIZE_EVENT
            sized.store(true, .release);
            return false;
        }
    }
}

/// The window has another size.
pub var sized: std.atomic.Value(bool) = .init(false);
var half: u16 = 0; // the first of two UTF-16 units that are one letter

/// What was typed by now, as UTF-8; it never waits. Not through the CRT or ReadFile: in their
/// text mode Enter (a CR with nothing behind it) waits for the next key, Ctrl+Z ends the input, and
/// letters come in the console's old code page.
pub fn readKeys(buf: []u8) usize {
    const h = std_handle(0) orelse return 0;
    var n: usize = 0;
    var r: Record align(4) = undefined;
    var got: u32 = 0;
    while (k.PeekConsoleInputW(h, &r, 1, &got) != 0 and got == 1) {
        const t = typed(&r);
        const need = if (t) |x| x.times * @max(x.seq.len, 4) else 0;
        if (n + need > buf.len and n > 0) break;
        _ = k.ReadConsoleInputW(h, &r, 1, &got);
        if (t) |x| n += utf8(x, buf[n..]) else if (std.mem.readInt(u16, r[0..2], .little) == 4) sized.store(true, .release);
    }
    return n;
}

const Typed = struct { unit: u16 = 0, seq: []const u8 = "", times: usize = 1 };

/// What one record of the console types: a UTF-16 unit, or a key that has none. Null: nothing.
fn typed(r: *const Record) ?Typed {
    if (std.mem.readInt(u16, r[0..2], .little) != 1) return null; // KEY_EVENT
    const down = std.mem.readInt(i32, r[4..8], .little) != 0;
    const vk = std.mem.readInt(u16, r[10..12], .little);
    const unit = std.mem.readInt(u16, r[14..16], .little);
    if (!down) return if (vk == 0x12 and unit != 0) .{ .unit = unit } else null; // Alt and a number, as Alt goes up
    const times = @max(1, std.mem.readInt(u16, r[8..10], .little));
    if (unit != 0) return .{ .unit = unit, .times = times };
    // a console that does not write these as VT itself
    const seq = switch (vk) {
        0x21 => "\x1b[5~",
        0x22 => "\x1b[6~",
        0x23 => "\x1b[F",
        0x24 => "\x1b[H",
        0x25 => "\x1b[D",
        0x26 => "\x1b[A",
        0x27 => "\x1b[C",
        0x28 => "\x1b[B",
        0x2E => "\x1b[3~",
        else => return null,
    };
    return .{ .seq = seq, .times = times };
}

fn utf8(t: Typed, out: []u8) usize {
    var b: [4]u8 = undefined;
    const s: []const u8 = if (t.seq.len > 0) t.seq else blk: {
        var c: u21 = t.unit;
        if (std.unicode.utf16IsHighSurrogate(t.unit)) {
            half = t.unit;
            return 0;
        }
        if (std.unicode.utf16IsLowSurrogate(t.unit)) c = if (half == 0) 0xfffd else std.unicode.utf16DecodeSurrogatePair(&.{ half, t.unit }) catch 0xfffd;
        half = 0;
        break :blk b[0 .. std.unicode.utf8Encode(c, &b) catch return 0];
    };
    var n: usize = 0;
    for (0..t.times) |_| {
        if (n + s.len > out.len) break;
        @memcpy(out[n..][0..s.len], s);
        n += s.len;
    }
    return n;
}

test "console keys: letters, pairs, repeats and keys without a letter; no key by itself is nothing" {
    const T = struct {
        fn key(down: bool, times: u16, vk: u16, unit: u16) Record {
            var r: Record = @splat(0);
            std.mem.writeInt(u16, r[0..2], 1, .little);
            std.mem.writeInt(i32, r[4..8], @intFromBool(down), .little);
            std.mem.writeInt(u16, r[8..10], times, .little);
            std.mem.writeInt(u16, r[10..12], vk, .little);
            std.mem.writeInt(u16, r[14..16], unit, .little);
            return r;
        }
    };
    const eq = std.testing.expectEqualStrings;
    var b: [64]u8 = undefined;
    var n: usize = 0;
    for ([_]Record{
        T.key(true, 1, 0x0D, '\r'),  T.key(false, 1, 0x0D, '\r'), T.key(true, 2, 'A', 'a'), T.key(true, 1, 0, 0xE9), T.key(true, 1, 0, 0x4E2D),
        T.key(true, 1, 0, 0xD83D),   T.key(true, 1, 0, 0xDE00),   T.key(true, 1, 'Z', 26),  T.key(true, 1, 'S', 19), T.key(true, 1, 0x26, 0),
        T.key(false, 1, 0x12, 0xFC),
    }) |r| if (typed(&r)) |t| {
        n += utf8(t, b[n..]);
    };
    try eq("\raaé中😀\x1a\x13\x1b[Aü", b[0..n]); // (the \x1a is Ctrl+Z, the \x13 Ctrl+S)
    // Shift, Ctrl, Alt, Caps Lock and the Windows key on their own; and what is no key
    for ([_]u16{ 0x10, 0x11, 0x12, 0x14, 0x5B }) |vk| try std.testing.expect(typed(&T.key(true, 1, vk, 0)) == null);
    var size = T.key(true, 1, 'A', 'a');
    size[0] = 4;
    try std.testing.expect(typed(&size) == null);
    // half a pair is no letter
    try eq("\u{fffd}", b[0..utf8(typed(&T.key(true, 1, 0, 0xDE00)).?, &b)]);
}

/// Ctrl+C, Ctrl+Break, closing the window, logoff, shutdown all call `f`; on the last
/// three Windows ends the process when the handler returns, so it waits `hold_ms` first.
pub fn onCtrl(f: ?*const fn () void, hold_ms: u32) void {
    handler = f;
    hold = hold_ms;
    _ = k.SetConsoleCtrlHandler(route, @intFromBool(f != null));
}

var handler: ?*const fn () void = null;
var hold: u32 = 0;

fn route(ev: u32) callconv(.winapi) c_int {
    const f = handler orelse return 0;
    f();
    if (ev >= 2) k.Sleep(hold);
    return 1;
}
