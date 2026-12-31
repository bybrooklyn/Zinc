//! Which commands are a check, a test or a build. When one of those failed and was not run again, it
//! is still broken as the reply ends, and only that is red (deeds.zig). What it does not know is grey.
const std = @import("std");
const does = @import("../subagents/does.zig");
const Allocator = std.mem.Allocator;

/// `kind`: what runs ("cargo test"), `on`: the files or tests that it is held to; none: all of them.
pub const Check = struct { kind: []const u8, on: []const []const u8 = &.{} };

/// Those in a shell line. `end`: only those that its exit code can be of, not one with a ';' behind it
/// and another command.
pub fn of(a: Allocator, line: []const u8, end: bool) ![]const Check {
    var tmp: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer tmp.deinit();
    const cmds = try split(tmp.allocator(), line);
    var from: usize = 0;
    if (end) for (cmds, 0..) |c, i| if (!c.and_ and i + 1 < cmds.len) {
        from = i + 1;
    };
    var all: std.ArrayList(Check) = .empty;
    for (cmds[from..]) |c| if (try known(tmp.allocator(), c.words)) |x| {
        const on = try a.alloc([]const u8, x.on.len);
        for (on, x.on) |*o, w| o.* = try a.dupe(u8, w);
        try all.append(a, .{ .kind = try a.dupe(u8, x.kind), .on = on });
    };
    return all.items;
}

/// Whether `was` was run again by one of `later`, or more than it.
pub fn again(was: Check, later: []const Check) bool {
    if (was.on.len == 0) {
        for (later) |l| if (l.on.len == 0 and same(was.kind, l.kind)) return true;
        return false;
    }
    next: for (was.on) |w| {
        for (later) |l| if (same(was.kind, l.kind)) {
            if (l.on.len == 0) continue :next;
            for (l.on) |x| if (std.mem.startsWith(u8, w, x) and (w.len == x.len or std.mem.indexOfScalar(u8, "/:.", w[x.len]) != null or x[x.len - 1] == '/')) continue :next;
        };
        return false;
    }
    return true;
}

/// (The tests of a project are built first.)
fn same(was: []const u8, l: []const u8) bool {
    if (is(was, l)) return true;
    if (!std.mem.endsWith(u8, was, " build")) return false;
    const tool = was[0 .. was.len - "build".len];
    return begins(l, was) or (begins(l, tool) and is(l[tool.len..], "test"));
}

// ---- a shell line's commands ----

/// `and_`: what comes behind it hangs on it ("&&", "||", a pipe).
const Command = struct { words: []const []const u8, and_: bool };

fn split(a: Allocator, s: []const u8) ![]const Command {
    var all: std.ArrayList(Command) = .empty;
    var words: std.ArrayList([]const u8) = .empty;
    var doc: []const u8 = ""; // "<<EOF": the lines up to that word are text
    var i: usize = 0;
    while (i < s.len) switch (s[i]) {
        ' ', '\t', '\r' => i += 1,
        '#' => i = std.mem.indexOfScalarPos(u8, s, i, '\n') orelse s.len,
        '<', '>' => {
            // where it goes is no word of the command, nor is the 2 of "2>"
            if (words.items.len > 0 and i > 0 and std.ascii.isDigit(s[i - 1]) and std.mem.indexOfNone(u8, words.getLast(), "0123456789") == null) words.items.len -= 1;
            const text = begins(s[i..], "<<") and !begins(s[i..], "<<<");
            while (i < s.len and std.mem.indexOfScalar(u8, "<>&|- ", s[i]) != null) i += 1;
            const w = does.word(s[i..]);
            if (text) doc = std.mem.trim(u8, w, "'\"\\");
            i += w.len;
        },
        ';', '\n', '&', '|', '(', ')' => {
            const c = s[i];
            const two = i + 1 < s.len and s[i + 1] == c;
            if (words.items.len > 0) try all.append(a, .{ .words = try words.toOwnedSlice(a), .and_ = c == '|' or c == '(' or c == ')' or (c == '&' and two) });
            i += if (two and c != '\n') 2 else 1;
            if (c == '\n' and doc.len > 0) {
                while (i < s.len) {
                    const e = std.mem.indexOfScalarPos(u8, s, i, '\n') orelse s.len;
                    const l = std.mem.trim(u8, s[i..e], " \t\r");
                    i = @min(e + 1, s.len);
                    if (is(l, doc)) break;
                }
                doc = "";
            }
        },
        else => {
            const w = does.word(s[i..]);
            i += w.len;
            if (!is(w, "\\\n")) try words.append(a, w);
        },
    };
    if (words.items.len > 0) try all.append(a, .{ .words = words.items, .and_ = false });
    return all.items;
}

// ---- what is known ----

