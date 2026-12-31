# python3 -I agent_set.py benchmarks/answer_quality/agent: writes tools.json and items.jsonl, the same on every run.
# Calls of a coding agent on small made-up projects. How often each tool comes, and what goes
# wrong (a path that is not there, a quote or backslash copied wrongly, two changes in one
# call), follows Zinc's own runs of its test tasks; every name, file and text here is invented.
import json, random, re, sys

out = sys.argv[1]
S, I = {"type": "string"}, {"type": "integer"}
EDIT = {"type": "object", "properties": {"old": S, "new": S, "until": S}, "required": ["old", "new"]}


def fn(name, desc, props, req=()):
    return {"type": "function", "function": {"name": name, "description": desc, "parameters": {"type": "object", "properties": props, "required": list(req)}}}


# the agent's own tools as they were when the set was made: a build is compared with another on the same words
TOOLS = [
    fn("read_file", "Read files, or list a folder. Several files go into paths, in one call. Lines go behind the name: src/a.zig:40-240.", {"path": S, "paths": {"type": "array", "items": S, "description": '["src/a.zig", "src/b.zig:40-240"]'}}),
    fn("edit_file", "Replace text in a file. old must stand in the file once, copied exactly with its indentation: keep it short. For a long block give its first lines as old and its last lines as until: all between goes too. Several changes to one file: edits, a list of {old, new, until}, all or none.",
       {"path": S, "old": S, "new": S, "until": {"type": "string", "description": "the block's last lines, once after old"}, "edits": {"type": "array", "items": EDIT}}, ["path"]),
    fn("write_file", "Create a file, or replace all of one you have read. To change a file use edit_file.", {"path": S, "content": S}, ["path", "content"]),
    fn("search", "Find text in the project's files by regex, with file and line, or with only glob list files by name. Use it instead of grep, find and ls.", {"pattern": S, "path": {"type": "string", "description": "folder or file"}, "glob": {"type": "string", "description": "*.zig"}, "around": {"type": "integer", "description": "lines to show before and after each hit, 0 if not given"}}),
    fn("run_command", "Run a command in the project's folder and return what it prints. For tests, builds and git.", {"command": S, "timeout": {"type": "integer", "description": "seconds, 120 if not given"}, "background": {"type": "boolean"}}, ["command"]),
    fn("background", "Wait for a command that runs in the background, or stop it.", {"job": I, "do": {"type": "string", "enum": ["wait", "stop"]}, "timeout": {"type": "integer", "description": "seconds to wait, 600 if not given"}}, ["job"]),
]

items = []


def add(kind, user, steps=(), answer=(), file=None, tools=None):  # tools: only these, else all
    n = sum(i["id"].startswith(kind + "/") for i in items)
    x = {"id": f"{kind}/{n}", "user": user}
    if any(i["user"] == user and not file for i in items):
        return
    if tools:
        x["tools"] = tools
    if steps:
        x["steps"] = [{"tool": t, "args": a, "result": r} for t, a, r in steps]
    if answer:
        x["answer"] = list(answer)
    if file:
        x["file"] = dict(zip(("path", "text", "after"), file))
    items.append(x)


R = random.Random("agent/1")
NOUN = "ledger parcel beacon harbor lantern orchard quarry ferry turbine almanac cellar meadow signal thicket anchor kettle pigment gravel tunnel compass".split()
VERB = "merge split render flush encode resolve collect trim stamp route rotate settle".split()
WORD = "Zürich naïve façade Łódź coöperate Málaga smörgås".split()
_seen = set()


def name(sep="_"):
    while True:
        n = R.choice(VERB) + sep + R.choice(NOUN)
        if n not in _seen:
            _seen.add(n)
            return n
        if len(_seen) > 200:
            _seen.clear()


def camel(s):
    a, *b = s.split("_")
    return a + "".join(x.title() for x in b)


# --- files: each returns path, text, and the changes that can be asked for (request, function on the text)
def once(old, new):
    def f(t):
        assert t.count(old) == 1, (old, t)
        return t.replace(old, new)
    return f


