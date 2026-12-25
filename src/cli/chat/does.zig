//! What a subagent does, in a few words for its row (under.zig): "reads src/build.ts", "searches for
//! innerHTML", "runs bun audit". A long shell line is cut to what it is about.
const std = @import("std");
const text = @import("text.zig");
const deeds = @import("deeds.zig");
const Allocator = std.mem.Allocator;

/// The words that steps begin with, as they are said while it is at them.
const said = [_][2][]const u8{
    .{ "Run", "runs" },           .{ "Ran", "runs" },          .{ "Read", "reads" },       .{ "Reading", "reads" },
    .{ "Searching", "searches" }, .{ "Searched", "searches" }, .{ "Checking", "checks" },  .{ "Check", "checks" },
    .{ "Checked", "checks" },     .{ "Waiting", "waits" },     .{ "Asking", "asks" },      .{ "Looking", "looks" },
    .{ "Writing", "writes" },     .{ "Wrote", "writes" },      .{ "Changing", "changes" }, .{ "Changed", "changes" },
    .{ "Created", "creates" },    .{ "Opened", "opens" },      .{ "Called", "calls" },     .{ "Loaded", "loads" },
};

/// A line about a step that begins, or that was made.
pub fn line(a: Allocator, s_: []const u8) ![]const u8 {
    const s = std.mem.trim(u8, s_[0 .. std.mem.indexOfScalar(u8, s_, '\n') orelse s_.len], " .");
    const out = "Run outside the sandbox: ";
    if (std.mem.startsWith(u8, s, out)) return std.mem.concat(a, u8, &.{ "runs ", command(s[out.len..]), " outside the sandbox" });
    if (std.mem.startsWith(u8, s, "Run ")) return std.mem.concat(a, u8, &.{ "runs ", command(s["Run ".len..]) });
    const n = std.mem.indexOfScalar(u8, s, ' ') orelse s.len;
    for (said) |x| if (std.mem.eql(u8, s[0..n], x[0])) return std.mem.concat(a, u8, &.{ x[1], s[n..] });
    const own = try a.dupe(u8, s);
    if (own.len > 1 and !std.ascii.isUpper(own[1])) own[0] = std.ascii.toLower(own[0]);
    return own;
}

/// A step that ended, as Sink.tool has it.
pub fn step(a: Allocator, call: []const u8, sum: []const u8, show: []const u8, ok: bool) ![]const u8 {
    const c = try @import("display.zig").Display.Called.of(a, call);
    const d = try deeds.of(a, c.name, c.arguments, sum, show, ok);
    if (!d.ran or d.name.len == 0) return line(a, if (d.how.len > 0) d.how else d.line);
    return switch (d.kind) {
        .read => if (d.n > 1) std.fmt.allocPrint(a, "reads {d} files", .{d.n}) else std.mem.concat(a, u8, &.{ "reads ", d.name }),
        .listed => std.mem.concat(a, u8, &.{ "lists ", d.name }),
        .searched => std.mem.concat(a, u8, &.{ "searches for ", d.name }),
        .web => std.mem.concat(a, u8, &.{ "searches the web for ", d.name }),
        .opened => std.mem.concat(a, u8, &.{ "opens ", d.name }),
        .ran => blk: {
            const out = " outside the sandbox";
            const outside = std.mem.endsWith(u8, d.name, out);
            break :blk std.mem.concat(a, u8, &.{ "runs ", command(if (outside) d.name[0 .. d.name.len - out.len] else d.name), if (outside) out else "" });
        },
        .started => std.mem.concat(a, u8, &.{ "starts ", command(d.name), " in the background" }),
        .sent, .other => line(a, d.line),
    };
}

/// Of a shell line the command that it is about, up to its first argument that is no flag: of
/// "cd sand; RUSTFLAGS=x cargo test -q 2>&1 | tail" it is "cargo test". A short one stands as it is.
pub fn command(s_: []const u8) []const u8 {
    const s = std.mem.trim(u8, s_, " \t\n");
    if (s.len <= 40 and std.mem.indexOfAny(u8, s, ";|&\n<>") == null) return s;
    var i: usize = 0;
    var skip = false; // a number or a flag of a word that only leads to the command
    while (true) {
        while (i < s.len and std.mem.indexOfScalar(u8, " \t\n;&|(){}!", s[i]) != null) : (i += 1) {}
        const w = word(s[i..]);
        if (w.len == 0) return s; // (nothing but what leads to it)
        const at = i;
        i += w.len;
        if (w[0] == '#') {
            i = std.mem.indexOfScalarPos(u8, s, at, '\n') orelse s.len;
        } else if (among(w, &.{ "cd", "export", "set", "source", "pushd" })) { // to the end of this one
            while (i < s.len and std.mem.indexOfScalar(u8, ";&|\n", s[i]) == null) i += @max(1, word(s[i..]).len);
        } else if (std.mem.eql(u8, w, "for")) {
            i = if (std.mem.indexOfPos(u8, s, i, "do ")) |x| x + 3 else return s;
        } else if (among(w, &.{ "while", "until", "if", "then", "do", "time", "env", "nohup", "exec", "timeout" })) {
            skip = std.mem.eql(u8, w, "timeout");
        } else if (!assigns(w) and !(skip and (w[0] == '-' or std.ascii.isDigit(w[0])))) {
            var end = i;
            while (i < s.len and (s[i] == ' ' or s[i] == '\t')) {
                while (i < s.len and (s[i] == ' ' or s[i] == '\t')) i += 1;
                const x = word(s[i..]);
                if (x.len == 0 or (i + x.len < s.len and s[i + x.len] == '>')) break;
                i += x.len;
                end = i;
                if (x[0] != '-') break;
            }
            return s[at..end];
        }
    }
}

