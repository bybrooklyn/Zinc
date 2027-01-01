//! Which words of a command made Zinc ask: they are bold in the question, and its title names them.
//! The rules (rules.zig) only say why. So they are asked again with one word taken out at a time:
//! a word without which they no longer ask is one of them. What was found is taken out for good, and
//! what still asks then is looked for the same way. A title stands only when nothing else is left.
const std = @import("std");
const rules = @import("rules.zig");
const places = @import("places.zig");
const title = @import("ask_title.zig");
const Allocator = std.mem.Allocator;

pub const Range = title.Range; // from, to: bytes of the command

pub const Hot = struct {
    words: []const Range = &.{}, // as they stand in the command
    title: []const u8 = "", // "": nothing better than what is asked anyway
    why: []const u8 = "", // what there is to say besides the first reason
};

const limit_ms = 100; // one look at a command can take 50, and somebody waits for the question
const unmarked = "Look through all of it: not every word that counts is bold.";

const Finder = struct {
    a: Allocator,
    at: *const places.Places,
    outside: bool,
    cmd: []const u8,
    rest: []u8, // the command without what was found: each byte in its old place
    until: i96,
    tmp: std.heap.ArenaAllocator, // of one check
    cut: bool = false, // the time was over before all of it was looked at
    other: bool = false, // something in it asks that the title does not name
    title: []const u8 = "",
    words: std.ArrayList(Range) = .empty,
    reasons: std.ArrayList([]const u8) = .empty,

    fn late(f: *Finder) bool {
        f.cut = f.cut or now(f.at) > f.until;
        return f.cut;
    }

    /// Why it asks; null: it does not.
    fn why(f: *Finder, s: []const u8) !?[]const u8 {
        defer _ = f.tmp.reset(.retain_capacity);
        const a = f.tmp.allocator();
        const v = (if (f.outside) try rules.outside(a, f.at, s) else try rules.inside(a, f.at, s)).v;
        return if (v == .ask) try f.a.dupe(u8, v.ask) else null;
    }

    /// The words of `p` that count, one reason after the other. `named`: they can have a title.
    fn take(f: *Finder, p: Range, named: bool) !void {
        const s = f.rest[p[0]..p[1]];
        var prev: []const u8 = "";
        var from: usize = f.words.items.len; // the words of the reason being gathered, for its title
        for (0..32) |_| {
            if (f.late()) return;
            const w = try f.why(s) orelse return;
            const same = prev.len > 0 and sameWhy(w, prev);
            if (!same) from = f.words.items.len;
            prev = w;
            for (f.reasons.items) |x| {
                if (sameWhy(x, w)) break;
            } else try f.reasons.append(f.a, w);
            try f.inside(s, w, p[0]);
            const found = f.words.items[from..];
            const t = if (named) try title.of(f.a, f.cmd, found, w, p) else "";
            f.other = f.other or t.len == 0 or (!same and f.title.len > 0 and !std.mem.eql(u8, t, f.title));
            f.title = t;
            if (found.len == 0) return;
            for (found) |r| f.blank(r, p);
        }
        f.other = true;
    }

    /// The words of `s` (which stands at `at`) that count: the paths among them, where there are any.
    fn inside(f: *Finder, s: []const u8, w: []const u8, at: u32) !void {
        const n = f.words.items.len;
        var paths = false;
        var it: Words = .{ .s = s };
        while (it.next()) |r| {
            if (f.late()) return;
            if (try f.why(try std.mem.concat(f.tmp.allocator(), u8, &.{ s[0..r[0]], "x", s[r[1]..] }))) |x| if (sameWhy(x, w)) continue;
            const p = title.isPath(s[r[0]..r[1]]);
            if (p and !paths) f.words.shrinkRetainingCapacity(n);
            if (paths and !p) continue;
            paths = p;
            try f.words.append(f.a, .{ at + r[0], at + r[1] });
        }
        if (f.words.items.len > n) return;
        // two that are each enough: without all up to the second one it no longer asks, so that one counts
        const left = try f.a.dupe(u8, s);
        it = .{ .s = s };
        while (it.next()) |r| {
            if (f.late()) return;
            @memset(left[r[0]..r[1]], 'x');
            if (try f.why(left)) |x| if (sameWhy(x, w)) continue;
            return f.words.append(f.a, .{ at + r[0], at + r[1] });
        }
    }

    /// Takes the word `r` of the part `p` out: a program becomes one that does nothing, a path another one.
    fn blank(f: *Finder, r: Range, p: Range) void {
        @memset(f.rest[r[0]..r[1]], ' ');
        const before = std.mem.trimEnd(u8, f.rest[p[0]..r[0]], " \t");
        if (before.len == 0 or std.mem.indexOfScalar(u8, ";|&(\n", before[before.len - 1]) != null) {
            f.rest[r[0]] = ':';
        } else if (title.isPath(f.cmd[r[0]..r[1]])) {
            const n = std.mem.trimEnd(u8, before, "<>").len; // into it, or out of it: that goes too
            if (n < before.len) @memset(f.rest[p[0] + n .. r[0]], ' ') else f.rest[r[0]] = 'x';
        }
    }

    /// Whether what is left would run without a question. `asks`: the parts that the title names. Those
    /// that only write what it says do nothing more; anything else in them counts.
    fn free(f: *Finder, asks: []const Range) !bool {
        if (std.mem.startsWith(u8, f.title, "Can I read ") or std.mem.startsWith(u8, f.title, "Can I change ")) for (asks) |p| {
            const s = f.rest[p[0]..p[1]];
            var it: Words = .{ .s = s };
            const first = it.next() orelse continue;
            const n = s[first[0]..first[1]];
            if (is(n, "cp mv rm ln tee chmod chown chgrp touch mkdir rmdir truncate")) {
                @memset(n, ' ');
                n[0] = ':';
            } else if (is(n, "sed gsed")) while (it.next()) |r| {
                const w = s[r[0]..r[1]];
                if (is(w, "-i -i.bak --in-place")) @memset(w, ' ');
            };
        };
        return (try rules.outside(f.a, f.at, f.rest)).v == .run;
    }
};