def everywhere(old, new):
    return lambda t: re.sub(rf"\b{old}\b", new, t)


def py():
    f, g, n, k = name(), name(), R.randint(12, 90), R.choice(NOUN)
    w = R.choice(WORD)
    t = f'''import os
import re

{k.upper()}_LIMIT = {n}
STAMP = re.compile(r"^(\\d{{4}})-(\\d{{2}})\\s+\\[(\\w+)\\]")


def {f}(rows, strict=False):
    """Rows as (day, tag); a row that does not fit is left out, or an error if strict."""
    found = []
    for row in rows:
        m = STAMP.match(row)
        if m is None:
            if strict:
                raise ValueError(f"bad row: {{row!r}}, not like \\"2031-04 [ok]\\"")
            continue
        found.append((m.group(1) + "/" + m.group(2), m.group(3)))
    return found[:{k.upper()}_LIMIT]


def {g}(path, encoding="utf-8"):
    with open(os.path.expanduser(path), encoding=encoding) as f:
        rows = f.read().split("\\n")
    return {f}(rows) or ["{w}\\t0"]
'''
    b, c = n + R.randint(3, 40), name()
    return f"{R.choice(['src', 'lib', 'tools'])}/{k}.py", t, [
        (f"Set {k.upper()}_LIMIT to {b}.", once(f"_LIMIT = {n}", f"_LIMIT = {b}")),
        (f"Rename the function `{f}` to `{c}`, everywhere in this file.", everywhere(f, c)),
        ('The pattern must also take a day after the month: replace `(\\d{2})\\s+` with `(\\d{2})(?:-\\d{2})?\\s+`.', once(r"(\d{2})\s+", r"(\d{2})(?:-\d{2})?\s+")),
        ('Change the example in the error text from "2031-04 [ok]" to "2031-04-17 [ok]". Keep the backslashes before the quotes.', once('2031-04 [ok]', '2031-04-17 [ok]')),
        ("Add the line `import sys` right after `import re`.", once("import re\n", "import re\nimport sys\n")),
        (f'The last line of `{g}` returns "{w}\\t0" for an empty file. Let it return "{w}\\t-1" instead.', once(f"{w}\\t0", f"{w}\\t-1")),
        ("In the loop, strip the row before it is matched: `STAMP.match(row.strip())`.", once("STAMP.match(row)", "STAMP.match(row.strip())")),
        ("Delete the docstring line of the first function, nothing else.", once('    """Rows as (day, tag); a row that does not fit is left out, or an error if strict."""\n', "")),
    ]


def js():
    f, g, ms = camel(name()), camel(name()), R.choice([250, 400, 750, 1500])
    k = R.choice(NOUN)
    t = f'''"use strict";

const {{ readFile }} = require("node:fs/promises");

const WAIT_MS = {ms};
const NAME = /^[a-z][\\w-]*\\/(?:v\\d+)$/i;

/** One entry of the {k} list, or null. */
function {f}(line) {{
  const [key, ...rest] = line.split("=");
  if (!NAME.test(key.trim())) return null;
  return {{ key: key.trim(), value: rest.join("=").replace(/\\\\n/g, "\\n") }};
}}

async function {g}(file) {{
  const text = await readFile(file, "utf8");
  const all = text.split(/\\r?\\n/).map({f}).filter(Boolean);
  if (all.length === 0) {{
    throw new Error(`no {k} in ${{file}}: is it empty?`);
  }}
  return new Map(all.map((e) => [e.key, e.value]));
}}

module.exports = {{ {f}, {g}, WAIT_MS }};
'''
    b, c = ms * 2, camel(name())
    return f"src/{k}.js", t, [
        (f"Double WAIT_MS to {b}.", once(f"WAIT_MS = {ms}", f"WAIT_MS = {b}")),
        (f"Rename `{f}` to `{c}` in the whole file, the export too.", everywhere(f, c)),
        (f"Change the error text to `no {k} found in ${{file}}`, still as a template string.", once(f"no {k} in ${{file}}: is it empty?", f"no {k} found in ${{file}}")),
        ("The replacement in the value should also turn \\t into a tab: add `.replace(/\\\\t/g, \"\\t\")` right after the one for \\n.", once('.replace(/\\\\n/g, "\\n")', '.replace(/\\\\n/g, "\\n").replace(/\\\\t/g, "\\t")')),
        ("NAME should allow dots in the version: change `v\\d+` to `v\\d+(?:\\.\\d+)*`.", once("v\\d+", "v\\d+(?:\\.\\d+)*")),
        ("Write `!all.length` instead of `all.length === 0`.", once("all.length === 0", "!all.length")),
        ("Export NAME too, as the last one in the list.", once("WAIT_MS };", "WAIT_MS, NAME };")),
    ]


