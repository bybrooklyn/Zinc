//! The loop and its safety rules on a made-up screen.
const std = @import("std");
const desk = @import("desk.zig");
const keys = @import("keys.zig");
const image = @import("../engine/image.zig");
const Allocator = std.mem.Allocator;

const Fake = struct {
    windows: [1]desk.Window = .{.{ .pid = 50, .app = "org.kde.kwrite", .title = "notes - KWrite", .active = true, .w = 640, .h = 480, .fw = 640, .fh = 480 }},
    list: []const desk.Element = &.{.{ .role = "button", .name = "Delete", .x = 10, .y = 10, .w = 50, .h = 20 }},
    cursor: [2]f64 = .{ 5, 5 },
    buttons: usize = 0,
    typed: std.ArrayList(u32) = .empty,
    pixel: u8 = 0,
    asked: usize = 0,
    yes: bool = false,

    fn os(f: *Fake) desk.Os {
        return .{ .ctx = f, .vt = &.{ .capture = capture, .view = view, .elements = elements, .move = move, .button = button, .scroll = scroll, .key = key, .stroke = stroke, .esc = esc, .pause = pause, .activate = activate } };
    }
    fn of(p: *anyopaque) *Fake {
        return @ptrCast(@alignCast(p));
    }
    fn capture(p: *anyopaque, a: Allocator) anyerror!desk.Shot {
        const rgb = try a.alloc(u8, 640 * 480 * 3);
        @memset(rgb, of(p).pixel);
        return .{ .rgb = rgb, .w = 640, .h = 480 };
    }
    fn view(p: *anyopaque, _: Allocator, _: *bool) anyerror!desk.View {
        return .{ .cursor = of(p).cursor, .size = .{ 640, 480 }, .windows = &of(p).windows };
    }
    fn elements(p: *anyopaque, a: Allocator, _: desk.Window) anyerror![]desk.Element {
        return a.dupe(desk.Element, of(p).list);
    }
    fn move(p: *anyopaque, x: f64, y: f64) anyerror!void {
        of(p).cursor = .{ x, y };
    }
    fn button(p: *anyopaque, _: u32, down: bool) anyerror!void {
        of(p).buttons += @intFromBool(down);
    }
    fn scroll(_: *anyopaque, _: i32, _: i32) anyerror!void {}
    fn key(p: *anyopaque, code: u32, down: bool) anyerror!void {
        if (down) try of(p).typed.append(std.testing.allocator, code);
    }
    fn stroke(_: *anyopaque, c: u21) anyerror!?keys.Stroke {
        return .{ .code = c };
    }
    fn esc(_: *anyopaque, _: bool) void {}
    fn pause(_: *anyopaque, _: u32) void {}

    fn activate(_: *anyopaque, _: []const u8) anyerror!void {}

    fn ask(p: *anyopaque, _: []const u8) anyerror!bool {
        of(p).asked += 1;
        return of(p).yes;
    }
};

test "desk: asks, refuses, stops when the mouse moves, and sends no picture twice" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fake = .{};
    defer f.typed.deinit(std.testing.allocator);
    var d: desk.Desk = .init(std.testing.allocator, f.os(), &.{ 1, 2 });
    defer d.deinit();
    const ask: desk.Asker = .{ .ctx = &f, .f = Fake.ask };

    const one = try d.run(a, &.{"look"}, ask);
    const pic = one.picture.?;
    try std.testing.expectEqual([2]usize{ 480, 640 }, try image.size(pic.bytes));
    try std.testing.expect(std.mem.indexOf(u8, one.text, "e1 button \"Delete\"") != null);
    const two = try d.run(a, &.{"look"}, ask);
    try std.testing.expect(two.picture == null and std.mem.indexOf(u8, two.text, "not changed") != null);

    // "Delete" is asked first, and a no leaves it
    const no = try d.run(a, &.{ "click e1", "type x" }, ask);
    try std.testing.expect(!no.ok and f.asked == 1 and f.buttons == 0 and f.typed.items.len == 0);
    f.yes = true;
    try std.testing.expect((try d.run(a, &.{"click e1"}, ask)).ok);
    try std.testing.expectEqual(1, f.buttons);

    // a space would press the focused button: nothing is typed there
    f.list = &.{.{ .role = "button", .name = "Delete", .focused = true }};
    try std.testing.expect(!(try d.run(a, &.{"type a b"}, ask)).ok and f.typed.items.len == 0);
    f.list = &.{.{ .role = "button", .name = "Delete" }};

    // a slip in the last step: none is done
    try std.testing.expect(!(try d.run(a, &.{ "type ab", "clik e1" }, ask)).ok);
    try std.testing.expectEqual(0, f.typed.items.len);
    try std.testing.expect((try d.run(a, &.{"type ab"}, ask)).ok);
    try std.testing.expectEqual(2, f.typed.items.len);

    // Zinc's own window and a password field
    f.windows[0].pid = 2;
    try std.testing.expect(!(try d.run(a, &.{"key enter"}, ask)).ok);
    f.windows[0].pid = 50;
    f.list = &.{.{ .role = "password", .password = true }};
    try std.testing.expect(!(try d.run(a, &.{"type secret"}, ask)).ok);
    try std.testing.expectEqual(2, f.typed.items.len);

    // the user takes the mouse
    f.cursor = .{ 300, 300 };
    const gone = try d.run(a, &.{"type x"}, ask);
    try std.testing.expect(gone.stop and f.typed.items.len == 2);
    try std.testing.expect((try d.run(a, &.{"look"}, ask)).stop);
    d.again();
    try std.testing.expect(!(try d.run(a, &.{"look"}, ask)).stop);
}
