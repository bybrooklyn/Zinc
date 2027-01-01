//! What a command deletes or overwrites.
const std = @import("std");
const places = @import("../places.zig");
pub const git = @import("../rules_git.zig");
const rules = @import("../rules.zig");
const words_zig_zig = @import("words.zig");
pub const Word = rules.Word;
pub const eql = rules.eql;
const Ctx = rules.Ctx;
const inGit = rules.inGit;
const lost = words_zig_zig.lost;
pub const in = words_zig_zig.in;
pub const name = words_zig_zig.name;
pub const anyFlag = words_zig_zig.anyFlag;

/// What takes away work. /undo brings most of it back, but not what git ignores.
pub fn gone(c: *Ctx, w: []const Word, n: []const u8) !?[]const u8 {
    if (eql(u8, n, "git")) return git.undoes(c, w);
    if (in("rm unlink shred", n)) {
        for (w[1..]) |x| if (x.text.len > 0 and (x.text[0] != '-' or x.unknown)) if (try deletes(c, x)) |why| return why;
        return null;
    }
    if (in("find fd fdfind", n)) {
        var cut = false;
        for (w[1..], 1..) |x, i| cut = cut or eql(u8, x.text, "-delete") or (i + 1 < w.len and in("-exec -execdir -ok -okdir -x -X --exec --exec-batch", x.text) and in("rm unlink shred git sh bash", name(w[i + 1])));
        if (!cut) return null;
        if (w.len < 2 or w[1].text.len == 0 or w[1].text[0] == '-') return "It deletes files it finds.";
        return deletes(c, .{ .text = try std.mem.concat(c.a, u8, &.{ w[1].text, "/*" }), .glob = true, .unknown = w[1].unknown });
    }
    if (in("mv rmdir", n)) for (w[1..]) |x| if (inGit(x.text)) return "It takes part of the repository away.";
    return if (c.outside and !c.at.auto) null else overwrites(c, w, n);
}

/// What a command of the sandbox writes over by its name.
fn overwrites(c: *Ctx, w: []const Word, n: []const u8) !?[]const u8 {
    if (eql(u8, n, "dd")) for (w[1..]) |x| if (std.mem.startsWith(u8, x.text, "of=")) return over(c, .{ .text = x.text[3..], .unknown = x.unknown, .glob = x.glob });
    if (!in("mv cp install tee truncate", n) or anyFlag(w, "-n", "--no-clobber") or (eql(u8, n, "tee") and anyFlag(w, "-a", "--append"))) return null;
    var l: std.ArrayList(Word) = .empty;
    for (w[1..]) |x| if (x.text.len > 0 and x.text[0] != '-') try l.append(c.a, x);
    if (in("tee truncate", n)) {
        for (l.items) |x| if (try over(c, x)) |why| return why;
        return null;
    }
    if (l.items.len < 2) return null;
    const to = l.pop().?;
    if (try over(c, to)) |why| return why;
    for (l.items) |x| if (!x.unknown and !x.glob and !to.unknown) if (try over(c, .{ .text = try std.fs.path.join(c.a, &.{ to.text, std.fs.path.basename(x.text) }), .glob = to.glob })) |why| return why; // into a folder
    return null;
}

/// Writing over a file so large that perhaps nobody has a copy.
pub fn over(c: *Ctx, x: Word) !?[]const u8 {
    if (x.unknown or x.glob or x.text.len == 0) return null;
    for (c.bases.items) |b| {
        const r = try c.at.real(c.a, b, x.text) orelse continue;
        if (!places.within(r, c.at.root)) continue;
        const st = std.Io.Dir.cwd().statFile(c.at.io, r, .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .file or st.size <= @import("../../../../agent_tools/undo/undo.zig").max_file or !try c.at.old(c.a, r)) continue;
        const u = c.at.undo orelse return large;
        if (!(u.covers(r, null) catch false)) return large;
    }
    return null;
}

const large = "It writes over a large file, and /undo could not bring the old one back.";

fn deletes(c: *Ctx, x: Word) !?[]const u8 {
    var t = x.text;
    // whatever it is, /undo has it; but for the repository and the project themselves
    if (x.unknown) for ([_][]const u8{ "git", "pwd", "PWD", "toplevel" }) |k| {
        if (std.mem.indexOf(u8, c.text, k) != null) break;
    } else if (!c.outside and c.covered()) return null; // (outside it can name anything)
    if (x.unknown) {
        const named = "It deletes what a variable names.";
        var value: ?Word = null;
        for (c.sets.items) |s| if (x.name.len > 0 and eql(u8, s.name, x.name)) {
            if (value != null) return named;
            value = s.value;
        };
        const v = value orelse return named;
        if (v.unknown) return if (c.temp and v.name.len == 0 and eql(u8, v.text, "\x00")) null else named; // t=$(mktemp -d)
        t = v.text;
    }
    if (inGit(t)) return "It deletes part of the repository.";
    if (!c.outside and (places.within(t, "/tmp") or places.within(t, c.at.home))) return null; // the sandbox's own
    var like: ?[]const u8 = null;
    if (x.glob) {
        for (@import("../../../../agent_tools/undo/listing.zig").build_ends) |e| if (std.mem.endsWith(u8, t, e)) return null;
        const g = std.mem.indexOfAny(u8, t, "*?[") orelse return lost;
        const cut = std.mem.lastIndexOfScalar(u8, t[0..g], '/');
        like = t[if (cut) |i| i + 1 else 0..];
        t = t[0 .. cut orelse 0];
    }
    for (c.bases.items) |b| {
        const r = try c.at.real(c.a, b, t) orelse return lost;
        if (places.within(c.at.root, r) and !x.glob) return if (c.at.ground) "It deletes this whole folder." else "It deletes the whole project.";
        if (c.at.auto and c.outside and c.at.temp(r)) continue;
        if (try c.granted(t, .delete)) continue; // a yes earlier covered this folder and kind
        if (!try c.at.old(c.a, r)) continue;
        const u = c.at.undo orelse {
            try c.noteAsked(r, .delete);
            return lost;
        };
        if (!(u.covers(r, like) catch false)) {
            try c.noteAsked(r, .delete);
            return "It deletes files that /undo cannot bring back.";
        }
    }
    return null;
}