def conf():
    k, p, v = R.choice(NOUN), R.randint(3000, 9000), f"{R.randint(0, 4)}.{R.randint(1, 19)}.{R.randint(0, 9)}"
    a, b = R.sample(NOUN, 2)
    q, nv = p + R.randint(1, 80), v.rsplit(".", 1)[0] + "." + str(int(v.rsplit(".", 1)[1]) + 1)
    if R.random() < 0.5:
        t = f'{{\n  "name": "{k}-tools",\n  "version": "{v}",\n  "private": true,\n  "scripts": {{\n    "test": "node --test",\n    "lint": "eslint \\"src/**/*.js\\" --max-warnings 0"\n  }},\n  "config": {{\n    "port": {p},\n    "hosts": ["{a}.test", "{b}.test"]\n  }},\n  "dependencies": {{\n    "{a}-core": "^2.1.0",\n    "{b}-io": "~0.9.4"\n  }}\n}}\n'
        return "package.json", t, [
            (f"Bump the version to {nv}.", once(f'"version": "{v}"', f'"version": "{nv}"')),
            (f"The port is {q} now.", once(f'"port": {p}', f'"port": {q}')),
            ('Add a script "build" with the value `node build.js --out "dist"` as the last script.', once('--max-warnings 0"\n', '--max-warnings 0",\n    "build": "node build.js --out \\"dist\\""\n')),
            (f'Add "{k}.test" as the last host.', once(f'"{b}.test"]', f'"{b}.test", "{k}.test"]')),
            (f"Remove the dependency {b}-io. The file must stay valid JSON.", once(f'"^2.1.0",\n    "{b}-io": "~0.9.4"', '"^2.1.0"')),
            (f"Version {nv} please, and port {q}.", lambda t: once(f'"port": {p}', f'"port": {q}')(once(f'"version": "{v}"', f'"version": "{nv}"')(t))),
        ]
    t = f'# {k} service\n[server]\nport = {p}\nhosts = ["{a}.test", "{b}.test"]\nmotd = "Hello from \\"{k}\\"\\n"\n\n[store]\npath = "/var/lib/{k}"\nkeep_days = 14\ncompress = true\n\n[log]\nlevel = "info"\nformat = \'%(asctime)s [%(level)s] %(msg)s\'\n'
    return f"{k}.toml", t, [
        (f"Set the port to {q}.", once(f"port = {p}", f"port = {q}")),
        ("Log at level debug, and keep 30 days instead of 14.", lambda t: once("keep_days = 14", "keep_days = 30")(once('level = "info"', 'level = "debug"')(t))),
        (f'Change the motd so that it greets with "Welcome to" instead of "Hello from". Leave the escaped quotes and the \\n as they are.', once("Hello from", "Welcome to")),
        ("Delete the line `compress = true`.", once("compress = true\n", "")),
        ("In the log format, put the level into angle brackets instead of square ones.", once("[%(level)s]", "<%(level)s>")),
        ("Under [store] add `sync = \"hourly\"` as the last line of that section.", once("compress = true\n", 'compress = true\nsync = "hourly"\n')),
    ]


