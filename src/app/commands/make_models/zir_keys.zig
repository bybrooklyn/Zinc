//! `zn zir keys`: write the signed list of keys that may sign packages (model_files/packages/trust.zig).
const std = @import("std");
const zir = @import("../../../model_files/packages/zir.zig");
const diag = @import("../../../engine/hardware/diag.zig");
const ExitCode = @import("../../../config.zig").ExitCode;

const usage =
    \\usage: zn zir keys --key ROOTFILE --serial N [--oldest N] [--out FILE] PUBLICKEY...
    \\  the list of keys that may sign packages, signed by the root key. N counts up with every
    \\  list. --oldest: packages with a lower release number are withdrawn. FILE: zir-keys.
    \\
;

pub fn run(io: std.Io, gpa: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var root: ?[]const u8 = null;
    var file: []const u8 = zir.trust.file_name;
    var l: zir.trust.List = .{ .keys = &.{} };
    var keys: std.ArrayList([32]u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (!std.mem.startsWith(u8, x, "--")) {
            if (x.len != 64) return bad(out);
            _ = std.fmt.hexToBytes(try keys.addOne(a), x) catch return bad(out);
            continue;
        }
        if (i + 1 >= args.len) return @import("../cli_io.zig").badFlag(out, "zir keys", x, usage);
        i += 1;
        const v = args[i];
        if (std.mem.eql(u8, x, "--key")) root = v else if (std.mem.eql(u8, x, "--out")) file = v else if (std.mem.eql(u8, x, "--serial")) {
            l.serial = std.fmt.parseInt(u32, v, 10) catch return bad(out);
        } else if (std.mem.eql(u8, x, "--oldest")) {
            l.oldest = std.fmt.parseInt(u32, v, 10) catch return bad(out);
        } else return @import("../cli_io.zig").badFlag(out, "zir keys", x, usage);
    }
    l.keys = keys.items;
    if (root == null or l.serial == 0 or l.keys.len == 0) return bad(out);
    const cwd = std.Io.Dir.cwd();
    const kt = cwd.readFileAlloc(io, root.?, a, .limited(4096)) catch |e| return fail(out, e);
    defer std.crypto.secureZero(u8, kt);
    const kp = zir.sign.readKey(kt) catch |e| return fail(out, e);
    const pk = kp.public_key.toBytes();
    const text = try zir.trust.write(a, kp, l);
    if (text.len > zir.trust.max_bytes) return bad(out);
    cwd.writeFile(io, .{ .sub_path = file, .data = text }) catch |e| return fail(out, e);
    try out.print("wrote {s}: serial {d}, {d} keys, signed by root key {x}\n", .{ file, l.serial, l.keys.len, pk });
    for (zir.trust.roots) |r| {
        if (std.mem.eql(u8, &r, &pk)) break;
    } else try out.writeAll("note: this zn does not know that root key (`roots` in src/model_files/packages/trust.zig)\n");
    try out.print("publish it at the root of the repository: hf upload REPO {s} {s}\n", .{ file, zir.trust.file_name });
    try out.flush();
    return 0;
}

fn fail(out: *std.Io.Writer, e: anyerror) !u8 {
    try out.print("zn zir keys: {s} {s}\n", .{ @errorName(e), diag.last });
    try out.flush();
    return @backingInt(ExitCode.pack_invalid);
}

fn bad(out: *std.Io.Writer) !u8 {
    try out.writeAll(usage);
    try out.flush();
    return @backingInt(ExitCode.usage);
}
