//! Which packages `zn pull` takes: release numbers, and the signed list of keys.
const std = @import("std");
const testing = std.testing;
const pt = @import("pull_test.zig");
const mf = @import("manifest.zig");
const zv = @import("verify.zig");
const sign = @import("sign.zig");
const pull = @import("pull.zig");
const trust = @import("trust.zig");
const Ed = std.crypto.sign.Ed25519;
const diag = @import("../../engine/hardware/diag.zig");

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

fn made(seed: u8) Ed.KeyPair {
    return Ed.KeyPair.generateDeterministic(@splat(seed)) catch unreachable;
}

test "trust: a list reads back, and only a root key makes one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = made(1);
    const by = [_][32]u8{ made(9).public_key.toBytes(), root.public_key.toBytes() }; // any of the roots will do
    const keys = [_][32]u8{ made(2).public_key.toBytes(), made(3).public_key.toBytes() };
    const t = try trust.write(a, root, .{ .serial = 4, .oldest = 6, .keys = &keys });
    const l = try trust.read(a, t, &by);
    try testing.expectEqual(4, l.serial);
    try testing.expectEqual(6, l.oldest);
    try testing.expectEqualSlices([32]u8, &keys, l.keys);
    try testing.expectError(error.BadKeyList, trust.read(a, t, &keys)); // the keys in it are no roots
    try testing.expectError(error.BadKeyList, trust.read(a, try trust.write(a, made(2), .{ .serial = 4, .keys = &keys }), &by));
    // any changed byte, a line more, a cut, and the signature of a manifest
    for (0..t.len - 1) |i| {
        const x = try a.dupe(u8, t);
        x[i] ^= 1;
        try testing.expectError(error.BadKeyList, trust.read(a, x, &by));
    }
    for ([_][]const u8{ "", "zir-keys 1\n", t[0 .. t.len / 2], try std.mem.concat(a, u8, &.{ "key 00\n", t }), try sign.sign(a, root, t) }) |x|
        try testing.expectError(error.BadKeyList, trust.read(a, x, &by));
    // well signed, and still not one to go by
    try testing.expectError(error.BadKeyList, trust.read(a, try trust.write(a, root, .{ .serial = 0, .keys = &keys }), &by));
    try testing.expectError(error.BadKeyList, trust.read(a, try trust.write(a, root, .{ .serial = 1, .keys = &.{} }), &by));
}