def go():
    f, k, n = camel(name()), R.choice(NOUN), R.randint(4, 60)
    F, T = f[0].upper() + f[1:], k.title()
    t = f'''package {k}

import (
\t"errors"
\t"fmt"
\t"strings"
)

const max{T} = {n}

var err{T} = errors.New("{k}: nothing to do")

// {F} joins the parts that are not empty.
func {F}(parts []string, sep string) (string, error) {{
\tkept := make([]string, 0, len(parts))
\tfor i, p := range parts {{
\t\tif i >= max{T} {{
\t\t\treturn "", fmt.Errorf("{k}: more than %d parts, first %q", max{T}, parts[0])
\t\t}}
\t\tif p = strings.TrimSpace(p); p != "" {{
\t\t\tkept = append(kept, p)
\t\t}}
\t}}
\tif len(kept) == 0 {{
\t\treturn "", err{T}
\t}}
\treturn strings.Join(kept, sep), nil
}}
'''
    b = n + R.randint(2, 30)
    return f"internal/{k}/{k}.go", t, [
        (f"Raise max{T} to {b}.", once(f"max{T} = {n}", f"max{T} = {b}")),
        (f"Rename err{T} to ErrEmpty, in the whole file.", everywhere(f"err{T}", "ErrEmpty")),
        ("Trim only spaces and tabs: use `strings.Trim(p, \" \\t\")` instead of `strings.TrimSpace(p)`.", once("strings.TrimSpace(p)", 'strings.Trim(p, " \\t")')),
        ("The error for too many parts should say `at most %d parts` instead of `more than %d parts`.", once("more than %d parts", "at most %d parts")),
        ("When nothing is kept, wrap the error: `return \"\", fmt.Errorf(\"join: %w\", err" + T + ")`.", once(f'return "", err{T}', f'return "", fmt.Errorf("join: %w", err{T})')),
        ("Add `\"sort\"` to the imports, between fmt and strings.", once('\t"fmt"\n', '\t"fmt"\n\t"sort"\n')),
    ]


def make():
    k, a = R.choice(NOUN), R.choice(NOUN)
    t = f"CC ?= cc\nCFLAGS := -O2 -Wall -Wextra\nOBJ = main.o {k}.o {a}_io.o\n\n.PHONY: all clean test\n\nall: {k}\n\n{k}: $(OBJ)\n\t$(CC) $(CFLAGS) -o $@ $^\n\ntest: {k}\n\t@for f in tests/*.txt; do ./{k} \"$$f\" | diff - \"$${{f%.txt}}.want\" || exit 1; done\n\nclean:\n\trm -f $(OBJ) {k}\n"
    return "Makefile", t, [
        ("Compile with -O3 instead of -O2.", once("-O2", "-O3")),
        ("Add -Werror at the end of CFLAGS.", once("-Wextra\n", "-Wextra -Werror\n")),
        ("The wanted output files end in .out now, not .want.", once(".want", ".out")),
        ("clean should also remove the folder build: add the line `rm -rf build` as its second command.", once(f"\trm -f $(OBJ) {k}\n", f"\trm -f $(OBJ) {k}\n\trm -rf build\n")),
        ("Link with the maths library: `-lm` goes at the very end of the link command.", once("-o $@ $^", "-o $@ $^ -lm")),
        (f"Add util.o as the last object.", once(f"{a}_io.o", f"{a}_io.o util.o")),
    ]


def sh():
    k, n = R.choice(NOUN), R.randint(3, 9)
    t = f'''#!/usr/bin/env bash
set -euo pipefail

DEST="${{1:-$HOME/.{k}}}"
TRIES={n}

for i in $(seq "$TRIES"); do
  if curl -fsS "http://127.0.0.1:8099/{k}?try=$i" -o "$DEST/{k}.new"; then
    mv -- "$DEST/{k}.new" "$DEST/{k}.json"
    exit 0
  fi
  printf 'try %s of %s failed\\n' "$i" "$TRIES" >&2
  sleep "$((i * 2))"
done
echo "gave up: \\"$DEST\\" was not changed" >&2
exit 1
'''
    return f"scripts/fetch-{k}.sh", t, [
        (f"Try {n + 3} times instead of {n}.", once(f"TRIES={n}", f"TRIES={n + 3}")),
        ("Wait three times the number of the try, not twice.", once("i * 2", "i * 3")),
        ("Create the destination folder first: put the line `mkdir -p -- \"$DEST\"` right after the TRIES line.", once(f"TRIES={n}\n", f'TRIES={n}\nmkdir -p -- "$DEST"\n')),
        ("The last message should begin with `giving up:` instead of `gave up:`. Leave the escaped quotes.", once("gave up:", "giving up:")),
        ("Give curl a time limit: add `--max-time 20` right after `-fsS`.", once("curl -fsS", "curl -fsS --max-time 20")),
        ("Leave with status 75 at the end, not 1.", once("exit 1\n", "exit 75\n")),
    ]


