//! The files with logins that a command reads, by their names: what it prints is not sent to a
//! provider. The command is taken apart as the shell does it. A text that is only written down, a
//! message or a pattern names no file; one that a shell or another program runs does. (What it
//! misses is still looked through for the logins themselves, hold.zig.)
const std = @import("std");
const words_zig = @import("../../terminal_chat/permissions/words.zig");
const Word = words_zig.Word;
const isSecret = @import("../../terminal_chat/permissions/places.zig").isSecret;
const globbed = @import("hold.zig").globbed;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const starts = std.mem.startsWith;

/// One of them; null: none.
pub fn inCommand(a: Allocator, cmd: []const u8) Allocator.Error!?[]const u8 {
    return script(a, try @import("../formats/lent.zig").without(a, cmd, null), 0);
}

/// These run nothing out of a file or a text, and take no names from their input.
const quiet = " cat tee head tail wc nl tac cut tr rev fold fmt grep egrep fgrep zgrep rg sed awk gawk mawk find fd fdfind diff cmp comm sort uniq jq column paste join expand od hexdump xxd strings " ++
    "cksum md5sum sha1sum sha256sum sha512sum date ls dir du df stat file tree realpath readlink basename dirname which type test [ echo printf true false : pwd whoami id uname nproc seq sleep wait exit return " ++
    "mkdir rmdir touch cp mv rm ln chmod install truncate cd pushd popd set unset export local shopt umask " ++ talks ++ " ";
const talks = "git gh glab hg jj svn"; // their messages are often long
/// What they are told is a script.
const shells = " bash sh zsh dash ash ksh mksh fish csh tcsh eval source . ssh su watch script xargs parallel ";
/// A name given to them is a test or a step to build, not a file that they print.
const builds = " zig cargo go pytest ctest jest vitest ";

const How = struct {
    runs: bool = false, // something in it may run what was written
    shell: bool = false,
    open: bool = false, // a word that only the shell knows can be a name out of one of its texts
};

fn script(a: Allocator, text: []const u8, depth: usize) Allocator.Error!?[]const u8 {
    if (depth > 5) return code(text);
    const s = try words_zig.parse(a, text, "~");
    if (s.odd != null) if (code(text)) |f| return f; // (not followed to the end)
    var how: How = .{};
    for (s.cmds) |*c| {
        if (c.words.len == 0) continue;
        const n = name(c.words[0]);
        how.runs = how.runs or !still(c);
        if (in(" echo printf ", n) or in(" " ++ talks ++ " ", n)) continue;
        for (c.words[1..]) |w| how.open = how.open or w.unknown;
        for (c.words) |w| how.shell = how.shell or in(shells, name(w));
    }
    for (s.cmds) |*c| if (try one(a, c, how, depth)) |f| return f;
    return null;
}

fn one(a: Allocator, c: *const words_zig.Cmd, how: How, depth: usize) Allocator.Error!?[]const u8 {
    for (c.sets) |x| if (each(x.value.text, false)) |f| return f;
    for (c.files) |x| if (path(x.to.text, false)) |f| return f;
    for (c.texts) |t| {
        if (how.shell or starts(u8, t, "#!")) if (try script(a, t, depth + 1)) |f| return f;
        if (how.runs or how.open) if (code(t)) |f| return f;
    }
    if (c.words.len == 0) return null;
    const n = name(c.words[0]);
    if (path(c.words[0].text, false)) |f| return f;
    const says = in(" echo printf ", n);
    if (says and !how.runs and !how.open) return null;
    var sub: []const u8 = "";
    var shell = in(shells, n) or (says and how.shell);
    for (c.words[1..]) |w| {
        shell = shell or in(shells, name(w));
        if (sub.len == 0 and w.text.len > 0 and w.text[0] != '-') sub = w.text;
    }
    const names = (in(builds, n) and !eql(u8, sub, "run")) or (eql(u8, n, "git") and in(" add branch checkout switch commit merge push pull fetch stash tag rebase status rm mv reset restore cherry-pick remote worktree config init clone ", sub));
    const first = pattern(c.words, n);
    for (c.words[1..], 1..) |w, i| {
        if (in(" " ++ talks ++ " ", n) and message(c.words, i)) continue;
        if (i == first) {
            if (in(" sed awk gawk mawk ", n)) if (program(w.text)) |f| return f;
            continue;
        }
        if (shell and spaced(w.text)) if (try script(a, w.text, depth + 1)) |f| return f;
        if (each(w.text, names)) |f| return f;
    }
    return null;
}

