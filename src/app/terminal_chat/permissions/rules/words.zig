//! A command's words: options, names, numbers.
const std = @import("std");
const rules = @import("../rules.zig");
const command_lists = @import("command_lists.zig");
pub const Word = rules.Word;
pub const Allocator = rules.Allocator;
pub const eql = rules.eql;
pub const Verdict = rules.Verdict;
pub const Ctx = rules.Ctx;
pub const setting = rules.setting;
pub const shells = command_lists.shells;
pub const never = command_lists.never;
pub const soft = command_lists.soft;
pub const reads = command_lists.reads;
pub const lists = command_lists.lists;
pub const writes = command_lists.writes;
const key = rules.key;
const command = rules.command;
pub const wrappers = command_lists.wrappers;
const Role = rules.Role;
const onePath = rules.onePath;

pub fn hasWord(text: []const u8, x: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, x)) |at| {
        i = at + x.len;
        if ((at == 0 or !std.ascii.isAlphanumeric(text[at - 1])) and (i == text.len or !std.ascii.isAlphanumeric(text[i]))) return true;
    }
    return false;
}

pub fn words(c: *Ctx, w: []const Word) Allocator.Error!Verdict {
    const n = c.named;
    const v = try command(c, w);
    if (v == .judge and c.named == n) { // not one with the command inside it
        c.named += 1;
        if (try key(c, w)) |k| {
            if (!in2(c.keys.items, k)) try c.keys.append(c.a, k);
        } else c.whole = false;
    }
    return v;
}

pub fn inLines(list: []const u8, x: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, list, " \n");
    while (it.next()) |w| if (eql(u8, w, x)) return true;
    return false;
}

pub fn in2(list: []const []const u8, x: []const u8) bool {
    for (list) |y| if (eql(u8, x, y)) return true;
    return false;
}

pub const lost = "It deletes files that were here before this chat.";

/// The paths among a command's words.
pub fn args(c: *Ctx, w: []const Word, role: Role) !Verdict {
    var v: Verdict = .run;
    for (w) |x| {
        if (x.unknown) continue; // unknown() let it through: a message
        const t = x.text;
        if (std.mem.indexOf(u8, t, "://") != null and !std.mem.startsWith(u8, t, "file:")) continue;
        var from: usize = 0;
        while (true) { // --file=/x, @/x, host:/x
            const lone = c.at.auto and from > 0 and role != .write and eql(u8, t[from..], "/"); // (awk '/a:/', not a folder)
            if (!lone) v = v.worse(try onePath(c, t[from..], x.glob, role));
            from = (std.mem.indexOfAnyPos(u8, t, from, "=:@,") orelse break) + 1;
        }
        if (t.len > 2 and t[0] == '-') if (std.mem.indexOfAny(u8, t, "/~.")) |i| { // -C/x
            v = v.worse(try onePath(c, t[i..], x.glob, role));
        };
    }
    return v;
}

pub fn exported(w: []const Word, v_in: Verdict) Verdict {
    var v = v_in;
    var any = false;
    for (w[1..]) |x| if (std.mem.indexOfScalar(u8, x.text, '=')) |e| {
        any = true;
        v = v.worse(setting(.{ .name = x.text[0..e], .value = .{ .text = x.text[e + 1 ..] } }, true));
    };
    return if (any) v else .{ .ask = "It prints every variable, logins too." };
}

/// Whether one that only tells of files prints the lines of one, too: `file -f x` and `du
/// --files0-from=x` say of each line that there is no such file.
pub fn lines(w: []const Word, n: []const u8) bool {
    for (w[1..]) |x| {
        const t = x.text;
        if (eql(u8, n, "file") and (short(t, "fm") or long(t, "--files-from") or long(t, "--magic-file"))) return true;
        if (eql(u8, n, "du") and long(t, "--files0-from")) return true;
        if (eql(u8, n, "tree") and in("--fromfile --fromtabfile --gitfile --infofile", std.mem.sliceTo(t, '='))) return true;
    }
    return false;
}

pub fn in(list: []const u8, x: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |w| if (eql(u8, w, x)) return true;
    return false;
}

/// Whether a program is judged here by its name: the system's or the user's of that name is meant.
pub fn known(n: []const u8) bool {
    for (never) |k| if (in(k.list, n)) return true;
    for (wrappers) |x| if (eql(u8, x[0], n)) return true;
    return in(reads, n) or in(lists, n) or in(writes, n) or in(shells, n) or in("git gh cp curl wget aria2c", n) or inLines(soft, n);
}

/// The program a word names, wherever it stands.
pub fn name(w: Word) []const u8 {
    return std.fs.path.basenamePosix(w.text);
}

/// A long option, also cut short as git takes it ("--forc"), or with its value.
pub fn long(w: []const u8, full: []const u8) bool {
    return w.len > 2 and w[2] != '=' and std.mem.startsWith(u8, w, "--") and std.mem.startsWith(u8, full, std.mem.sliceTo(w, '='));
}

/// One of `letters` among one-letter options ("-xzf").
pub fn short(w: []const u8, letters: []const u8) bool {
    return w.len > 1 and w[0] == '-' and w[1] != '-' and std.mem.indexOfAny(u8, w[1..], letters) != null;
}

pub fn anyFlag(w: []const Word, s: []const u8, l: []const u8) bool {
    for (w[1..]) |x| if (short(x.text, s[1..]) or long(x.text, l)) return true;
    return false;
}
