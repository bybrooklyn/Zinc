//! What runs worse than it could right now, one plain line each. A fallback nobody is told of looks
//! like a slow computer or a dull model. /health and `zn status` list them, and a reply's timings
//! carry those that touched it, which zinc says once.
const std = @import("std");
const hal = @import("../../../engine/hardware/hal.zig");
const vi = @import("../../../engine/vision/vision_input.zig");

pub const Kind = enum {
    gpu_lost,
    gpu_waits,
    gpu_back,
    picture_no_vram,
    picture_no_room,
    picture_on_cpu,
    kv_4bit,
    experts_on_disk,

    pub fn text(k: Kind) []const u8 {
        return switch (k) {
            .gpu_lost => "The graphics card stopped working for Zinc, so everything runs on the processor now, much slower. To use the card again, restart Zinc's server: zn stop, then zinc.",
            .gpu_waits => "The graphics card stopped working for Zinc, so everything runs on the processor now, much slower. When nothing runs for a moment, Zinc's server starts itself again to use the card.",
            .gpu_back => "The graphics card had stopped working, so Zinc's server started itself again. It uses the card now.",
            .picture_no_vram => "The picture was read with less detail: the graphics card could not take all of it, most often because its memory is full. Close programs that use the card and send the picture again in a new chat.",
            .picture_no_room => "The pictures were read with less detail, so that all of them fit in the context.",
            .picture_on_cpu => "The picture was read on the processor, which is slower: the graphics card could not take it.",
            .kv_4bit => "This chat is long and memory is short, so Zinc now remembers it in 4 bits. That can cost a little accuracy; /compact makes the chat short again.",
            .experts_on_disk => "Not all of the model is kept in memory, so the first words after a pause can come slowly. zn doctor shows what helps.",
        };
    }
};

pub const Set = std.EnumSet(Kind);

/// The pictures of the last request that had some (any connection thread's).
var last: std.atomic.Value(u8) = .init(0);
/// Of the reply this thread serves.
threadlocal var mine: Set = .{};

const pics = [_]Kind{ .picture_no_vram, .picture_no_room, .picture_on_cpu };

/// A request begins on this thread.
pub fn begin() void {
    mine = .{};
}

/// Its pictures were planned (engine/vision/vision_input.zig).
pub fn planned(s: vi.Small) void {
    mine.remove(.picture_on_cpu);
    mine.setPresent(.picture_no_vram, s == .vram);
    mine.setPresent(.picture_no_room, s == .room);
    keep();
}

/// They were encoded on the CPU though there is a GPU.
pub fn onCpu() void {
    mine.insert(.picture_on_cpu);
    keep();
}

fn keep() void {
    var b: u8 = 0;
    for (pics, 0..) |k, i| b |= @as(u8, @intFromBool(mine.contains(k))) << @intCast(i);
    last.store(b, .monotonic);
}

/// The chat the reply belongs to is held in 4 bits though it began in more (lane.zig).
pub fn chat4(yes: bool) void {
    mine.setPresent(.kv_4bit, yes);
}

/// How the experts are held (load.zig's experts_mode), once at the start.
pub fn experts(mode: []const u8) void {
    on_disk.store(std.mem.eql(u8, mode, "mapped"), .monotonic);
}
var on_disk: std.atomic.Value(bool) = .init(false);

/// app/setup/gpu_back.zig: whether this server will start itself again for a lost card; that this start
/// was one, and has the card (back) or not.
pub fn tries(yes: bool) void {
    waits.store(yes, .monotonic);
}
pub fn back() void {
    came_s.store(@max(1, sec()), .monotonic);
}
pub fn stillLost() void {
    without.store(true, .monotonic);
}
pub var waits: std.atomic.Value(bool) = .init(false);
var came_s: std.atomic.Value(i64) = .init(0);
var without: std.atomic.Value(bool) = .init(false);

fn sec() i64 {
    return @intCast(@import("../../../operating_systems/os.zig").monoNs() / std.time.ns_per_s);
}

/// A reply says that the card is back only in the first half hour: who asks later saw nothing go.
fn card(s: *Set, reply: bool) void {
    const lost = hal.isRetired() or without.load(.monotonic);
    const came = came_s.load(.monotonic);
    s.setPresent(.gpu_lost, lost and !waits.load(.monotonic));
    s.setPresent(.gpu_waits, lost and waits.load(.monotonic));
    s.setPresent(.gpu_back, !lost and came > 0 and (!reply or sec() - came < 1800));
}