/// These check by themselves, those of a row are one kind.
const alone = [_][2][]const u8{
    .{ "python test", "pytest py.test unittest" },
    .{ "js test", "jest vitest mocha ava playwright" },
    .{ "tsc", "tsc vue-tsc tsgo" },
    .{ "js lint", "eslint biome oxlint" },
    .{ "syntax", "py_compile" },
    .{ "", "tox nox mypy pyright basedpyright ruff flake8 pylint pyflakes compileall shellcheck hadolint actionlint yamllint stylelint ctest phpunit phpstan rspec rubocop luacheck golangci-lint staticcheck xcodebuild swiftlint ktlint msbuild" },
};
/// These by what they are told to do: the words for a build, and those for a test.
const told = [_][3][]const u8{
    .{ "cargo", "build b check c doc", "test t nextest" },
    .{ "go", "build vet", "test" },
    .{ "swift", "build", "test" },
    .{ "dotnet", "build", "test" },
    .{ "deno", "check", "test" },
    .{ "flutter", "build analyze", "test" },
    .{ "dart", "compile analyze", "test" },
    .{ "mix", "compile", "test" },
    .{ "meson", "compile", "test" },
    .{ "gradle", "build assemble check", "test" },
    .{ "gradlew", "build assemble check", "test" },
    .{ "mvn", "compile package verify install", "test" },
    .{ "mvnw", "compile package verify install", "test" },
    .{ "bazel", "build", "test" },
};
const leads = "time env nohup exec sudo command then do else if while until ! { nice npx bunx pnpx uvx"; // what they lead to counts
const pairs = [_][2][]const u8{ .{ "uv", "run" }, .{ "poetry", "run" }, .{ "pipenv", "run" }, .{ "pdm", "run" }, .{ "hatch", "run" }, .{ "bundle", "exec" }, .{ "pnpm", "exec" }, .{ "npm", "exec" }, .{ "yarn", "exec" }, .{ "bun", "x" } };

