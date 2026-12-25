//! Which packages `zn pull` takes: release numbers.
const std = @import("std");
const testing = std.testing;
const pt = @import("pull_test.zig");
const mf = @import("manifest.zig");
const zv = @import("verify.zig");
const sign = @import("sign.zig");
const pull = @import("pull.zig");
const diag = @import("../engine/diag.zig");

/// The served package again, with this release number (null: none) and a good signature.
fn serve(e: *pt.Env, release: ?u32) !void {
    const a = e.f.arena.allocator();
    var p = try mf.parse(testing.allocator, e.raw);
    defer p.deinit();
    p.value.release = release;
    var w: std.Io.Writer.Allocating = .init(a);
    try mf.write(&p.value, &w.writer);
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(testing.io, .{ .sub_path = e.f.path("pkg/manifest.json"), .data = w.written() });
    try cwd.writeFile(testing.io, .{ .sub_path = e.f.path("pkg/" ++ sign.sig_name), .data = try sign.sign(a, e.kp, w.written()) });
}

fn installed(e: *pt.Env) !?u32 {
    var p = try zv.open(testing.io, testing.allocator, e.f.path("dl"));
    defer p.deinit();
    return p.manifest().release;
}

test "pull: a signed package with a lower release number does not replace the installed one" {
    var e = try pt.env();
    defer e.f.deinit();
    try pt.setup(&e);
    defer e.srv.stop();
    const gpa = testing.allocator;
    var o = try e.opts("dl");
    // none, then 3, then 3 again: all fine
    for ([_]?u32{ null, 3, 3 }) |n| {
        try serve(&e, n);
        _ = try pull.run(testing.io, gpa, &o);
        try testing.expectEqual(n, try installed(&e));
    }
    // lower, or from before the numbers: refused, and what was there stays
    for ([_]?u32{ 2, null }) |n| {
        try serve(&e, n);
        try testing.expectError(error.OlderPackage, pull.run(testing.io, gpa, &o));
        try testing.expect(std.mem.indexOf(u8, diag.last, "--allow-older") != null);
        try testing.expectEqual(3, try installed(&e));
    }
    // on purpose
    try serve(&e, 2);
    o.allow_older = true;
    _ = try pull.run(testing.io, gpa, &o);
    try testing.expectEqual(2, try installed(&e));
    // a fresh folder has nothing to compare with
    o = try e.opts("dl2");
    _ = try pull.run(testing.io, gpa, &o);
}
