//! What you type, in colour: a command or a skill, a file after "@", and `code`. Only what Zinc knows
//! as a command is one, so a mistyped name stays as the text is.
const std = @import("std");
const cmds = @import("../slash_commands/commands.zig");
const space = @import("../extensions/skills.zig").space;

pub const Kind = enum { text, command, file, code };
pub const Span = struct { kind: Kind, end: usize };

/// What begins at `at`, and where it ends.
pub fn next(line: []const u8, at: usize, skills: []const cmds.Named) Span {
    var i = at;
    while (i < line.len) : (i += 1) {
        const x = begins(line, i, skills) orelse continue;
        return if (i > at) .{ .kind = .text, .end = i } else x;
    }
    return .{ .kind = .text, .end = line.len };
}

fn begins(line: []const u8, i: usize, skills: []const cmds.Named) ?Span {
    switch (line[i]) {
        '/', '@' => if (i > 0 and !space(line[i - 1])) return null,
        else => {
            // behind a "`" that has its other one in the same line
            if (i == 0 or line[i - 1] != '`' or line[i] == '`' or line[i] == '\n') return null;
            const from = if (std.mem.lastIndexOfScalar(u8, line[0..i], '\n')) |n| n + 1 else 0;
            if (std.mem.count(u8, line[from..i], "`") % 2 == 0) return null;
            const end = std.mem.indexOfAnyPos(u8, line, i, "`\n") orelse return null;
            return if (line[end] == '`') .{ .kind = .code, .end = end } else null;
        },
    }
    var end = i + 1;
    while (end < line.len and !space(line[end])) end += 1;
    const word = line[i..end];
    if (word.len < 2) return null;
    if (word[0] == '@') return .{ .kind = .file, .end = end };
    for (skills) |k| if (std.mem.eql(u8, k.name, word)) return .{ .kind = .command, .end = end };
    return if (i == 0 and known(word)) .{ .kind = .command, .end = end } else null;
}

fn known(word: []const u8) bool {
    for (cmds.tasks) |t| if (std.mem.eql(u8, t.name, word)) return true;
    const c = cmds.parse(word) orelse return false;
    return c != .unknown;
}

test "typed: commands, skills, files and code; paths, mistyped names and an open ` are text" {
    const skills = [_]cmds.Named{.{ .name = "/tidy", .desc = "a skill" }};
    for ([_][2][]const u8{
        .{ "/help me", "c:/help t: me" },
        .{ "/tidy @src/a.zig now", "c:/tidy t:  f:@src/a.zig t: now" },
        .{ "use /tidy, /tidy and /help", "t:use /tidy,  c:/tidy t: and /help" },
        .{ "run `zig build` and `ls`", "t:run ` k:zig build t:` and ` k:ls t:`" },
        .{ "/home/me/x", "t:/home/me/x" },
        .{ "/hlep", "t:/hlep" },
        .{ "a@b.c @ `open\n`x", "t:a@b.c @ `open\n`x" },
        .{ "", "" },
    }) |c| {
        var b: [200]u8 = undefined;
        var n: usize = 0;
        var at: usize = 0;
        while (at < c[0].len) {
            const s = next(c[0], at, &skills);
            try std.testing.expect(s.end > at);
            n += (try std.fmt.bufPrint(b[n..], "{s}{s}:{s}", .{ if (n > 0) " " else "", ([_][]const u8{ "t", "c", "f", "k" })[@backingInt(s.kind)], c[0][at..s.end] })).len;
            at = s.end;
        }
        try std.testing.expectEqualStrings(c[1], b[0..n]);
    }
}