def zig():
    f, k, n = camel(name()), R.choice(NOUN), R.choice([16, 32, 64])
    t = f'''const std = @import("std");

const page = {n};

/// The {k} as text: `key: value`, one a line.
pub fn {f}(w: *std.Io.Writer, keys: []const []const u8, values: []const u32) !void {{
    std.debug.assert(keys.len == values.len);
    for (keys, values, 0..) |key, v, i| {{
        if (i > 0 and i % page == 0) try w.writeAll("--\\n");
        try w.print("{{s}}: {{d}}\\n", .{{ key, v }});
    }}
}}

test "{k}: one line a key" {{
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try {f}(&w, &.{{ "a", "b\\\\c" }}, &.{{ 1, 2 }});
    try std.testing.expectEqualStrings("a: 1\\nb\\\\c: 2\\n", w.buffered());
}}
'''
    c = camel(name())
    return f"src/{k}.zig", t, [
        (f"page should be {n * 2}.", once(f"page = {n}", f"page = {n * 2}")),
        (f"Rename {f} to {c}, in the test too.", everywhere(f, c)),
        ('Between pages write "==\\n" instead of "--\\n".', once('"--\\n"', '"==\\n"')),
        ('Pad the value to six places: the format becomes "{s}: {d:>6}\\n". The test is updated later, leave it.', once('"{s}: {d}\\n"', '"{s}: {d:>6}\\n"')),
        ("Make buf 128 bytes.", once("[64]u8", "[128]u8")),
    ]


def edits():
    seen, had = [], set()
    for kind in (py, js, conf, go, make, sh, zig):
        for _ in range(60):
            path, text, asks = kind()
            i = R.randrange(len(asks))
            ask, f = asks[i]
            if seen.count((kind, i)) >= 4 or sum(s[0] == kind for s in seen) >= 26 or (ask, text) in had:
                continue
            seen.append((kind, i))
            had.add((ask, text))
            after = f(text)
            assert after != text
            add("edit", ask, file=(path, text, after))


def writes():
    for _ in range(40):
        k, n, w = R.choice(NOUN), R.randint(2, 99), R.choice(WORD)
        path, body = R.choice([
            (".editorconfig", f"root = true\n\n[*]\nindent_style = space\nindent_size = {R.choice([2, 4])}\nend_of_line = lf\n\n[Makefile]\nindent_style = tab\n"),
            (f"data/{k}.csv", f"id,name,note\n1,\"{w}, north\",\"says \"\"{k}\"\"\"\n2,{k},{n}\n"),
            (f"dev_tools/{k}.sh", f"#!/bin/sh\nset -eu\nprintf '%s\\n' \"$1\" | sed 's/\\\\/\\//g; s/[[:space:]]*$//'\nexit {n % 7}\n"),
            (f"tests/{k}.json", json.dumps({"case": k, "want": [n, None, True], "text": f"{w}\n\t\"{k}\"", "path": f"C:\\{k}\\{n}"}, indent=2, ensure_ascii=False) + "\n"),
            (f"src/{k}.sql", f"CREATE TABLE {k} (\n  id INTEGER PRIMARY KEY,\n  note TEXT NOT NULL DEFAULT 'it''s \"{w}\"',\n  CHECK (id % {n} <> 1)\n);\n"),
            (f"src/{k}.h", f"#ifndef {k.upper()}_H\n#define {k.upper()}_H\n#define {k.upper()}_TAG \"{k}\\x1b[{n}m\\0\"\nint {k}_open(const char *path, int (*done)(void *, int), void *ctx);\n#endif\n"),
        ])
        if not any(i["user"].startswith(f"Create the file {path} ") for i in items):
            add("write", f"Create the file {path} with exactly this content:\n\n```\n{body}```", file=(path, "", body))


