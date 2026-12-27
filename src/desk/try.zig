//! `zig build desk-try` builds it; rig/virt.sh runs it inside a virtual KWin. Each argument is
//! one call of the tool, its steps split at ';'. It says yes to nothing unless DESK_YES=1.
const std = @import("std");
const zinc = @import("zinc");
const desk = zinc.desk;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const home = init.environ_map.get("HOME") orelse return error.NoHome;
    const run_dir = init.environ_map.get("XDG_RUNTIME_DIR") orelse return error.NoRunDir;
    const l = try zinc.desk_linux.Linux.open(init.gpa, init.io, run_dir, home);
    defer l.close();
    // "!esc": somebody at the computer presses Esc, past the tool
    if (args.len > 1 and std.mem.eql(u8, args[1], "!esc")) {
        try l.input.key(1, true);
        try l.input.key(1, false);
        l.input.pump(200);
        return;
    }
    var d: desk.Desk = .init(init.gpa, l.os(), &.{});
    defer d.deinit();
    var yes: bool = init.environ_map.get("DESK_YES") != null;
    const ask: desk.Asker = .{ .ctx = &yes, .f = asked };
    for (args[1..], 1..) |arg, n| {
        var steps: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, arg, ';');
        while (it.next()) |s| try steps.append(a, s);
        const t0 = zinc.engine.Gpu.now();
        const out = try d.run(a, steps.items, ask);
        std.debug.print("== call {d} ({d} ms): {s}\n{s}", .{ n, (zinc.engine.Gpu.now() - t0) / 1_000_000, arg, out.text });
        if (out.picture) |p| {
            const name = try std.fmt.allocPrint(a, "{s}/shot{d}.png", .{ home, n });
            try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = name, .data = p.bytes });
            std.debug.print("(picture {d}x{d}, {d} KB: {s})\n", .{ p.w, p.h, p.bytes.len / 1024, name });
        }
    }
}

fn asked(ctx: *anyopaque, what: []const u8) anyerror!bool {
    const yes: *bool = @ptrCast(@alignCast(ctx));
    std.debug.print("ASKED: {s} -> {}\n", .{ what, yes.* });
    return yes.*;
}