/// Up to a space or a sign of the shell's; what is in quotes is one.
pub fn word(s: []const u8) []const u8 {
    var in: u8 = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '\\' and in != '\'') {
            i += 1;
        } else if (in != 0) {
            if (c == in) in = 0;
        } else if (c == '"' or c == '\'') {
            in = c;
        } else if (std.mem.indexOfScalar(u8, " \t\n;|&()<>", c) != null) break;
    }
    return s[0..@min(i, s.len)];
}

pub fn assigns(w: []const u8) bool {
    const n = std.mem.indexOfScalar(u8, w, '=') orelse return false;
    for (w[0..n]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return n > 0;
}

fn among(w: []const u8, l: []const []const u8) bool {
    for (l) |x| if (std.mem.eql(u8, w, x)) return true;
    return false;
}

test "does: a long shell line is cut to the command it is about" {
    for ([_][2][]const u8{
        .{ "bun audit fix --latest", "bun audit fix --latest" },
        .{ "cat package.json security.json; for i in 1 2 3; do echo \"checking $i\"; done", "cat package.json" },
        .{ "cd sand; RUSTFLAGS=\"-C linker=/usr/bin/clang\" cargo test --all -q 2>&1 | tail -5", "cargo test" },
        .{ "cd \"my dir\" && (make -j4 all)", "make -j4 all" },
        .{ "for i in $(seq 1 60); do echo \"line $i of the server\"; sleep 1; done", "echo \"line $i of the server\"" },
        .{ "timeout 20 python3 -m unittest tests.test_store tests.test_weeks", "python3 -m unittest" },
        .{ "ls 2>&1 | head", "ls" },
        .{ "# what is there\nls -la", "ls -la" },
        .{ "cd somewhere && export A=1", "cd somewhere && export A=1" },
        .{ "grep -rn 'a; b' src && echo \"never closed", "grep -rn 'a; b'" },
        .{ "", "" },
        .{ ";;;", ";;;" },
        .{ "a\\", "a\\" },
        .{ "for x", "for x" },
        .{ "echo one more thing to see, and \\", "echo one more thing to see, and \\" },
        .{ "echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" },
    }) |x| try std.testing.expectEqualStrings(x[1], command(x[0]));
}

test "does: a step in the words of a row" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][2][]const u8{
        .{ "Run cd sand; cargo test\nmore", "runs cargo test" },
        .{ "Run outside the sandbox: git push", "runs git push outside the sandbox" },
        .{ "Searching the web for zig io", "searches the web for zig io" },
        .{ "Reading docs.example", "reads docs.example" },
        .{ "Changed a.zig at line 3", "changes a.zig at line 3" },
        .{ "MCP is slow", "MCP is slow" },
        .{ "Not run", "not run" },
        .{ "", "" },
    }) |x| try std.testing.expectEqualStrings(x[1], try line(a, x[0]));
    const Step = struct { []const u8, []const u8, []const u8, bool, []const u8 };
    for ([_]Step{
        .{ "{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"src/build.ts\\\"}\"}", "Read src/build.ts, 40 lines", "", true, "reads src/build.ts" },
        .{ "{\"name\":\"read_file\",\"arguments\":{\"paths\":[\"a\",\"b\"]}}", "Read a and b", "", true, "reads 2 files" },
        .{ "{\"name\":\"read_file\",\"arguments\":{\"path\":\"tests\"}}", "Read tests, a folder with 4 entries", "", true, "lists tests" },
        .{ "{\"name\":\"search\",\"arguments\":{\"pattern\":\"innerHTML\"}}", "Searched innerHTML: 3 hits in 2 files", "", true, "searches for innerHTML" },
        .{ "{\"name\":\"run_command\",\"arguments\":{\"command\":\"bun audit\"}}", "Ran bun audit", "exit 1", false, "runs bun audit" },
        .{ "{\"name\":\"read_file\",\"arguments\":{\"path\":\"no.py\"}}", "Could not read no.py: there is no such file", "", false, "could not read no.py" },
        .{ "{\"name\":\"write_file\",\"arguments\":{}}", "Created b.zig, 50 lines", "", true, "creates b.zig, 50 lines" },
    }) |x| try std.testing.expectEqualStrings(x[4], try step(a, x[0], x[1], x[2], x[3]));
}