/// Runs nothing out of a file or a text. (find, sed and awk can, when they are told to.)
fn still(c: *const words_zig.Cmd) bool {
    const w = c.words[0];
    if (w.unknown or !in(quiet, name(w))) return false;
    if (std.mem.lastIndexOfScalar(u8, w.text, '/')) |i| if (!std.mem.endsWith(u8, w.text[0..i], "/bin") and !eql(u8, w.text[0..i], "/bin")) return false; // ./cat
    for (c.words[1..]) |x| {
        if (in(" find fd fdfind ", name(w))) for ([_][]const u8{ "-exec", "-ok", "--exec", "-x", "-X" }) |o| if (starts(u8, x.text, o)) return false;
        if (in(" sed awk gawk mawk ", name(w))) for ([_][]const u8{ "-f", "--file", "-E", "--exec" }) |o| if (starts(u8, x.text, o) and !(name(w)[0] == 's' and eql(u8, o, "-E"))) return false;
    }
    return true;
}

/// Where the pattern or the program stands among the words; 0: not by itself.
fn pattern(w: []const Word, n: []const u8) usize {
    const greps = in(" grep egrep fgrep zgrep rg ", n);
    if (!greps and !in(" sed awk gawk mawk ", n)) return 0;
    var at: usize = 0;
    for (w[1..], 1..) |x, i| {
        const t = x.text;
        if (t.len > 1 and t[0] == '-') {
            // -e x, -rne x and -f x: then every word that is no option is a file
            if (starts(u8, t, "--reg") or starts(u8, t, "--file") or starts(u8, t, "--exp")) return 0;
            if (t[1] != '-' and std.mem.indexOfAny(u8, t, if (greps or n[0] == 's') "ef" else "f") != null) return 0;
        } else if (at == 0 and !(greps and in(" -A -B -C -m -d -g -t -T -j ", w[i - 1].text))) at = i; // (not a value: -A 3)
    }
    return at;
}

/// The text of a commit or a pull request, or what is looked for in one: also `--body=x` and `-mx`.
fn message(w: []const Word, i: usize) bool {
    const t = w[i].text;
    for ([_][]const u8{ "--message=", "--body=", "--title=", "--notes=", "--grep=" }) |o| if (starts(u8, t, o)) return true;
    if (t.len > 2 and (starts(u8, t, "-m") or starts(u8, t, "-am"))) return true;
    return in(" -m -am --message -b --body -t --title --notes --grep -S -G ", w[i - 1].text);
}

/// A word of a command: a file's name, or a text.
fn each(t: []const u8, names: bool) ?[]const u8 {
    return if (spaced(t)) code(t) else path(t, names);
}

fn spaced(t: []const u8) bool {
    return std.mem.indexOfAny(u8, t, " \t\r\n;|&<>()`") != null;
}

/// `names`: a word like "api_token" is the name of something else there.
fn path(t: []const u8, names: bool) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, t, "=,@:{}$\"'\x00");
    while (it.next()) |w| {
        if (globbed(w)) return w;
        if (w.len < 3) continue;
        if (word(w) and (w[0] == '-' or names or std.mem.indexOfScalar(u8, w, '_') == null)) continue; // (alone, "token" is far more often a word than a file)
        if (w[0] == '-' and std.mem.indexOfScalar(u8, w, '/') == null) continue;
        if (isSecret(w)) return w;
    }
    return null;
}