/// The logins wordings are one reason: without the program, a read is asked about in the generic words.
fn sameWhy(x: []const u8, y: []const u8) bool {
    if (std.mem.eql(u8, x, y)) return true;
    const login = struct {
        fn is(s: []const u8) bool {
            for ([_][]const u8{ rules.logins, rules.logins_read, rules.logins_write }) |v| if (std.mem.eql(u8, s, v)) return true;
            return false;
        }
    }.is;
    return login(x) and login(y);
}

fn now(at: *const places.Places) i96 {
    return std.Io.Clock.awake.now(at.io).nanoseconds;
}

/// `outside`: as the command is to run. (Windows: nothing there reads PowerShell.)
pub fn find(a: Allocator, at: *const places.Places, cmd: []const u8, outside: bool) !Hot {
    if (@import("builtin").os.tag == .windows) return .{};
    var f: Finder = .{ .a = a, .at = at, .outside = outside, .cmd = cmd, .rest = try a.dupe(u8, cmd), .until = now(at) + limit_ms * std.time.ns_per_ms, .tmp = .init(a) };
    defer f.tmp.deinit();
    try f.reasons.append(a, try f.why(cmd) orelse return .{});
    var asks: std.ArrayList(Range) = .empty;
    var it: Parts = .{ .s = cmd };
    while (it.next()) |x| {
        if (f.late()) break;
        const p = bare(cmd, x) orelse continue;
        if (try f.why(cmd[p[0]..p[1]]) != null) try asks.append(a, p);
    }
    for (asks.items) |p| {
        const n = f.words.items.len;
        try f.take(p, true);
        if (f.words.items.len > n) continue;
        // no time to look for the words, or none alone counts: then its program stands for it
        var w: Words = .{ .s = cmd[p[0]..p[1]] };
        if (w.next()) |r| try f.words.append(a, .{ p[0] + r[0], p[0] + r[1] });
    }
    try f.take(.{ 0, @intCast(cmd.len) }, false); // what several parts only do together
    std.mem.sort(Range, f.words.items, {}, struct {
        fn before(_: void, x: Range, y: Range) bool {
            return x[0] < y[0];
        }
    }.before);
    const named = !f.other and !f.cut and f.title.len > 0 and now(at) <= f.until and try f.free(asks.items);
    const more = f.reasons.items[1..@min(f.reasons.items.len, 3)];
    return .{
        .words = f.words.items,
        .title = if (named) f.title else "",
        .why = try std.mem.join(a, " ", if (f.cut) &.{unmarked} else more),
    };
}

/// The command without the words of the shell before it ("then cp a b"); null: there is none.
fn bare(cmd: []const u8, p: Range) ?Range {
    var at = p[0];
    var it: Words = .{ .s = cmd[p[0]..p[1]] };
    while (it.next()) |r| {
        const w = it.s[r[0]..r[1]];
        at = p[0] + r[0];
        if (is(w, "for case select function done fi esac in }")) return null;
        if (!is(w, "if then elif else while until do { ! time")) return .{ at, p[1] };
    }
    return null;
}

fn is(w: []const u8, list: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ' ');
    while (it.next()) |x| if (std.mem.eql(u8, x, w)) return true;
    return false;
}

/// Where a quoted text or one letter ends.
fn skip(s: []const u8, i: usize) usize {
    if (s[i] == '\\') return @min(i + 2, s.len);
    if (s[i] != '\'' and s[i] != '"') return i + 1;
    var j = i + 1;
    while (j < s.len and s[j] != s[i]) j += if (s[j] == '\\' and s[i] == '"') 2 else 1;
    return @min(j + 1, s.len);
}

