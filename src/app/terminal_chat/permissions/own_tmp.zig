//! write_file and edit_file in the sandbox's own /tmp, where the system prompt sends the model with
//! its scripts and trials (coder.zig). It is a folder of this chat's: nothing there is the user's,
//! so nothing is asked, nothing has to be read first, and /undo does not count it.
const std = @import("std");
const Coder = @import("../coding/coder.zig").Coder;
const coder = @import("../coding/coder.zig");
const places = @import("places.zig");
const tool = @import("../../../agent_tools/tool.zig");
const Project = @import("../../../agent_tools/files/project.zig").Project;
const Allocator = std.mem.Allocator;

/// Null: `path` is not in there, or there is no such folder here.
pub fn change(c: *Coder, a: Allocator, name: []const u8, path: []const u8, o: std.json.ObjectMap) !?tool.Result {
    const p = std.mem.trim(u8, path, " \t\r\n");
    const dir = if (c.whole) "/tmp" else c.tmp orelse return null; // (its commands have the system's)
    if (p.len < 6 or !places.within(p, "/tmp") or places.within(c.project.root, "/tmp")) return null;
    const write = std.mem.eql(u8, name, "write_file");
    if (!write and !std.mem.eql(u8, name, "edit_file")) return null;
    try std.Io.Dir.cwd().createDirPath(c.project.io, dir); // the first command makes it, else
    var q = try Project.open(c.project.gpa, c.project.io, dir);
    defer q.deinit();
    q.own_check = false; // (its messages would name the folder as it is out here)
    q.mine = true;
    q.no_hint = true;
    const rel = p[5..];
    const planned = if (write)
        try q.planWrite(a, rel, tool.str(o, "content") orelse return try coder.bad(a, name, "content is missing"))
    else switch (try coder.changes(a, o)) {
        .ok => |l| try q.planEdits(a, rel, l),
        .no => |w| return try coder.bad(a, name, w),
    };
    var r = switch (planned) {
        .plan => |x| try q.commit(a, x),
        .no => |x| x,
    };
    for ([_]*[]const u8{ &r.text, &r.summary }) |s| s.* = try named(a, s.*, rel, "/tmp/");
    return r;
}

/// The model reads the name it gave: `rel`, where it stands as a word for the first time, gets `dir`
/// before it.
pub fn named(a: Allocator, s: []const u8, rel: []const u8, dir: []const u8) ![]const u8 {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, s, from, rel)) |i| : (from = i + 1) {
        const e = i + rel.len;
        if ((i == 0 or s[i - 1] == ' ') and (e == s.len or std.mem.indexOfScalar(u8, " ,:.", s[e]) != null))
            return std.mem.concat(a, u8, &.{ s[0..i], dir, s[i..] });
    }
    return s;
}

test "own_tmp: the file's name, not a letter that is the same" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try std.testing.expectEqualStrings("Changed /tmp/a at line 2.", try named(a, "Changed a at line 2.", "a", "/tmp/"));
    try std.testing.expectEqualStrings("/tmp/t/x.sh: no such file.", try named(a, "t/x.sh: no such file.", "t/x.sh", "/tmp/"));
}