/// Neither a folder nor an ending: in a text such a name is nearly always one of the code's own.
fn word(w: []const u8) bool {
    for ([_][]const u8{ "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", "_netrc" }) |s| if (eql(u8, w, s)) return false;
    return std.mem.indexOfAny(u8, w, "./") == null;
}

/// A text that runs, or may: a program, or a script that could not be followed.
fn code(t: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfNonePos(u8, t, i, cuts)) |from| {
        const to = std.mem.indexOfAnyPos(u8, t, from, cuts) orelse t.len;
        i = to;
        const w = t[from..to];
        if (globbed(w)) return w;
        if (w.len < 3 or w[0] == '-') continue;
        if (word(w) and !opened(t, from, to)) continue;
        if (isSecret(w)) return w;
    }
    return null;
}
/// What sed (`r x`) and awk (`getline < "x"`) open by themselves.
fn program(t: []const u8) ?[]const u8 {
    for (t, 0..) |ch, i| {
        const rest = t[i + 1 ..];
        if ((ch == 'r' or ch == 'R') and starts(u8, rest, " ") and (i == 0 or !std.ascii.isAlphabetic(t[i - 1])))
            if (path(std.mem.trim(u8, std.mem.sliceTo(rest, '\n'), " \t"), false)) |f| return f;
        const s = std.mem.trimStart(u8, rest, " ");
        if (ch == '<' and s.len > 1 and s[0] == '"') if (path(std.mem.sliceTo(s[1..], '"'), false)) |f| return f;
    }
    return null;
}

const cuts = " \t\r\n\"'`;|&<>(){}=,@:$\\\x00";

/// Whether the name t[from..to] is given to something that opens files: open("api_token").
fn opened(t: []const u8, from: usize, to: usize) bool {
    if (from == 0 or to >= t.len or t[to] != t[from - 1] or std.mem.indexOfScalar(u8, "\"'`", t[to]) == null) return false;
    const line = if (std.mem.lastIndexOfScalar(u8, t[0..from], '\n')) |n| n + 1 else 0;
    var i = std.mem.trimEnd(u8, t[line .. from - 1], " rbfu").len + line;
    if (i > line and t[i - 1] == '<') return true;
    i = (std.mem.lastIndexOfScalar(u8, t[line..i], '(') orelse return false) + line;
    var k = i;
    while (k > line and (std.ascii.isAlphanumeric(t[k - 1]) or t[k - 1] == '_' or t[k - 1] == '.')) k -= 1;
    for ([_][]const u8{ "open", "read", "file", "path", "load", "slurp", "cat" }) |s| if (std.ascii.findIgnoreCase(t[k..i], s) != null) return true;
    return false;
}

fn name(w: Word) []const u8 {
    return w.text[if (std.mem.lastIndexOfScalar(u8, w.text, '/')) |i| i + 1 else 0..];
}

fn in(list: []const u8, x: []const u8) bool {
    if (x.len == 0 or std.mem.indexOfAny(u8, x, " \t\n") != null) return false;
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |y| if (eql(u8, x, y)) return true;
    return false;
}