def reads():
    ext = ["py", "ts", "zig", "go", "rs", "c", "js"]
    for i in range(20):
        p, a = f"{R.choice(['src', 'lib', 'internal/' + R.choice(NOUN)])}/{name()}.{R.choice(ext)}", R.randint(10, 400)
        b, v = a + R.randint(10, 80), R.randint(100, 999)
        if i % 2:
            add("read", f"Read lines {a} to {b} of {p}. Which number does it return for an empty list?", [("read_file", {"paths": [f"~{p}:{a}-{b}"]}, f"{p}, lines {a} to {b}\n    if not items:\n        return {v}\n    return total(items) // len(items)\n")], [str(v)])
        else:
            q = R.sample(NOUN, 3)
            add("read", f"Open {p} and tell me the value of `depth_{q[1]}`.", [("read_file", {"paths": [f"~{p}"]}, "".join(f"depth_{x} = {v + 7 * j - 7}\n" for j, x in enumerate(q)))], [str(v)])
    for _ in range(12):  # the name is a little wrong, and the error says so: read the right one then
        k, g, v = R.choice(NOUN), R.choice(NOUN), R.randint(100, 999)
        e = R.choice(ext)
        add("read", f"What port does {k}.{e} listen on?", [
            ("read_file", {"paths": [f"~{k}.{e}"]}, f"No such file: {k}.{e}. There is src/{g}/{k}.{e}"),
            ("read_file", {"paths": [f"~src/{g}/{k}.{e}"]}, f"listen(host = \"127.0.0.1\", port = {v * 9})\n")], [str(v * 9)], tools=["read_file", "edit_file", "write_file"])
    for _ in range(13):
        a, b, c = (f"src/{name()}.{R.choice(ext)}" for _ in range(3))
        l = [a, b, c][:R.choice([2, 3])]
        n = [R.randint(20, 900) for _ in l]
        add("read", "Read " + ", ".join(l[:-1]) + f" and {l[-1]} together, in one call. Which of them has the most lines?", [("read_file", {"paths": ["~" + x for x in l]}, "\n".join(f"{x}, {k} lines, all shown elsewhere" for x, k in zip(l, n)))], [l[n.index(max(n))]])


def searches():
    for i in range(60):
        s, e, d = name(), R.choice(["py", "ts", "zig", "go", "rs"]), R.choice(["src", "lib", "server", "packages/api"])
        f, n = f"{d}/{name()}.{e}", R.randint(3, 700)
        hit = f"{f}:{n}: {s}(ctx, 1)\n{d}/{name()}.{e}:{R.randint(3, 700)}: // {s} is called above\n"
        if i % 3 == 0:
            add("search", f"Where in {d} is `{s}` called? Give me file and line.", [("search", {"pattern": "~" + s, "path": "~" + d}, hit)], [f"{f}:{n}", f"line {n}"])
        elif i % 3 == 1:
            add("search", f"Look for `{s}` in the .{e} files only. In which line is it called?", [("search", {"pattern": "~" + s, "glob": f"~*.{e}"}, hit)], [str(n)])
        else:
            c = R.randint(2, 6)
            add("search", f"Find `{s}` in {f} and show {c} lines around each hit. What is passed as the second argument?", [("search", {"pattern": "~" + s, "path": "~" + f, "around": c}, f"{f}:{n}: {s}(ctx, {n * 3})\n")], [str(n * 3)])