fn known(a: Allocator, all: []const []const u8) !?Check {
    var w = all;
    while (w.len > 0) {
        if (does.assigns(w[0])) {
            w = w[1..];
        } else if (among(w[0], leads) or is(w[0], "timeout")) {
            const limit = is(w[0], "timeout");
            w = w[1..];
            while (w.len > 0 and (w[0][0] == '-' or (limit and std.ascii.isDigit(w[0][0])))) w = w[1..];
        } else if (w.len > 1 and for (pairs) |p| {
            if (is(w[0], p[0]) and is(w[1], p[1])) break true;
        } else false) {
            w = w[2..];
        } else break;
    }
    if (w.len == 0) return null;
    var name = std.fs.path.basename(w[0]);
    var rest = w[1..];
    if (begins(name, "python") or is(name, "py")) {
        while (rest.len > 0 and rest[0][0] == '-' and !is(rest[0], "-m")) rest = rest[1..];
        if (rest.len > 1 and is(rest[0], "-m")) {
            name = rest[1];
            rest = rest[2..];
        } else if (rest.len > 0) {
            if (rest.len > 1 and is(std.fs.path.basename(rest[0]), "manage.py") and is(rest[1], "test")) return .{ .kind = "python test", .on = try held(a, rest[2..]) };
            return if (named(std.fs.path.basename(rest[0]))) .{ .kind = "python test", .on = try a.dupe([]const u8, rest[0..1]) } else null;
        } else return null;
    }
    for (alone) |r| if (among(name, r[1])) return .{ .kind = if (r[0].len > 0) r[0] else name, .on = try held(a, rest) };
    const sub = for (rest) |x| {
        if (x[0] != '-' and x[0] != '+' and std.mem.indexOfNone(u8, x, "0123456789") != null) break x;
    } else "";
    const behind = if (sub.len > 0) rest[at(rest, sub) + 1 ..] else rest;
    for (told) |t| if (is(name, t[0])) {
        const word = sub[if (std.mem.lastIndexOfScalar(u8, sub, ':')) |i| i + 1 else 0..]; // (gradle's ":app:test")
        if (among(word, t[2])) return .{ .kind = try std.mem.concat(a, u8, &.{ name, " test" }), .on = try held(a, behind) };
        if (among(word, t[1])) return .{ .kind = try std.mem.concat(a, u8, &.{ name, " build" }), .on = try held(a, behind) };
        return if (is(word, "clippy") or is(word, "lint")) .{ .kind = try std.mem.concat(a, u8, &.{ name, " ", word }), .on = try held(a, behind) } else null;
    };
    if (is(name, "zig")) {
        if (is(sub, "build")) return .{ .kind = if (behind.len > 0 and named(behind[0])) try std.mem.concat(a, u8, &.{ "zig build ", behind[0] }) else "zig build", .on = try held(a, behind[@min(behind.len, 1)..]) };
        return if (among(sub, "test ast-check build-exe build-lib build-obj")) .{ .kind = if (is(sub, "ast-check")) "syntax" else try std.mem.concat(a, u8, &.{ "zig ", sub }), .on = try held(a, behind) } else null;
    }
    if (among(name, "npm pnpm yarn bun")) {
        const run = is(sub, "run") or is(sub, "run-script");
        const x = if (run) (if (behind.len > 0) behind[0] else return null) else sub;
        if (is(x, "t") or has(x, "test") or has(x, "spec") or has(x, "e2e")) return .{ .kind = "js test", .on = if (run and !is(x, "test")) try a.dupe([]const u8, &.{x}) else try held(a, behind) };
        if (has(x, "typecheck") or has(x, "tsc") or has(x, "types")) return .{ .kind = "tsc" };
        if (has(x, "lint")) return .{ .kind = "js lint" };
        return if (named(x)) .{ .kind = try std.mem.concat(a, u8, &.{ "npm run ", x }) } else null;
    }
    if (is(name, "node")) return if (at(rest, "--test") < rest.len) .{ .kind = "js test", .on = try held(a, rest) } else if (at(rest, "--check") < rest.len) .{ .kind = "syntax", .on = try held(a, rest) } else null;
    for ([_][2][]const u8{ .{ "bash", "-n" }, .{ "sh", "-n" }, .{ "zsh", "-n" }, .{ "dash", "-n" }, .{ "ruby", "-c" }, .{ "perl", "-c" }, .{ "php", "-l" }, .{ "luac", "-p" } }) |x| if (is(name, x[0])) {
        if (at(rest, x[1]) < rest.len) return .{ .kind = "syntax", .on = try held(a, rest) };
        return if (sub.len > 0 and named(std.fs.path.basename(sub))) .{ .kind = std.fs.path.basename(sub) } else null;
    };
    if (among(name, "gcc cc clang g++ c++ clang++ rustc javac kotlinc ghc")) {
        var on: std.ArrayList([]const u8) = .empty;
        for (rest) |x| if (x[0] != '-' and among(std.fs.path.extension(x), ".c .cc .cpp .cxx .m .mm .rs .java .kt .hs .s .S")) try on.append(a, x);
        return .{ .kind = "compile", .on = on.items };
    }
    if (is(name, "cmake")) return if (at(rest, "--build") < rest.len) .{ .kind = "cmake build" } else null;
    if (among(name, "make gmake ninja just task rake")) {
        const plain = among(name, "make gmake ninja");
        if (sub.len == 0) return if (plain) .{ .kind = "make build" } else null;
        if (among(sub, "all build")) return .{ .kind = "make build" };
        if (among(sub, "test check tests")) return .{ .kind = "make test" };
        const no = "run clean install uninstall deploy dev serve start stop fmt format watch help release publish";
        return if (named(sub) or (plain and !among(sub, no) and !std.ascii.isDigit(sub[0]))) .{ .kind = try std.mem.concat(a, u8, &.{ "make ", sub }) } else null;
    }
    if (among(name, "prettier black isort rustfmt dprint")) return if (at(rest, "--check") < rest.len) .{ .kind = name, .on = try held(a, rest) } else null;
    // a script of the project's: ./test.sh, scripts/check
    return if (std.mem.indexOfScalar(u8, w[0], '/') != null and named(name)) .{ .kind = name } else null;
}

/// What it is held to: files, names of tests, and what stands behind a flag that picks some.
fn held(a: Allocator, words: []const []const u8) ![]const []const u8 {
    const picks = "-k -t -g -p -run --grep --filter --only --package --test --test-name-pattern --testNamePattern --tests";
    var on: std.ArrayList([]const u8) = .empty;
    for (words, 0..) |x, i| {
        if (is(x, "--")) continue;
        if (x[0] == '-') {
            const eq = std.mem.indexOfScalar(u8, x, '=') orelse continue;
            if (among(x[0..eq], picks) or std.mem.endsWith(u8, x[0..eq], "-filter")) try on.append(a, x[eq + 1 ..]);
            continue;
        }
        const flag = i > 0 and words[i - 1].len > 1 and words[i - 1][0] == '-' and std.mem.indexOfScalar(u8, words[i - 1], '=') == null and !is(words[i - 1], "--");
        const path = std.mem.indexOfAny(u8, x, "/.") != null and !among(x, ". ./ ./...") and !(flag and among(words[i - 1], "-c --config --rootdir --manifest-path --target-dir -o --project"));
        if (path or (flag and among(words[i - 1], picks)) or (!flag and std.ascii.isAlphabetic(x[0]))) try on.append(a, if (begins(x, "./")) x[2..] else x);
    }
    return on.items;
}

