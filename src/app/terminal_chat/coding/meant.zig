//! Whether a code word in an answer is a command that the user is meant to run ("Run `npm test`
//! again."), and not one that is only talked about ("`npm test` fails", "I ran `npm test`"). It is
//! read from the words before it; when they do not say so it is not.
const std = @import("std");
const does = @import("../subagents/does.zig");

/// `before`: the text up to it, `last`: where in that the last such command ended.
pub fn toRun(before: []const u8, last: ?usize, s: []const u8) bool {
    if (last) |i| if (i <= before.len and joins(before[i..])) return looks(s, false);
    var t = std.mem.trimEnd(u8, before, " (*_\"");
    if (t.len == 0 or t[t.len - 1] == '\n') { // alone at the start of its line: the line before leads to it
        t = std.mem.trimEnd(u8, t, " \n");
        if (!std.mem.endsWith(u8, t, ":")) return false;
    }
    if (std.mem.endsWith(u8, t, ":")) return leads(clause(t[0 .. t.len - 1])) and looks(s, false);
    var words: [6][]const u8 = undefined;
    var low: [120]u8 = undefined;
    const w = lastWords(clause(t), &words, &low);
    if (w.len == 0) return false;
    const verb = w[w.len - 1];
    if (among(verb, "run rerun re-run execute")) return asks(w[0 .. w.len - 1]) and looks(s, true);
    if (among(verb, "try use")) return asks(w[0 .. w.len - 1]) and looks(s, false);
    if (among(verb, "running") and w.len > 1 and is(w[w.len - 2], "by")) return !told(w) and looks(s, true);
    // "Start it with", "you can check that with", not "Checked with"
    if (among(verb, "with via using")) return looks(s, false) and !told(w) and for (w[0 .. w.len - 1], 0..) |x, i| {
        if (among(x, "start launch install reinstall run test build check verify try restart update upgrade remove undo revert apply deploy fix format open watch see confirm stop enable") and asks(w[0..i])) break true;
    } else false;
    return false;
}

/// What stands between two of a row: ", then", " and", the end of a line; or " in shelf/, then".
fn joins(s: []const u8) bool {
    const t = std.mem.trimEnd(u8, s, " ");
    if (std.mem.endsWith(u8, t, " then") and std.mem.indexOfAny(u8, t, ".!?;\n") == null) return true;
    var it = std.mem.tokenizeAny(u8, s, " ,\n()");
    while (it.next()) |x| if (!among(x, "and or then & && / followed by")) return false;
    return s.len > 0;
}

/// "To start it", "Install and run", "Then run these", but not "I ran these", "The output"
fn leads(s: []const u8) bool {
    var words: [6][]const u8 = undefined;
    var low: [120]u8 = undefined;
    const w = lastWords(s, &words, &low);
    if (told(w)) return false;
    for (w, 0..) |x, i| if ((i == 0 and is(x, "to")) or among(x, "run execute install start try command commands")) return true;
    return false;
}

/// What stands before "run" lets it be a word to the user.
fn asks(w: []const []const u8) bool {
    if (told(w)) return false;
    return w.len == 0 or among(w[w.len - 1], "to then and or just please you can should must now first again also next could may need simply yourself locally finally either always only");
}

/// It tells of somebody else, of what was, or says not to.
fn told(w: []const []const u8) bool {
    for (w) |x| if (among(x, "i me we i'll i'd i've i'm we'll he she it's they not never don't didn't can't cannot couldn't won't wouldn't doesn't without no when whenever if before after while ran was were did had has") or (x.len > 4 and std.mem.endsWith(u8, x, "ed") and !is(x, "need"))) return true;
    return false;
}

/// What is said of it: from the last end of a sentence or comma on.
fn clause(s: []const u8) []const u8 {
    var i = s.len;
    while (i > 0) : (i -= 1) {
        const c = s[i - 1];
        if (c == '\n') break;
        if (std.mem.indexOfScalar(u8, ".!?;:,", c) != null and i < s.len and s[i] == ' ') break;
    }
    return s[i..];
}

fn lastWords(s_: []const u8, out: *[6][]const u8, low: *[120]u8) []const []const u8 {
    const s = std.ascii.lowerString(low, s_[s_.len -| low.len..]);
    var n: usize = out.len;
    var it = std.mem.splitBackwardsAny(u8, s, " \t");
    while (it.next()) |x_| {
        const x = std.mem.trim(u8, x_, "*_\"()`-");
        if (x.len == 0) continue;
        if (n == 0) break;
        n -= 1;
        out[n] = x;
    }
    return out[n..];
}

