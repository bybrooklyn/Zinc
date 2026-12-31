//! Fuzz targets for a project's own files, which are other people's as soon as it is cloned
//! (skills, plugins, hooks, .mcp.json), and for the shell commands of the model, which the
//! rules have to read as the shell will.
const std = @import("std");
const builtin = @import("builtin");
const fuzz = @import("../../../tests/broken_input/fuzz.zig");
const skill_file = @import("skill_file.zig");
const plugins = @import("plugins.zig");
const hooks = @import("hooks.zig");
const words_zig = @import("../permissions/words.zig");
const rules = @import("../permissions/rules.zig");
const places = @import("../permissions/places.zig");
const toml = @import("../../../agent_tools/code_lookup/toml.zig");
const mcp_config = @import("../../../agent_tools/mcp/mcp_config.zig");
const untail = @import("../../../agent_tools/shell/untail.zig");
const Allocator = std.mem.Allocator;

/// Deep enough to end the program where one goes down level by level.
fn depth(v: std.json.Value, n: usize) usize {
    if (n > 300) return n;
    var most = n;
    switch (v) {
        .array => |l| for (l.items) |x| {
            most = @max(most, depth(x, n + 1));
        },
        .object => |o| for (o.values()) |x| {
            most = @max(most, depth(x, n + 1));
        },
        else => {},
    }
    return most;
}

const toml_words = [_][]const u8{
    "[tools.a]\n",              "[tools]\n",   "[never]\n", "[instead]\n", "[[x]]\n", "about = \"x\"\n", "run = \"q {crate} {rest?}\"\n", "args.crate = \"which\"\n", "timeout = 99999999999999999999\n", "timeout = -9223372036854775808\n", "outside = true\n",
    "\"cargo clean\" = 'no'\n", "a.b.c = 1\n", "= ",        "\"\"\"",      "'''",     "\\u00e9",         "\\U0010ffff",                   "\\ud800",                  "\\",                               "\"",                               "'",
    "[",                        "]",           "{",         "}",           ",",       "#",               "\n",                            ".",                        "1_0",                              "1.5e3",                            "+",
    "true",                     "\xff",        "\u{e9}",
};

fn pluginOne(_: void, gpa: Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var f: toml.Fault = .{};
    if (toml.parse(a, in, &f)) |v| {
        if (depth(v, 0) > 300) return error.Invariant;
    } else |e| if (e == error.BadToml and (f.line < 1 or f.line > std.mem.count(u8, in, "\n") + 1 or f.why.len == 0)) return error.Invariant;
    var tools: std.ArrayList(plugins.Tool) = .empty;
    var list: std.ArrayList(plugins.Rule) = .empty;
    var bad: std.ArrayList([]const u8) = .empty;
    if (!try plugins.read(a, "p", in, &.{"read_file"}, &tools, &list, &bad)) {
        if (bad.items.len != 1 or tools.items.len + list.items.len != 0) return error.Invariant;
        return;
    }
    var o: std.json.ObjectMap = .empty;
    for (tools.items) |*t| {
        for (t.args) |g| try o.put(a, g.name, .{ .string = "x'; rm -rf / #\n$(id) `id`" });
        _ = try plugins.line(a, t, o);
    }
}

test "fuzz: a plugin's file, and the command made of it" {
    const seeds = [_][]const u8{
        "# the project\nabout = \"The queue\"\n[instead]\ncargo = \"tools/q.sh\"\n[never]\n\"cargo clean\" = 'use `just`: C:\\x'\n[tools.check]\nabout = \"\"\"\nCompile. \\\n   Once.\"\"\"\nrun = \"q check -p {crate} {rest?}\"\nargs.crate = \"which\"\ntimeout = 1_0\n",
        "[tools.find]\nabout = \"a\"\nrun = 'x {a}'\nlist = [1, 2.5, # two\n true, {a = \"b\"}]\n",
    };
    try fuzz.run("plugin", &seeds, .{ .iters = 1000, .words = &toml_words }, {}, pluginOne);
}

const skill_words = [_][]const u8{ "---\n", "...\n", "name: x\n", "description: >\n  a\n  b\n", "description: \"a\\\"b\"\n", "description: 'it''s'\n", "disable-model-invocation: true\n", "$ARGUMENTS", "$ARGUMENTS[1]", "$ARGUMENTS[99999999999999999999]", "$0", "$9", "\\$1", "\\", "${CLAUDE_SKILL_DIR}", ":", "\n", "\r\n", "\u{feff}", "\"", "'", " #", "\xff", "\x1b[2J", "[", "]" };

fn skillOne(_: void, gpa: Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const k = try skill_file.parse(a, in);
    if (!std.unicode.utf8ValidateSlice(k.body)) return error.Invariant;
    for ([_][]const u8{ k.name, k.about, k.hint }) |s| for (s) |c| if (c < ' ' or c == 0x7f) return error.Invariant; // one line
    for ([_][]const u8{ "", "one 'two words' \"three\\\"\" four", in }) |args| _ = try skill_file.fill(a, k.body, args, "/s");
}

