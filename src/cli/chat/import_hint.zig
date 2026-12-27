//! `python3 /tmp/x.py` does not look for the project's modules: Python searches the script's
//! folder. One line under that error says so, when the module is there.
const std = @import("std");
const Allocator = std.mem.Allocator;

const err = "ModuleNotFoundError: No module named '";

/// `out` with the line under the first such error whose module is in `root`; else `out`.
pub fn add(a: Allocator, io: std.Io, root: []const u8, cmd: []const u8, out: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, cmd, "PYTHONPATH") != null) return out;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, out, from, err)) |i| : (from = i + 1) {
        const rest = out[i + err.len ..];
        const name = rest[0 .. std.mem.indexOfScalar(u8, rest, '\'') orelse continue];
        if (name.len == 0) continue;
        for (name) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_') break;
        } else {
            var is: []const u8 = try std.mem.concat(a, u8, &.{ name, ".py" });
            if (!try there(a, io, root, is)) {
                is = try std.mem.concat(a, u8, &.{ name, "/__init__.py" });
                if (!try there(a, io, root, is)) continue;
            }
            const end = if (std.mem.indexOfScalarPos(u8, out, i, '\n')) |e| e + 1 else out.len;
            const note = try std.fmt.allocPrint(a, "[{s} is in the project folder, where Python does not look for this script: from that folder, run it with PYTHONPATH=. before python3.]\n", .{is});
            return std.mem.concat(a, u8, &.{ out[0..end], if (out[end - 1] != '\n') "\n" else "", note, out[end..] });
        }
    }
    return out;
}

fn there(a: Allocator, io: std.Io, root: []const u8, rel: []const u8) !bool {
    std.Io.Dir.cwd().access(io, try std.fs.path.join(a, &.{ root, rel }), .{}) catch return false;
    return true;
}

test "import_hint: a script in /tmp that cannot import the project's module is told how" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "shapes.py", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const said = "Traceback (most recent call last):\n  File \"/tmp/check.py\", line 3, in <module>\nModuleNotFoundError: No module named 'shapes'\n";
    const got = try add(a, io, root, "python3 /tmp/check.py", said);
    try std.testing.expectEqualStrings(said ++ "[shapes.py is in the project folder, where Python does not look for this script: from that folder, run it with PYTHONPATH=. before python3.]\n", got);
    for ([_][]const u8{ "ModuleNotFoundError: No module named 'numpy'\n", "ModuleNotFoundError: No module named 'shapes.round'\n", "fine\n" }) |s|
        try std.testing.expectEqualStrings(s, try add(a, io, root, "python3 /tmp/check.py", s));
    try std.testing.expectEqualStrings(said, try add(a, io, root, "PYTHONPATH=lib python3 /tmp/check.py", said));
}