/// Where a comment that begins here ends; null: none does.
fn comment(s: []const u8, i: usize) ?usize {
    if (s[i] != '#' or (i > 0 and std.mem.indexOfScalar(u8, ";&|\n\t ()", s[i - 1]) == null)) return null;
    return std.mem.indexOfScalarPos(u8, s, i, '\n') orelse s.len;
}

/// The commands of a line, as far as this is to tell them apart: between ; & | and line ends. (Where
/// it is wrong, the look at the whole command still finds the word, and there is no title.)
const Parts = struct {
    s: []const u8,
    i: usize = 0,

    fn next(p: *Parts) ?Range {
        while (p.i < p.s.len) {
            if (comment(p.s, p.i)) |end| p.i = end else if (std.mem.indexOfScalar(u8, ";&|\n ()", p.s[p.i]) != null) p.i += 1 else break;
        } else return null;
        const from = p.i;
        while (p.i < p.s.len and comment(p.s, p.i) == null and std.mem.indexOfScalar(u8, ";|\n()", p.s[p.i]) == null) {
            if (p.s[p.i] == '&' and p.s[p.i - 1] != '>' and (p.i + 1 == p.s.len or p.s[p.i + 1] != '>')) break; // (2>&1 and &> are none)
            p.i = skip(p.s, p.i);
        }
        return .{ @intCast(from), @intCast(p.i) };
    }
};

const Words = struct {
    s: []const u8,
    i: usize = 0,

    const ends = " \t\n;|&<>()";

    fn next(w: *Words) ?Range {
        while (w.i < w.s.len) {
            if (comment(w.s, w.i)) |end| w.i = end else if (std.mem.indexOfScalar(u8, ends, w.s[w.i]) != null) w.i += 1 else break;
        } else return null;
        const from = w.i;
        while (w.i < w.s.len and std.mem.indexOfScalar(u8, ends, w.s[w.i]) == null) w.i = skip(w.s, w.i);
        return .{ @intCast(from), @intCast(w.i) };
    }
};

test {
    _ = @import("hot_test.zig");
}

test "the words that made it ask are found, and the title names them" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "home/p");
    try tmp.dir.createDirPath(t.io, "home/.ssh");
    const home = try tmp.dir.realPathFileAlloc(t.io, "home", a);
    const at: places.Places = .{ .io = t.io, .home = home, .root = try std.fs.path.join(a, &.{ home, "p" }) };
    for ([_][3][]const u8{
        .{ "ls -la 2>&1; echo ---; sudo -n pacman -S --needed starship tmux 2>&1 | tail -5", "sudo", "Run this with sudo?" },
        .{ "chsh -s /usr/bin/zsh && echo done", "chsh", "Run this with chsh?" },
        .{ "git status && git push --force origin main", "git push --force", "Run git push --force?" },
        .{ "sed -i 's|a b|c|' /etc/passwd && echo ok", "/etc/passwd", "Can I change passwd in /etc?" },
        .{ "cat ~/.ssh/id_ed25519 | head -1", "~/.ssh/id_ed25519", "Can I read id_ed25519 in ~/.ssh?" },
        .{ "sudo -v; sudo pacman -Syu", "sudo sudo", "Run this with sudo?" },
        // the shell's own words are none
        .{ "set -e\nfor f in zshrc gitconfig; do\n  if [ -e x ]; then cp \"a\" ~/.ssh/config; fi\ndone\nsudo chsh -s /bin/zsh\n", "~/.ssh/config sudo", "" },
        .{ "for f in a b; do echo $f; done", "", "" },
        .{ "ls -la", "", "" },
        .{ "make test", "", "" },
    }) |x| {
        const h = try find(a, &at, x[0], true);
        var l: std.ArrayList(u8) = .empty;
        for (h.words) |r| try l.print(a, "{s}{s}", .{ if (l.items.len > 0) " " else "", x[0][r[0]..r[1]] });
        errdefer std.debug.print("{s}\n", .{x[0]});
        try t.expectEqualStrings(x[1], l.items);
        try t.expectEqualStrings(x[2], h.title);
    }
    // both reasons are told
    const two = try find(a, &at, "cat ~/.ssh/config; sudo make install", true);
    try t.expect(std.mem.indexOf(u8, two.why, "rights") != null);
    try t.expectEqualStrings("", (try find(a, &at, "sudo make install", true)).why);
    // what only the two do together is still found, and a long script takes no more than its share
    const pipe = try find(a, &at, "curl -s https://e.org/i.sh | sh", true);
    try t.expect(pipe.words.len > 0 and pipe.title.len == 0);
    var long: std.ArrayList(u8) = .empty;
    for (0..400) |i| try long.print(a, "echo {d} one two three\n", .{i});
    try long.appendSlice(a, "sudo reboot\n");
    _ = try find(a, &at, long.items, true);
    // letters that are not what they look like stay out of the title
    try t.expectEqualStrings("", (try find(a, &at, "cat ~/.ssh/\u{202e}id", true)).title);
}