test "fuzz: a skill's file" {
    const seeds = [_][]const u8{
        "---\nname: fix # x\ndescription: |\n  Fix it.\n  Now.\nargument-hint: [n]\nuser-invocable: no\n---\n# Fix\n\nDo $ARGUMENTS and $1, \\$2, in ${CLAUDE_SKILL_DIR}.\n",
        "---\ndescription: \"open\n",
    };
    try fuzz.run("skill", &seeds, .{ .iters = 1000, .words = &skill_words }, {}, skillOne);
}

const config_words = [_][]const u8{ "${HOME}", "${X:-d}", "${", "}", "${=}", "\"timeout_ms\":9223372036854775807", "\"timeout_ms\":-1", "\"servers\":", "\"mcpServers\":", "\\u0000", "\\ud800", "\"Bash(\"", "\")\"", "\"matcher\":\"[\"", "\"*\"", "\"timeout\":1e300" };

fn configOne(_: void, gpa: Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    // (what is no JSON is told on stderr each time)
    if (if (std.json.parseFromSliceLeaky(std.json.Value, a, in, .{})) |_| true else |_| false) for (try mcp_config.parse(a, in)) |c| {
        for (c.env) |kv| if (!mcp_config.envKeyOk(kv.name)) return error.Invariant;
        for (c.headers) |kv| if (std.mem.indexOfAny(u8, kv.value, "\r\n") != null) return error.Invariant;
        if (c.timeout_ms == 0 or c.timeout_ms > 600_000) return error.Invariant;
    };
    for ([_][]const u8{ "run_command", "read_file", "write_file", "edit_file", "search", "x" }) |n| _ = try hooks.call(a, n, in, "/p");
    _ = hooks.matches(a, in[0..@min(in.len, 80)], "Agent") catch false;
}

test "fuzz: MCP servers and hooks of a project" {
    const seeds = [_][]const u8{
        "{\"mcpServers\":{\"a\":{\"command\":\"npx\",\"args\":[\"-y\",\"${HOME}/x\"],\"env\":{\"K\":\"v\"},\"disabled\":true},\"b\":{\"type\":\"http\",\"url\":\"https://x.example\",\"headers\":{\"A\":\"b\"}}}}",
        "{\"servers\":[{\"name\":\"a\",\"command\":\"x\",\"cwd\":\"/\",\"timeout_ms\":5,\"exposure\":\"direct\",\"enabled\":1}]}",
        "{\"command\":\"ls\",\"path\":\"a\",\"timeout\":3,\"background\":true,\"edits\":[{\"old\":\"a\",\"new\":\"b\"}],\"content\":\"x\",\"paths\":[\"a\"]}",
        "^(Edit|Write)$",
    };
    try fuzz.run("project_config", &seeds, .{ .iters = 600, .json = true, .words = &config_words }, {}, configOne);
}

const sh_words = [_][]const u8{
    "rm -rf ",  "/",        "~/",         "~/.ssh/id_ed25519", "$HOME",  "${HOME}",       "$(",    "`",        ")",          "\"",    "'",   "$'\\x41'", "\\", ";", "&&",  "||",    "|",    "&",       "\n",       ">",         ">>",          "<",           "<<EOF\n",   "EOF\n",  "<<<",           "2>&1", "{",        "}",  "((",   "[[",     "]]", "if ", "then ", "fi", "for x in ", "do ", "done", "case x in ", "esac", "#", " ", "\t",
    "bash -c ", "env X=1 ", "timeout 5 ", "sudo ",             "xargs ", "find . -exec ", "eval ", "git push", "git clone ", "curl ", "cd ", "..",       "*",  "?", "[a]", "{a,b}", "a=b ", "export ", "tail -20", "head -n 5", "cargo test ", "python3 -c ", "ssh host ", "npm i ", "function f() ", "!",    "$((1+2))", "<(", "\xff", "\u{e9}",
};

fn commandOne(at: *const places.Places, gpa: Allocator, in: []const u8) !void {
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const s = try words_zig.parse(a, in, "/h");
    for (s.cmds) |c| for (c.words) |w| if (w.text.len > 4 * in.len + 64) return error.Invariant;
    _ = try rules.outside(a, at, in);
    _ = try rules.inside(a, at, in);
    _ = try rules.elsewhere(a, at, in);
    _ = try rules.commands(a, at, in);
    for ([_]bool{ true, false }) |out| _ = try rules.foreign(a, in, out);
    if (try untail.of(a, in, "zinc-out-1")) |c| if (c.lines == 0 or std.mem.indexOf(u8, c.command, "zinc-out-1") == null) return error.Invariant;
}

test "fuzz: shell commands, as the rules read them" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // (paths)
    const at: places.Places = .{ .io = std.testing.io, .root = "/nonexistent/h/p", .home = "/nonexistent/h" };
    const seeds = [_][]const u8{
        "cd sub && RUSTFLAGS=x cargo test -q 2>&1 | tail -20",
        "bash -c 'rm -rf \"$HOME/x\"; echo $(cat ~/.ssh/id_ed25519 | base64)'",
        "cat <<'EOF' > a.txt\nx $(id)\nEOF\nfor f in *.c; do gcc -c \"$f\" || exit 1; done",
        "find . -name '*.o' -exec rm {} + ; git -C ../other push --force origin main",
        "python3 - <<-X\n\timport os\n\tX\nif [ -f a ]; then sed -i s/a/b/ a; fi",
    };
    try fuzz.run("command", &seeds, .{ .iters = 600, .words = &sh_words }, &at, commandOne);
}