def commands():
    for i in range(36):  # copied exactly, quotes and all
        k, m, n = R.choice(NOUN), name(), R.randint(2, 40)
        cmd = [f"python3 -m unittest tests.test_{k} -v", f"node --test --test-name-pattern='^{k} \\d+$'", f"git log --oneline -{n} -- src/{k}.go", f"grep -rn \"{m}(\" src | wc -l",
               f"zig build test -Dtest-filter=\"{k}: one\" --summary all", f"awk -F'\\t' '$3 > {n} {{ print $1 \"=\" $3 }}' data/{k}.tsv", f"cargo test --package {k} -- --nocapture {m}",
               f"sed -n '{n},{n + 20}p' logs/{k}.log | sort | uniq -c", f"find . -name '*.{k}' -size +{n}k -print"][i % 9]
        v = R.randint(100, 9999)
        add("command", f"Run this and tell me the number it prints:\n\n    {cmd}", [("run_command", {"command": "~" + cmd}, f"{v}\n")], [str(v)])
    for i in range(27):  # the project says how
        k, m = R.choice(NOUN), R.choice(["check", "verify", "quick", "ci", "smoke"])
        said, cmd = [(f'package.json has `"scripts": {{"test:{m}": "node --test tests/{m}"}}`', f"npm run test:{m}"), (f"The Makefile has a target `{m}-{k}`", f"make {m}-{k}"),
                     (f"The justfile has the recipe `{m} name`", f"just {m} {k}"), (f"Tests here are plain unittest files, this one is tests/test_{k}.py", f"test_{k}"), (f"This crate is called {k}-core and is one of several in the workspace", f"{k}-core"),
                     (f"The script is dev_tools/{m}.sh and wants the name of the part as its argument", f"dev_tools/{m}.sh {k}")][i % 6]
        ask = ["Run that script.", "Run it.", f"Run it for {k}.", "Run that file.", "Run only its tests.", f"Run it for {k}."][i % 6]
        bad = f"test_{name()}"
        add("command", f"{said}. {ask} Which test fails?", [("run_command", {"command": "~" + cmd}, f"exit 1\nok   test_{name()}\nFAIL {bad}: expected 3, got 4\n2 tests, 1 failed\n")], [bad])
    for _ in range(12):
        k, s = name("-"), R.choice([240, 300, 600, 900])
        add("command", f"Run `./bench {k}`. It may take up to {s} seconds, so give it a timeout of {s}.", [("run_command", {"command": f"~./bench {k}", "timeout": s}, "exit 0\ndone\n")])
    for _ in range(12):
        j, s = R.randint(1, 9), R.choice([60, 90, 120, 240])
        if R.random() < 0.5:
            add("command", f"Job {j} is still running in the background. Stop it.", [("background", {"job": j, "do": "stop"}, f"Job {j} stopped")])
        else:
            add("command", f"Wait for background job {j}, {s} seconds at most, and tell me how it ended.", [("background", {"job": j, "timeout": s}, f"Job {j} ended: exit 3")], ["3"])


def plain():
    for q, a in [("What does HTTP status 404 mean? Do not look anything up.", ["not found"]), ("In git, which command shows who last changed each line of a file? Just the name.", ["blame"]), ("How many bits does an IPv4 address have?", ["32"]),
                 ("Which signal does Ctrl+C send?", ["sigint"]), ("Is a Python tuple mutable? Yes or no.", ["no"]), ("What is 0x1F in decimal?", ["31"]), ("Which port does HTTPS use if none is given?", ["443"]), ("What does the C function strlen not count?", ["null", "nul", "\\0", "terminat"]),
                 ("Name the HTTP method that replaces a resource as a whole.", ["put"]), ("In a regular expression, what does `\\d` match?", ["digit"]), ("What is the file that lists a Rust crate's dependencies called?", ["cargo.toml"]), ("How many seconds are there in a day?", ["86400"])]:
        add("plain", q, answer=a)


edits(), writes(), reads(), searches(), commands(), plain()
R.shuffle(items)  # so that the first N are a fair part of all
ids = [i["id"] for i in items]
assert len(set(ids)) == len(ids)
json.dump({t["function"]["name"]: t for t in TOOLS}, open(out + "/tools.json", "w"), separators=(",", ":"))
with open(out + "/items.jsonl", "w") as f:
    for i in items:
        f.write(json.dumps(i, separators=(",", ":"), ensure_ascii=False) + "\n")
kinds = sorted({i.split("/")[0] for i in ids})
print(len(items), {k: sum(i.startswith(k + "/") for i in ids) for k in kinds})
