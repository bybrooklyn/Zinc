//! Which of the user's own skills have to do with this project. Their list stands at the start of
//! every chat, and most are for other work: Claude Sonnet 5.6 called it long and unrelated on 24
//! December. A skill fits when it names the project's folder, or shares two rarer words with its
//! README and the names in its folder. A language's skill goes by the project's files: README words
//! of five letters or more never gave "zig" or "rust". The others are still there, by name.
const std = @import("std");
const beneath = @import("../../../agent_tools/files/beneath.zig");
const Allocator = std.mem.Allocator;

const readme_max = 6 << 10;
const least = 5; // letters of a word that says something
/// Words that stand in any project and in most skills.
const common = " about above after again agent answer anything apply asked asking before being below build change changes check class claude clean clear code coding command commands complete config content could create created creating current default describe different document documents download edit editing every example examples feature features files first folder found general guide handle helps images include includes including input install instead issue issues itself large latest library lines local machine making manage model models multiple never often other output person please project projects prompt provide question questions quick reading references release request result results review right running script scripts section server session should simple single skill skills small something source specific start started steps style support system tasks tests their there these thing things those through tools update updates usage useful users using version whenever where which while within without working works would write writing written ";

/// A file at the project's root, and what a skill for that project has in its name.
const marks = [_][2][]const u8{
    .{ "build.zig", "zig" },         .{ "Cargo.toml", "rust" }, .{ "tsconfig.json", "typescript" },
    .{ "bun.lock", "bun" },          .{ "bun.lockb", "bun" },   .{ "Package.swift", "swift" },
    .{ "pyproject.toml", "python" }, .{ "go.mod", "go" },
};

pub const Project = struct { folder: []const u8 = "", text: []const u8 = "", langs: []const u8 = "" }; // small letters

pub fn project(a: Allocator, io: std.Io, root: []const u8) !Project {
    var out: std.ArrayList(u8) = .empty;
    var langs: std.ArrayList(u8) = .empty;
    const d = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return .{};
    defer d.close(io);
    for (marks) |m| {
        _ = d.statFile(io, m[0], .{}) catch continue; // by name: the listing below stops at 200
        try langs.print(a, "{s} ", .{m[1]});
    }
    var it = d.iterate();
    var n: usize = 0;
    while (it.next(io) catch null) |e| : (n += 1) {
        if (n == 200) break;
        if (e.name[0] != '.') try out.print(a, "{s}\n", .{e.name});
        if (!std.ascii.startsWithIgnoreCase(e.name, "readme") or e.kind != .file) continue;
        const f = beneath.openRead(io, d, e.name) catch continue; // (a link out of the project is not followed)
        defer f.close(io);
        const buf = try a.alloc(u8, readme_max);
        try out.print(a, "{s}\n", .{buf[0 .. f.readPositionalAll(io, buf, 0) catch 0]});
    }
    return .{ .folder = try std.ascii.allocLowerString(a, std.fs.path.basename(root)), .text = try std.ascii.allocLowerString(a, out.items), .langs = langs.items };
}

pub fn fits(a: Allocator, p: Project, name: []const u8, about: []const u8) !bool {
    const s = try std.fmt.allocPrint(a, "{s} {s}", .{ name, try std.ascii.allocLowerString(a, about) });
    if (p.folder.len >= 4 and word(s, p.folder)) return true;
    var parts = std.mem.tokenizeAny(u8, name, "-_");
    while (parts.next()) |w| if (word(p.langs, w)) return true;
    var seen: [2][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, s, sep);
    while (it.next()) |w| {
        if (w.len < least or in(common, w) or !word(p.text, w)) continue;
        if (n == 1 and std.mem.eql(u8, seen[0], w)) continue;
        seen[n] = w;
        n += 1;
        if (n == 2) return true;
    }
    return false;
}

const sep = " \t\r\n.,;:!?/\\()[]{}<>\"'`*_-=+|#@&~0123456789";

/// `w` stands in `s` as a word of its own.
fn word(s: []const u8, w: []const u8) bool {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, s, at, w)) |i| : (at = i + 1) {
        const e = i + w.len;
        if ((i == 0 or !std.ascii.isAlphanumeric(s[i - 1])) and (e == s.len or !std.ascii.isAlphanumeric(s[e]))) return true;
    }
    return false;
}

fn in(list: []const u8, w: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |x| if (std.mem.eql(u8, x, w)) return true;
    return false;
}

test "skills_fit: the folder's name, or two rarer words of its README" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const p: Project = .{ .folder = "palace", .text = "a mod loader for a puzzle game, written in godot. build it with just. files, tests and a server.\nloader\nexamples\n" };
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "modupdate", "Bring the mod in ~/data/palace up to date.", true },
        .{ "godot", "Decompile a Godot game and find what changed in its puzzle.", true },
        .{ "puzzles", "Solve a puzzle. The puzzle can be large.", false }, // one word twice
        .{ "homework", "Helps with homework across math, history and writing: files, tests and a server.", false },
        .{ "palaces", "Plan a visit to old palaces.", false },
    }) |t| try std.testing.expectEqual(t[2], try fits(a, p, t[0], t[1]));
    try std.testing.expect(!try fits(a, .{}, "x", "anything at all"));
}

test "skills_fit: a language's skill goes by the project's files" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    for ([_][]const u8{ "build.zig", "Cargo.toml", "bun.lock" }) |f| try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "" });
    const p = try project(a, io, try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}));
    try std.testing.expect(try fits(a, p, "zig", "Zig code."));
    try std.testing.expect(try fits(a, p, "rust", "Rust code."));
    try std.testing.expect(try fits(a, p, "typescript-bun", "TypeScript.")); // by "bun"
    try std.testing.expect(!try fits(a, p, "go", "Go code."));
    try std.testing.expect(!try fits(a, p, "swift", "Swift code."));
}