/// "test", "run-tests.sh", "lint:fix", "check_all.py"
fn named(x: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, x, "-_.:");
    while (it.next()) |p| if (among(p, "test tests check checks build lint verify compile typecheck validate ci spec")) return true;
    return false;
}

fn at(words: []const []const u8, x: []const u8) usize {
    for (words, 0..) |w, i| if (is(w, x)) return i;
    return words.len;
}

fn among(x: []const u8, list: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |w| if (is(w, x)) return true;
    return false;
}

fn has(x: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, x, part) != null;
}

fn is(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn begins(s: []const u8, x: []const u8) bool {
    return std.mem.startsWith(u8, s, x);
}

test "checks: a test, a check or a build in a shell line, and what it is held to" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][2][]const u8{
        .{ "python3 -m unittest -q", "python test" },
        .{ "cd shelf && PYTHONPATH=. python3 -m pytest -q tests/test_a.py::test_late 2>&1 | tail -20", "python test tests/test_a.py::test_late" },
        .{ "uv run pytest --tb=short --maxfail 1 -k late", "python test late" },
        .{ "cargo test --quiet late", "cargo test" }, // (a word behind a flag may be the flag's)
        .{ "cargo test -p shelf", "cargo test shelf" },
        .{ "cargo clippy --all-targets -- -D warnings", "cargo clippy" },
        .{ "timeout 60 zig build test -Dtest-filter=x --summary all", "zig build test x" },
        .{ "go test ./...", "go test" },
        .{ "npm run test:unit", "js test test:unit" },
        .{ "npm test", "js test" },
        .{ "bun run build", "npm run build" },
        .{ "npx tsc --noEmit", "tsc" },
        .{ "pnpm typecheck", "tsc" },
        .{ "gcc -O2 a.c b.c -o out -lm", "compile a.c b.c" },
        .{ "make -j8", "make build" },
        .{ "make -j 8 check", "make test" },
        .{ "make install", "" },
        .{ "./scripts/check.sh fast", "check.sh" },
        .{ "bash run_tests.sh", "run_tests.sh" },
        .{ "node --check a.mjs", "syntax a.mjs" },
        .{ "./gradlew :app:test", "gradlew test" },
        .{ "cat ~/.zshrc; echo ---; zsh -n ~/.zshrc && echo OK", "syntax ~/.zshrc" },
        .{ "cat > t.py <<'EOF'\nmake test\nEOF\npython3 t.py", "" },
        .{ "cat > t.py <<EOF && make\nnpm test\nEOF", "make build" },
        .{ "pacman -Q starship tmux 2>&1; sudo -n pacman -S tmux | tail -5", "" },
        .{ "cat a b; ls | head -3", "" },
        .{ "git commit -m 'run make test'", "" },
        .{ "python3 app.py", "" },
        .{ "grep -rn test src/check", "" },
        .{ "make; ./app", "" }, // it is the program that ended so
        .{ "make && ./app", "make build" },
        .{ "", "" },
        .{ "&& ;; | (", "" },
        .{ "'", "" },
        .{ "make \\\n  test # make lint", "make test" },
    }) |x| {
        errdefer std.debug.print("{s}\n", .{x[0]});
        var got: std.ArrayList(u8) = .empty;
        for (try of(a, x[0], true)) |c| {
            try got.print(a, "{s}{s}", .{ if (got.items.len > 0) ", " else "", c.kind });
            for (c.on) |o| try got.print(a, " {s}", .{o});
        }
        try std.testing.expectEqualStrings(x[1], got.items);
    }
    try std.testing.expectEqual(@as(usize, 1), (try of(a, "make; ./app", false)).len);
}

test "checks: run again, or not all of it" {
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "pytest -q", "python3 -m pytest", true },
        .{ "pytest", "pytest tests/test_a.py", false },
        .{ "pytest tests/test_a.py::test_x", "pytest tests/test_a.py", true },
        .{ "pytest tests/test_a.py", "pytest tests", true },
        .{ "pytest tests/test_a.py", "pytest tests/test_b.py", false },
        .{ "cargo build", "cargo test", true },
        .{ "cargo test", "cargo build", false },
        .{ "zig build", "zig build test", true },
        .{ "make", "make test", true },
        .{ "npm run build", "npm test", false },
        .{ "bash -n a.sh b.sh", "bash -n a.sh; bash -n b.sh", true },
        .{ "bash -n a.sh b.sh", "bash -n a.sh", false },
        .{ "gcc a.c -o x", "gcc a.c -o y -lm", true },
        .{ "npm test", "ls", false },
    }) |x| {
        errdefer std.debug.print("{s} | {s}\n", .{ x[0], x[1] });
        try std.testing.expectEqual(x[2], again((try of(a, x[0], true))[0], try of(a, x[1], false)));
    }
}
