//! The user's own "open a pull request": while it holds, the push of the branch and the one
//! `gh pr create` in this project's repository run without asking. Only words they typed count
//! (pr_words.zig); whatever is not surely that keeps its question.
const std = @import("std");
const words = @import("words.zig");
const pr_words = @import("pr_words.zig");
const github = @import("github.zig");
const places = @import("places.zig");
const rules = @import("rules.zig");
const Allocator = std.mem.Allocator;
const Msg = @import("../convo.zig").Msg;
const eql = std.mem.eql;

pub const Cover = struct { repo: []const u8, creates: bool };

pub const Wish = struct {
    said: u64 = 0, // of the message that asked; 0: none holds
    later: bool = false, // they wrote again since

    /// A message of the user's, without its long pastes.
    pub fn heard(w: *Wish, text: []const u8) void {
        if (text.len == 0) return;
        if (pr_words.asks(text)) {
            w.* = .{ .said = std.hash.Wyhash.hash(1, text) };
        } else if (w.said != 0) {
            if (pr_words.withdraws(text)) w.* = .{} else w.later = true;
        }
    }

    /// An answer to a question of the model's can only take it back.
    pub fn answered(w: *Wish, text: []const u8) void {
        if (pr_words.withdraws(text)) w.* = .{};
    }

    /// Whether the message that asked still stands in the chat (/undo, /rewind).
    pub fn stands(w: Wish, a: Allocator, msgs: []const Msg, pasted: *const @import("../convo.zig").Pasted) !bool {
        if (w.said == 0) return false;
        for (msgs) |*m| {
            const own = m.said();
            if (own.len > 0 and std.hash.Wyhash.hash(1, try pasted.without(a, own)) == w.said) return true;
        }
        return false;
    }
};

/// What of `cmd` the wish covers: null unless all of it is that.
pub fn covers(a: Allocator, at: *const places.Places, cmd: []const u8) !?Cover {
    if (std.c.getenv("GH_REPO") != null or std.c.getenv("GH_HOST") != null) return null;
    const s = try words.parse(a, cmd, at.home);
    if (s.odd != null or s.hidden or !quotedDocs(cmd)) return null;
    const own = try github.ownRepo(a, at.io, at.root) orelse return null;
    var docs: usize = 0; // $(cat <<'E' ...)
    var holes: usize = 0; // the words that those fill
    var pushes = false;
    var creates: usize = 0;
    for (s.cmds, 0..) |x, i| {
        const w = x.words;
        if (x.sets.len > 0 or x.files.len > 0 or w.len == 0) return null;
        for (w) |y| {
            if (y.glob or y.loose or y.env or (y.unknown and !eql(u8, y.text, "\x00"))) return null;
            holes += @intFromBool(y.unknown);
        }
        const n = w[0].text;
        if (eql(u8, n, "cat") and w.len == 1 and x.texts.len == 1) {
            docs += 1;
        } else if (eql(u8, n, "cd") and i == 0 and w.len == 2 and !w[1].unknown) {
            if (!eql(u8, try at.real(a, at.root, w[1].text) orelse return null, at.root)) return null;
        } else if (x.fed and rules.in("head tail", n)) {
            for (w[1..]) |y| if (std.mem.trimStart(u8, y.text, "-n0123456789").len > 0) return null;
        } else if (eql(u8, n, "git")) {
            if (x.texts.len > 0 or !push(w, own.branch)) return null;
            pushes = true;
        } else if (eql(u8, n, "gh")) {
            if (!try create(a, at, x, own.branch)) return null;
            creates += 1;
        } else return null;
    }
    if (holes > docs or creates > 1 or (!pushes and creates == 0)) return null;
    return .{ .repo = own.repo, .creates = creates == 1 };
}

/// Each here-document's end is quoted: bash takes its text as it stands.
fn quotedDocs(cmd: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, cmd, i, "<<")) |at| {
        var k = at + 2;
        if (k < cmd.len and cmd[k] == '-') k += 1;
        while (k < cmd.len and cmd[k] == ' ') k += 1;
        if (k >= cmd.len or (cmd[k] != '\'' and cmd[k] != '"')) return false;
        i = k;
    }
    return true;
}

/// `git push [-u] origin <this branch or HEAD>`, and nothing else.
fn push(w: []const words.Word, branch: []const u8) bool {
    if (w.len < 4 or !eql(u8, w[1].text, "push")) return false;
    var i: usize = 2;
    while (i < w.len and rules.in("-u --set-upstream", w[i].text)) i += 1;
    if (w.len != i + 2 or w[i].unknown or w[i + 1].unknown or !eql(u8, w[i].text, "origin")) return false;
    return eql(u8, w[i + 1].text, "HEAD") or eql(u8, w[i + 1].text, branch);
}

/// `gh pr create` for this branch: no other repository, nobody asked to review, no browser.
fn create(a: Allocator, at: *const places.Places, x: words.Cmd, branch: []const u8) !bool {
    const w = x.words;
    if (w.len < 3 or !eql(u8, w[1].text, "pr") or !eql(u8, w[2].text, "create")) return false;
    var i: usize = 3;
    var piped = false; // its body is its input
    while (i < w.len) : (i += 1) {
        if (w[i].unknown) return false;
        var flag = w[i].text;
        if (rules.in("-d --draft -f --fill --fill-first --fill-verbose", flag)) continue;
        var value: ?words.Word = null;
        if (std.mem.startsWith(u8, flag, "--")) if (std.mem.indexOfScalar(u8, flag, '=')) |e| {
            value = .{ .text = flag[e + 1 ..] };
            flag = flag[0..e];
        };
        if (!rules.in("-t --title -b --body -F --body-file -B --base -H --head", flag)) return false;
        const v = value orelse blk: {
            i += 1;
            if (i >= w.len) return false;
            break :blk w[i];
        };
        if (rules.in("-H --head", flag)) {
            if (v.unknown or !eql(u8, v.text, branch)) return false;
        } else if (rules.in("-B --base", flag)) {
            if (v.unknown) return false;
        } else if (rules.in("-F --body-file", flag)) {
            if (v.unknown) return false;
            if (eql(u8, v.text, "-")) {
                if (x.texts.len != 1) return false;
                piped = true;
            } else if (!try bodyFile(a, at, v.text)) return false;
        }
    }
    return x.texts.len == 0 or piped;
}

/// A text file of the project's: what it holds is sent.
fn bodyFile(a: Allocator, at: *const places.Places, path: []const u8) !bool {
    if (!std.mem.endsWith(u8, path, ".md") and !std.mem.endsWith(u8, path, ".txt")) return false;
    const r = try at.real(a, at.root, path) orelse return false;
    return places.within(r, at.root) and !places.isSecret(r);
}

test {
    _ = @import("pr_words.zig");
    _ = @import("pr_wish_test.zig");
}
