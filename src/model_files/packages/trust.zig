//! The list of keys that may sign packages (docs/23, "Trust"), signed by a root key that does
//! nothing else. It lies beside the packages and replaces the keys built into zn, so that a
//! key can be added or taken back without a new zn:
//!   zir-keys 1
//!   serial 2         counts up: a list with a lower one never counts after this one
//!   oldest 5         packages with a lower release number are withdrawn (0: none)
//!   key <64 hex>     one line for each key
//!   sig <128 hex>    by a root key, over a context string and the SHA-256 of the lines above
const std = @import("std");
const Ed = std.crypto.sign.Ed25519;
const sign = @import("sign.zig");
const diag = @import("../../engine/hardware/diag.zig");

pub const file_name = "zir-keys";
pub const max_bytes = 4096;
const context = "zinc zir keys v1\x00";

/// Public halves of the root keys. None yet, and as long as there is none no list is looked for.
pub const roots = [_][32]u8{};

pub const List = struct { serial: u32 = 0, oldest: u32 = 0, keys: []const [32]u8 };

/// What this zn was built with. Raise `serial` and `oldest` with every change of
/// `sign.trusted`, to the numbers of the list published with it: a server that still shows an
/// older list, or none, then brings no key back.
pub const built_in: List = .{ .serial = 0, .oldest = 0, .keys = &sign.trusted };

pub fn write(a: std.mem.Allocator, root: Ed.KeyPair, l: List) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    defer w.deinit();
    try w.writer.print("zir-keys 1\nserial {d}\noldest {d}\n", .{ l.serial, l.oldest });
    for (l.keys) |k| try w.writer.print("key {x}\n", .{k});
    const s = try root.sign(&sign.message(context, w.written()), null);
    try w.writer.print("sig {x}\n", .{s.toBytes()});
    return w.toOwnedSlice();
}

/// Check and read a list; its keys live in `a`.
pub fn read(a: std.mem.Allocator, text: []const u8, by: []const [32]u8) error{ BadKeyList, OutOfMemory }!List {
    @setRuntimeSafety(true);
    const at = 1 + (std.mem.lastIndexOf(u8, text, "\nsig ") orelse return bad("it has no signature"));
    var sb: [64]u8 = undefined;
    if (!hex(std.mem.trimEnd(u8, text[at + 4 ..], "\n"), &sb)) return bad("its signature is malformed");
    const msg = sign.message(context, text[0..at]);
    for (by) |k| {
        const pk = Ed.PublicKey.fromBytes(k) catch continue;
        if (Ed.Signature.fromBytes(sb).verify(&msg, pk)) |_| break else |_| {}
    } else return bad("it is not signed by a root key of Zinc");
    var lines = std.mem.tokenizeScalar(u8, text[0..at], '\n');
    if (!std.mem.eql(u8, lines.next() orelse "", "zir-keys 1")) return bad("it is made for a newer zn: update zn");
    var l: List = .{ .keys = &.{} };
    var keys: std.ArrayList([32]u8) = .empty;
    while (lines.next()) |line| {
        const sp = std.mem.indexOfScalar(u8, line, ' ') orelse return bad("a line of it cannot be read");
        const name, const v = .{ line[0..sp], line[sp + 1 ..] };
        if (std.mem.eql(u8, name, "key")) {
            if (!hex(v, try keys.addOne(a))) return bad("a key in it cannot be read");
        } else if (std.mem.eql(u8, name, "serial") or std.mem.eql(u8, name, "oldest")) {
            const n = std.fmt.parseInt(u32, v, 10) catch return bad("a number in it cannot be read");
            if (name[0] == 's') l.serial = n else l.oldest = n;
        } else return bad("it is made for a newer zn: update zn");
    }
    if (l.serial == 0 or keys.items.len == 0) return bad("it names no serial or no key");
    l.keys = keys.items;
    return l;
}

/// The list that counts now: the one with the highest serial of `base` (built in), the one
/// kept in `file`, and `served` (from the source, null: it has none). A newer one is kept.
pub fn newest(io: std.Io, a: std.mem.Allocator, base: List, by: []const [32]u8, file: ?[]const u8, served: ?[]const u8) !List {
    var best = base;
    if (by.len == 0) return best;
    // one that does not read is from before a new root key, or damaged: as if it were not there
    if (file) |f| if (std.Io.Dir.cwd().readFileAlloc(io, f, a, .limited(max_bytes))) |t| {
        if (read(a, t, by)) |l| {
            if (l.serial > best.serial) best = l;
        } else |_| {}
    } else |_| {};
    if (served) |t| {
        const l = try read(a, t, by);
        if (l.serial > best.serial) {
            best = l;
            if (file) |f| {
                const dir = std.fs.path.dirname(f) orelse ".";
                try std.Io.Dir.cwd().createDirPath(io, dir);
                try @import("pull.zig").atomicWrite(io, a, dir, std.fs.path.basename(f), t);
            }
        }
    }
    return best;
}

/// Where the newest list seen is kept (in the data directory; tests: nowhere).
pub fn keptFile(io: std.Io, a: std.mem.Allocator) !?[]const u8 {
    if (@import("builtin").is_test) return null;
    const config = @import("../../config.zig");
    const home = config.homeDir();
    return try std.fmt.allocPrint(a, "{s}/{s}/" ++ file_name, .{ home, config.dataDirName(io, home) });
}

fn hex(s: []const u8, out: []u8) bool {
    if (s.len != 2 * out.len) return false;
    _ = std.fmt.hexToBytes(out, s) catch return false;
    return true;
}

fn bad(comptime why: []const u8) error{BadKeyList} {
    diag.set("the list of keys (" ++ file_name ++ ") is not used: " ++ why, .{});
    return error.BadKeyList;
}