/// What touched the reply this thread just made.
pub fn ofReply() Set {
    var s = mine;
    card(&s, true);
    s.setPresent(.experts_on_disk, on_disk.load(.monotonic));
    return s;
}

/// What holds for the server now; `kv4`: some chat is held in 4 bits.
pub fn now(kv4: bool) Set {
    var s: Set = .{};
    const b = last.load(.monotonic);
    for (pics, 0..) |k, i| s.setPresent(k, b >> @intCast(i) & 1 != 0);
    card(&s, false);
    s.setPresent(.kv_4bit, kv4);
    s.setPresent(.experts_on_disk, on_disk.load(.monotonic));
    return s;
}

/// The set as JSON: the names (a reply's timings) or the lines (/health).
pub fn Json(comptime as: enum { names, lines }) type {
    return struct {
        set: Set,
        pub fn jsonStringify(x: @This(), w: anytype) !void {
            try w.beginArray();
            var it = x.set.iterator();
            while (it.next()) |k| try w.write(if (as == .names) @tagName(k) else k.text());
            try w.endArray();
        }
    };
}

/// The names in a reply's timings; one this build does not know is skipped.
pub fn read(v: ?std.json.Value) Set {
    var s: Set = .{};
    if (v) |x| if (x == .array) for (x.array.items) |n| if (n == .string) if (std.meta.stringToEnum(Kind, n.string)) |k| s.insert(k);
    return s;
}

const t = std.testing;

test "fallbacks: a picture's lines belong to its reply, and to the server until the next picture" {
    defer last.store(0, .monotonic);
    defer mine = .{};
    begin();
    planned(.vram);
    onCpu();
    try t.expect(ofReply().contains(.picture_no_vram) and ofReply().contains(.picture_on_cpu));
    begin(); // the next request, without a picture
    try t.expect(!ofReply().contains(.picture_no_vram));
    try t.expect(now(false).contains(.picture_no_vram));
    planned(.no);
    try t.expect(!now(false).contains(.picture_no_vram) and !now(false).contains(.picture_on_cpu));
}

test "fallbacks: a lost GPU, the experts on the disk and a chat in 4 bits are said, in plain words" {
    defer hal.resetForTest();
    defer experts("");
    defer mine = .{};
    begin();
    try t.expect(ofReply().eql(.{}) and now(false).eql(.{}));
    hal.noteRetired(error.GpuSyncFailed);
    experts("mapped");
    chat4(true);
    const want: Set = .initMany(&.{ .gpu_lost, .experts_on_disk, .kv_4bit });
    try t.expect(ofReply().eql(want) and now(true).eql(want) and !now(false).contains(.kv_4bit));
    // over the wire and back
    const j = try std.json.Stringify.valueAlloc(t.allocator, .{ .fallbacks = Json(.names){ .set = want } }, .{});
    defer t.allocator.free(j);
    try t.expectEqualStrings("{\"fallbacks\":[\"gpu_lost\",\"kv_4bit\",\"experts_on_disk\"]}", j);
    const v = try std.json.parseFromSlice(std.json.Value, t.allocator, "[\"kv_4bit\",\"from a later build\",3,\"gpu_lost\",\"experts_on_disk\"]", .{});
    defer v.deinit();
    try t.expect(read(v.value).eql(want) and read(null).eql(.{}));
    // the server means to start itself again; it did, and has the card, or has it not
    defer {
        tries(false);
        came_s.store(0, .monotonic);
        without.store(false, .monotonic);
    }
    tries(true);
    try t.expect(ofReply().contains(.gpu_waits) and !ofReply().contains(.gpu_lost));
    hal.resetForTest();
    tries(false);
    back();
    try t.expect(ofReply().contains(.gpu_back) and now(false).contains(.gpu_back) and !now(false).contains(.gpu_lost));
    came_s.store(sec() - 1801, .monotonic);
    if (sec() > 1801) try t.expect(!ofReply().contains(.gpu_back) and now(false).contains(.gpu_back));
    stillLost();
    try t.expect(ofReply().contains(.gpu_lost) and !now(false).contains(.gpu_back));
    for (std.enums.values(Kind)) |k| for ([_][]const u8{ "\u{2014}", "\u{2013}", "GPU", "VRAM", "KV" }) |bad| try t.expect(std.mem.indexOf(u8, k.text(), bad) == null);
}