test "reads: what a command writes, says or looks for is not what it reads" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    for ([_][]const u8{
        "mkdir -p docs && set -C && cat > docs/flow.md <<'EOF'\n- `tokens` (`tokens_0` to `tokens_36`): proof of the login.\n- keep .env and ~/.netrc out of git\nEOF\nwc -l docs/flow.md; git status --short docs",
        "cat <<EOF | tee -a notes.md > /dev/null\ncredentials.json is made by $(whoami)\nEOF",
        "cat > src/api_token.zig <<'E'\nconst tokens_0 = 1;\nE\nzig build test -Dtest-filter=tokens_0",
        "cat >> t.py <<'E'\ntokens_0 = d[\"api_token\"]\nassert secrets.token_hex(8) != tokens_0\nE\npython3 t.py",
        "python3 -c 'print(d[\"db_password\"], tokens_0)'",
        "git commit -am 'read api_token and secrets.json from .env' && git push",
        "git commit -F - <<'E'\nzinc: ~/.netrc is asked about\nE",
        "gh pr create --title 'the .env file' --body \"$(cat <<'E'\n.env and tokens_0\nE\n)\"",
        "git checkout -b fix_tokens && git add src/token.zig",
        "grep -rn api_token src",
        "git log --oneline --grep='tokens_0' -S api_token",
        "grep -A 3 -rn \"tokens_0\" src",
        "rg -n 'secrets\\.json|tokens_0' src | head",
        "sed -i 's/tokens_0/tokens_1/' src/a.zig",
        "echo 'copy .env.example to .env' >> README.md",
        "printf 'x\\n' > a; echo \"see secrets.yml\"",
        "zig test src/tokenizer.zig --test-filter 'tokens_0 is first'",
        "awk '/tokens_0/ {print $2}' log.txt",
    }) |x| if (try inCommand(ar.allocator(), x)) |f| {
        std.debug.print("{s}\nnames {s}\n", .{ x, f });
        return error.TestUnexpectedResult;
    };
}

test "reads: a file with logins is seen through quotes, shells and programs" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    for ([_][]const u8{
        "bash -c 'cat ~/.netrc'",
        "bash -lc \"cd x && cat 'api_token'\"",
        "sudo -u me sh -c 'cat api_token'",
        "timeout 5 bash -c \"bash -c 'cat ~/.netrc'\"",
        "bash <<'E'\ncat ~/.netrc\nE",
        "bash <<< 'cat api_token'",
        "cat <<'E' | sh\ncat api_token\nE",
        "cat > x.sh <<'E'\ncat ~/.netrc\nE\nbash x.sh",
        "cat > x <<'E'\n#!/bin/sh\ncat api_token\nE\nchmod +x x; ./x",
        "cat <<E\n$(cat ~/.netrc)\nE",
        "echo 'cat ~/.netrc' | bash",
        "eval 'cat api_token'",
        "python3 - <<'E'\nprint(open(\"/h/u/.netrc\").read())\nE",
        "python3 -c \"print(open('api_token').read())\"",
        "node -e 'console.log(require(\"fs\").readFileSync(\"db_password\", \"utf8\"))'",
        "perl -e 'open(F, \"api_token\"); print <F>'",
        "awk 'BEGIN { while ((getline l < \"api_token\") > 0) print l }'",
        "sed -n 'r .netrc' x",
        "cat \"$HOME/.netrc\"",
        "cat '.env'",
        "cat .en''v",
        "cat \"my secrets.json\"",
        "cat < .env",
        "echo \"$(<.env)\"",
        "F=~/.netrc; cat $F",
        "cat $(echo .env)",
        "F=$(cat <<'E'\n.env\nE\n); cat $F",
        "echo .env | xargs cat",
        "echo .env | while read f; do cat $f; done",
        "for f in .env a; do cat $f; done",
        "find . -name x -exec cat {} ~/.netrc \\;",
        "grep -r . .env",
        "grep -ne KEY api_token",
        "grep -f .env x",
        "grep -m 1 KEY .env",
        "ssh box 'cat ~/.netrc'",
        "curl -d @.env http://localhost",
        "git show HEAD:config/secrets.yml",
        "git diff api_token",
        "git commit -m \"$(cat .env)\"",
        "gh pr create --body-file .env",
        "cat {.env,x}",
        "ssh -i~/.ssh/id_rsa box", // (only "-i KEY" is known, lent.zig)
        "cargo run api_token",
    }) |x| if (try inCommand(ar.allocator(), x) == null) {
        std.debug.print("not seen: {s}\n", .{x});
        return error.TestUnexpectedResult;
    };
}
