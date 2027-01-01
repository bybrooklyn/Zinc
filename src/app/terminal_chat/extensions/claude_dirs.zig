//! The .md files of a `.claude/commands` or `.claude/agents` folder, its folders too. No link leads
//! a read out of it, and a project's folder lies in the project's own .claude.
const std = @import("std");
const instructions = @import("instructions.zig");
const beneath = @import("../../../agent_tools/files/beneath.zig");
const Allocator = std.mem.Allocator;

pub const File = struct {
    dir: []const u8, // where it lies, links followed
    name: []const u8, // its file
    raw: []const u8,
};

const most = 200; // files
const deep = 4; // folders in folders

/// `at`: the user's or the project's `.claude`. `repo`: the project's top, null for the user's.
pub fn files(a: Allocator, io: std.Io, at: []const u8, sub: []const u8, repo: ?[]const u8) ![]File {
    var out: std.ArrayList(File) = .empty;
    const claude = instructions.realDir(a, io, at) orelse return out.items;
    if (repo) |r| if (!instructions.beneath(r, claude)) return out.items;
    const base = instructions.realDir(a, io, try std.fs.path.join(a, &.{ claude, sub })) orelse return out.items;
    // the user's own folder may be a link, to their dotfiles say; a project's may not lead out
    if (repo != null and !instructions.beneath(claude, base)) return out.items;
    const top = std.Io.Dir.cwd().openDir(io, base, .{}) catch return out.items;
    defer top.close(io);
    try walk(a, io, top, base, base, 0, &out);
    return out.items;
}

fn walk(a: Allocator, io: std.Io, top: std.Io.Dir, base: []const u8, at: []const u8, depth: usize, out: *std.ArrayList(File)) !void {
    var d = std.Io.Dir.cwd().openDir(io, at, .{ .iterate = true }) catch return;
    defer d.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (it.next(io) catch null) |e| if (e.name[0] != '.' and names.items.len < 1000) try names.append(a, try a.dupe(u8, e.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    for (names.items) |n| {
        if (out.items.len == most) return;
        const path = try std.fs.path.join(a, &.{ at, n });
        const real = std.Io.Dir.cwd().realPathFileAlloc(io, path, a) catch continue;
        if (!instructions.beneath(base, real) or std.mem.eql(u8, base, real)) continue;
        const st = std.Io.Dir.cwd().statFile(io, real, .{}) catch continue;
        if (st.kind == .directory) {
            if (depth < deep) try walk(a, io, top, base, real, depth + 1, out);
        } else if (st.kind == .file and std.mem.endsWith(u8, n, ".md")) {
            const f = beneath.openRead(io, top, real[base.len + 1 ..]) catch continue;
            defer f.close(io);
            var buf: [4096]u8 = undefined;
            var r = f.reader(io, &buf);
            const raw = r.interface.allocRemaining(a, .limited(256 << 10)) catch continue;
            try out.append(a, .{ .dir = std.fs.path.dirname(real).?, .name = std.fs.path.basename(real), .raw = raw });
        }
    }
}