/// Whether it reads as a command. `any`: after "run", also of a program that is not known here.
fn looks(s: []const u8, any: bool) bool {
    if (s.len == 0 or s.len > 400 or std.mem.indexOfScalar(u8, "-+=(<[{\"'#", s[0]) != null) return false;
    var rest = s;
    var w = does.word(rest);
    while (w.len > 0 and (does.assigns(w) or is(w, "$"))) {
        rest = std.mem.trimStart(u8, rest[w.len..], " ");
        w = does.word(rest);
    }
    if (w.len == 0 or std.mem.indexOfAny(u8, w, ",:=*[]{}\"'") != null) return false;
    const more = std.mem.trimStart(u8, rest[w.len..], " ");
    if (rest.len > w.len and rest[w.len] == '(') return false; // a function
    if (std.mem.startsWith(u8, w, "./") or std.mem.startsWith(u8, w, "~/") or (w[0] == '/' and (any or more.len > 0))) return true;
    if (among(w, programs)) return any or more.len > 0;
    if (!any or more.len == 0 or !std.ascii.isLower(w[0])) return false;
    return !among(w, "const let var fn def class import from return if for while async await new export type interface struct select insert delete update create drop alter") and std.mem.indexOfAny(u8, more[0..1], "=:(") == null;
}

const programs = "git gh glab npm npx pnpm yarn bun bunx node deno tsc eslint jest vitest python python3 pip pip3 pipx uv uvx poetry pytest ruff mypy " ++
    "cargo rustup rustc go zig make cmake ninja just gcc clang docker docker-compose podman kubectl helm terraform brew apt apt-get dnf pacman yay paru snap flatpak zypper " ++
    "sudo systemctl journalctl launchctl defaults curl wget ssh scp rsync ls cd cp mv rm mkdir chmod chown ln cat grep rg find sed awk tar unzip kill pkill source export echo touch open xdg-open " ++
    "zinc zn claude code vim nano zed swift xcodebuild xcode-select dotnet mvn gradle java javac gem bundle rails rake ruby php composer mix flutter dart ffmpeg psql mysql sqlite3 redis-cli ollama hf " ++
    "tmux stow chezmoi nix nixos-rebuild home-manager bash sh zsh fish env chsh ssh-keygen fc-cache crontab mount lsblk df du ps top htop";

fn among(x: []const u8, list: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |w| if (is(w, x)) return true;
    return false;
}

fn is(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

test "meant: a command for the user, and one that is only talked about" {
    for ([_]struct { []const u8, bool }{
        .{ "Your zshrc will error on `starship init` until starship is installed. Run `", true },
        .{ "run `", true },
        .{ "To see it, run `", true },
        .{ "You can run `", true },
        .{ "Then **run** `", true },
        .{ "Fix it by running `", true },
        .{ "Start it with `", true },
        .{ "You can check that with `", true },
        .{ "Use `", true },
        .{ "To start the server: `", true },
        .{ "Run these:\n`", true },
        .{ "I ran `", false },
        .{ "I'll run `", false },
        .{ "Want me to run `", false },
        .{ "Do not run `", false },
        .{ "When you run `", false },
        .{ "Checked with `", false },
        .{ "I started it with `", false },
        .{ "The hook runs `", false },
        .{ "error on `", false },
        .{ "I ran these:\n`", false },
        .{ "The output: `", false },
        .{ "`", false },
        .{ "", false },
        .{ "One line.\n`", false },
    }) |x| {
        errdefer std.debug.print("{s}\n", .{x[0]});
        try std.testing.expectEqual(x[1], toRun(std.mem.trimEnd(u8, x[0], "`"), null, "npm run dev"));
    }
    for ([_]struct { []const u8, bool }{
        .{ "sudo pacman -S --needed starship tmux", true }, .{ "make", true },       .{ "./install.sh", true }, .{ "/compact", true },
        .{ "PORT=3 npm start", true },                      .{ "$ npm ci", true },   .{ "sometool --x", true }, .{ "refresh()", false },
        .{ "refresh", false },                              .{ "x = 1", false },     .{ "--force", false },     .{ "", false },
        .{ "const x", false },                              .{ "Path.join", false },
    }) |x| {
        errdefer std.debug.print("{s}\n", .{x[0]});
        try std.testing.expectEqual(x[1], toRun("Run ", null, x[0]));
    }
    for ([_][]const u8{ "const x = 1", "is None", "Path", "git", "sometool --x" }) |s| try std.testing.expect(!toRun("Use ", null, s));
    // one behind the other: "Run `git pull`, then `make`" (the text has them without the marks)
    try std.testing.expect(toRun("Run git pull, then ", 12, "make build") and toRun("Run:\ngit pull\n", 13, "make build"));
    try std.testing.expect(toRun("Run git pull in shelf/, then ", 12, "make build"));
    try std.testing.expect(!toRun("Run git pull. The error is in ", 12, "make build") and !toRun("Run git pull. It failed then ", 12, "make build"));
}