test "pull: a list signed by the root replaces the built-in keys, and stays when the server hides it" {
    var e = try pt.env();
    defer e.f.deinit();
    try pt.setup(&e);
    defer e.srv.stop();
    const io = testing.io;
    const gpa = testing.allocator;
    const a = e.f.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const root = made(1);
    const old = e.kp; // built into this zn
    const new = made(2);
    var o = try e.opts("dl");
    o.roots = &.{root.public_key.toBytes()};
    o.keys_file = e.f.path("home/" ++ trust.file_name);
    const served = e.f.path("pkg/" ++ trust.file_name);
    // no list: the built-in key counts, the new one does not yet
    try serve(&e, 1);
    _ = try pull.run(io, gpa, &o);
    e.kp = new;
    try serve(&e, 2);
    try testing.expectError(error.UntrustedKey, pull.run(io, gpa, &o));
    // the list brings the new key in and takes the old one out
    try cwd.writeFile(io, .{ .sub_path = served, .data = try trust.write(a, root, .{ .serial = 2, .keys = &.{new.public_key.toBytes()} }) });
    _ = try pull.run(io, gpa, &o);
    e.kp = old;
    try serve(&e, 3);
    try testing.expectError(error.UntrustedKey, pull.run(io, gpa, &o));
    // a server that hides the list, or shows an older one, does not bring the old key back
    try cwd.deleteFile(io, served);
    try testing.expectError(error.UntrustedKey, pull.run(io, gpa, &o));
    try cwd.writeFile(io, .{ .sub_path = served, .data = try trust.write(a, root, .{ .serial = 1, .keys = &.{old.public_key.toBytes()} }) });
    try testing.expectError(error.UntrustedKey, pull.run(io, gpa, &o));
    // a list by anyone else stops the pull
    try cwd.writeFile(io, .{ .sub_path = served, .data = try trust.write(a, old, .{ .serial = 9, .keys = &.{old.public_key.toBytes()} }) });
    try testing.expectError(error.BadKeyList, pull.run(io, gpa, &o));
    // withdrawn packages, also into a fresh folder
    e.kp = new;
    try serve(&e, 4);
    try cwd.writeFile(io, .{ .sub_path = served, .data = try trust.write(a, root, .{ .serial = 3, .oldest = 5, .keys = &.{new.public_key.toBytes()} }) });
    o.dest = e.f.path("dl2");
    try testing.expectError(error.Withdrawn, pull.run(io, gpa, &o));
    try serve(&e, 5);
    _ = try pull.run(io, gpa, &o);
    // `zn zir verify` goes by the list the pull kept, the withdrawal included
    const zcli = @import("../../app/commands/make_models/zir.zig");
    const base = trust.built_in;
    const roots = [_][32]u8{root.public_key.toBytes()};
    _ = try zcli.checkSigBy(io, gpa, e.f.path("dl2"), false, base, &roots, o.keys_file);
    try cwd.writeFile(io, .{ .sub_path = o.keys_file.?, .data = try trust.write(a, root, .{ .serial = 4, .oldest = 6, .keys = &.{new.public_key.toBytes()} }) });
    try testing.expectError(error.Withdrawn, zcli.checkSigBy(io, gpa, e.f.path("dl2"), false, base, &roots, o.keys_file));
    // a kept list that does not read is as none; without roots none is asked for
    try cwd.writeFile(io, .{ .sub_path = o.keys_file.?, .data = "junk" });
    _ = try pull.run(io, gpa, &o);
    o.roots = &.{};
    const before = e.srv.requests.load(.acquire);
    try testing.expectError(error.UntrustedKey, pull.run(io, gpa, &o));
    try testing.expectEqual(before + 3, e.srv.requests.load(.acquire)); // variants, manifest, sig
}

test "zir keys: writes a list the root signed" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zcli = @import("../../app/commands/make_models/zir.zig");
    var sink: std.Io.Writer.Allocating = .init(a);
    const root = made(1);
    const key = made(2).public_key.toBytes();
    try tmp.dir.writeFile(io, .{ .sub_path = "root.key", .data = try sign.keyText(a, @splat(1)) });
    const rk = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/root.key", .{tmp.sub_path});
    const file = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/zir-keys", .{tmp.sub_path});
    const pub_hex = try std.fmt.allocPrint(a, "{x}", .{key});
    const g = testing.allocator;
    try testing.expectEqual(0, try zcli.run(io, g, &.{ "keys", "--key", rk, "--serial", "2", "--oldest", "3", "--out", file, pub_hex }, &sink.writer));
    const l = try trust.read(a, try tmp.dir.readFileAlloc(io, "zir-keys", a, .limited(trust.max_bytes)), &.{root.public_key.toBytes()});
    try testing.expectEqual(2, l.serial);
    try testing.expectEqual(3, l.oldest);
    try testing.expectEqualSlices(u8, &key, &l.keys[0]);
    // no serial, no key, or a key that is none
    try testing.expect(try zcli.run(io, g, &.{ "keys", "--key", rk, "--out", file, pub_hex }, &sink.writer) != 0);
    try testing.expect(try zcli.run(io, g, &.{ "keys", "--key", rk, "--serial", "2", "--out", file }, &sink.writer) != 0);
    try testing.expect(try zcli.run(io, g, &.{ "keys", "--key", rk, "--serial", "2", "--out", file, pub_hex[1..] }, &sink.writer) != 0);
}
