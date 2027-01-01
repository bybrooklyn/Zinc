//! What a subagent does, in a few words for its row (under.zig): "reads src/build.ts", "searches for
//! innerHTML", "runs bun audit". A long shell line is cut to what it is about.
const std = @import("std");
const text = @import("../screen/text.zig");
const deeds = @import("../screen/deeds.zig");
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
    if (std.mem.startsWith(u8, s, "Run ")) return std.mem.concat(a, u8, &.{ "runs ", command(s["Run ".len..]) });
    const n = std.mem.indexOfScalar(u8, s, ' ') orelse s.len;
    for (said) |x| if (std.mem.eql(u8, s[0..n], x[0])) return std.mem.concat(a, u8, &.{ x[1], s[n..] });
    const own = try a.dupe(u8, s);
    if (own.len > 1 and !std.ascii.isUpper(own[1])) own[0] = std.ascii.toLower(own[0]);
    return own;
}

/// A step that ended, as Sink.tool has it.
pub fn step(a: Allocator, call: []const u8, sum: []const u8, show: []const u8, ok: bool) ![]const u8 {
    const c = try @import("../screen/display.zig").Display.Called.of(a, call);
    const d = try deeds.of(a, c.name, c.arguments, sum, show, ok);
    if (!d.ran or d.name.len == 0) return line(a, if (d.how.len > 0) d.how else d.line);
    return switch (d.kind) {
        .read => if (d.n > 1) std.fmt.allocPrint(a, "reads {d} files", .{d.n}) else std.mem.concat(a, u8, &.{ "reads ", d.name }),
        .listed => std.mem.concat(a, u8, &.{ "lists ", d.name }),
        .searched => std.mem.concat(a, u8, &.{ "searches for ", d.name }),
        .web => std.mem.concat(a, u8, &.{ "searches the web for ", d.name }),
        .opened => std.mem.concat(a, u8, &.{ "opens ", d.name }),
        .ran => std.mem.concat(a, u8, &.{ "runs ", command(d.name) }),
        .started => std.mem.concat(a, u8, &.{ "starts ", try name(a, d.name), " in the background" }),
        else => line(a, d.line),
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

/// A job's short name: the purpose in a leading comment or echo heading, else the command it
/// is about, never a `sleep` it only waits through. One line, at most 48.
pub fn name(a: Allocator, s_: []const u8) ![]const u8 {
    const s = std.mem.trim(u8, s_, " \t\r\n");
    if (purpose(s)) |p| return cap(p);
    var echoed: []const u8 = "";
    var slept: []const u8 = "";
    var saw_sleep = false;
    var rest = s;
    while (rest.len > 0) {
        var end: usize = 0;
        var q: u8 = 0;
        while (end < rest.len) {
            const c = rest[end];
            if (c == '\\' and q != '\'') end += 1 else if (q != 0) {
                if (c == q) q = 0;
            } else if (c == '"' or c == '\'') q = c else if (std.mem.indexOfScalar(u8, ";&|\n", c) != null) break;
            end += 1;
        }
        var got = command(std.mem.trim(u8, rest[0..end], " \t"));
        var prog = std.fs.path.basename(word(got));
        if (among(prog, &.{ "while", "until", "if" })) { // the condition is what a polling loop is about
            got = command(std.mem.trimStart(u8, got[word(got).len..], " \t!"));
            prog = std.fs.path.basename(word(got));
        }
        if (std.mem.eql(u8, prog, "sleep")) {
            saw_sleep = true;
            if (slept.len == 0 and got.len > prog.len) slept = word(std.mem.trimStart(u8, got[word(got).len..], " \t"));
        } else if (std.mem.eql(u8, prog, "echo")) {
            if (echoed.len == 0) echoed = unquote(std.mem.trimStart(u8, got[word(got).len..], " \t"));
        } else if (got.len > 0 and !among(prog, &.{ "wait", "true", ":", "cd", "export", "set", "source", "pushd", "for", "do", "then", "else", "elif", "fi", "done", "esac" })) {
            return cap(got);
        }
        rest = std.mem.trimStart(u8, rest[@min(end + 1, rest.len)..], " \t;&|\n");
    }
    if (echoed.len > 0 and std.mem.indexOfScalar(u8, echoed, '$') == null) return cap(echoed);
    if (saw_sleep) {
        if (slept.len == 0) return "Waiting";
        if (std.mem.trim(u8, slept, "0123456789").len == 0) return std.fmt.allocPrint(a, "Waiting {s} s", .{slept});
        return std.fmt.allocPrint(a, "Waiting {s}", .{slept});
    }
    return cap(command(s));
}

fn purpose(s: []const u8) ?[]const u8 {
    var rest = s;
    while (std.mem.startsWith(u8, rest, "#")) { // a comment that says what the script is for
        const eol = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        const words = std.mem.trim(u8, rest[1..eol], " \t-=#");
        const after = std.mem.trim(u8, rest[@min(eol + 1, rest.len)..], " \t\r\n");
        if (words.len > 2 and words[0] != '/' and after.len > 0) return words;
        if (eol >= rest.len) break;
        rest = std.mem.trimStart(u8, rest[eol + 1 ..], " \t\r\n");
    }
    if (!std.mem.startsWith(u8, s, "echo ") and !std.mem.startsWith(u8, s, "echo\t")) return null;
    const eol = std.mem.indexOfAny(u8, s, ";\n") orelse return null;
    const seg = s[0..eol];
    if (std.mem.indexOfAny(u8, seg, "<>&|") != null) return null;
    const arg = std.mem.trim(u8, seg[5..], " \t");
    if (arg.len < 2 or arg[arg.len - 1] != arg[0] or (arg[0] != '"' and arg[0] != '\'')) return null;
    const words = std.mem.trim(u8, arg[1 .. arg.len - 1], " \t-=#");
    if (words.len == 0 or std.mem.indexOfScalar(u8, words, '$') != null) return null;
    return if (std.mem.trim(u8, s[@min(eol + 1, s.len)..], " \t\r\n;&|").len > 0) words else null;
}

fn unquote(t: []const u8) []const u8 {
    if (t.len >= 2 and (t[0] == '"' or t[0] == '\'') and t[t.len - 1] == t[0]) return t[1 .. t.len - 1];
    return t;
}

fn cap(s_: []const u8) []const u8 {
    var s = std.mem.trim(u8, s_[0 .. std.mem.indexOfScalar(u8, s_, '\n') orelse s_.len], " \t;&|");
    if (s.len > 48) {
        const cut = std.mem.lastIndexOfScalar(u8, s[0..48], ' ') orelse 48;
        s = s[0..cut];
    }
    return text.completePrefix(std.mem.trimEnd(u8, s, " \t;&|,"));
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

test "does: a job name is short and plain, and never sleep" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][2][]const u8{
        .{ "# wait for the test server\nfor i in 1 2 3; do sleep 30; curl -s x; done", "wait for the test server" },
        .{ "echo \"=== building the app ===\"; for i in 1 2 3; do sleep 30; done", "building the app" },
        .{ "for i in $(seq 1 60); do sleep 30; curl -s http://localhost:9/health; done", "curl -s http://localhost:9/health" },
        .{ "while ! curl -s http://x; do sleep 30; done", "curl -s http://x" },
        .{ "sleep 30; make test", "make test" },
        .{ "for i in 1 2 3; do sleep 30; echo tick; done", "tick" },
        .{ "sleep 30", "Waiting 30 s" },
        .{ "sleep 2m", "Waiting 2m" },
        .{ "/bin/sleep 30", "Waiting 30 s" },
        .{ "cargo build --release --locked --offline --all-features --verbose", "cargo build" },
    }) |x| {
        const got = try name(a, x[0]);
        errdefer std.debug.print("{s}: {s}\n", .{ x[0], got });
        try std.testing.expectEqualStrings(x[1], got);
        try std.testing.expect(std.mem.indexOf(u8, got, "sleep") == null and got.len <= 48);
    }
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
