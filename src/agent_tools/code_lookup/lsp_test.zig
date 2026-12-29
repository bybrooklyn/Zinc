//! A language server without one: a script that speaks the protocol, finds "bad" in what it is shown,
//! and does what real ones do at the wrong moment. It runs in the sandbox, as they do.
const std = @import("std");
const lsp = @import("lsp.zig");
const servers = @import("lsp_servers.zig");
const shell = @import("../shell/shell.zig");
const testing = std.testing;
const io = testing.io;

pub const fake: servers.Server = .{ .name = "fake", .lang = "Fake", .ends = "c c, h c", .marks = "", .cmds = &.{"fake"}, .get = "nowhere", .needs_mb = 1, .most_mb = 512, .after_ms = 60 };

/// `mode`: what it does otherwise.
pub const script =
    \\import sys, json, os
    \\mode = sys.argv[1] if len(sys.argv) > 1 else ''
    \\inp, out = sys.stdin.buffer, sys.stdout.buffer
    \\def read():
    \\    n = 0
    \\    while True:
    \\        l = inp.readline()
    \\        if not l: sys.exit(0)
    \\        if l == b'\r\n': break
    \\        if l.lower().startswith(b'content-length'): n = int(l.split(b':')[1])
    \\    return json.loads(inp.read(n))
    \\def say(m):
    \\    b = json.dumps(m).encode(); out.write(b'Content-Length: %d\r\n\r\n' % len(b) + b); out.flush()
    \\files, last = {}, {}
    \\def errors(u):
    \\    t, l = files[u], []
    \\    for i, x in enumerate(t.split('\n')):
    \\        j = x.find('bad')
    \\        if j >= 0: l.append({'range': {'start': {'line': i, 'character': j}, 'end': {'line': i, 'character': j + 3}}, 'severity': 1, 'message': 'this is ' + x[j:] + '\n\nnote: more of it'})
    \\        if 'two(' in x and u.endswith('.c'):
    \\            h = open(root + '/shop.h').read()
    \\            if 'two(int' in h and 'two()' in x: l.append({'range': {'start': {'line': i, 'character': 0}, 'end': {'line': i, 'character': 1}}, 'severity': 1, 'message': 'two needs a number'})
    \\        if 'hm' in x: l.append({'range': {'start': {'line': i, 'character': 0}, 'end': {'line': i, 'character': 1}}, 'severity': 2, 'message': 'a warning'})
    \\    return l
    \\def tell(u, v): say({'jsonrpc': '2.0', 'method': 'textDocument/publishDiagnostics', 'params': {'uri': u, 'version': v, 'diagnostics': errors(u)}})
    \\while True:
    \\    m = read(); me = m.get('method'); p = m.get('params') or {}
    \\    if me == 'initialize':
    \\        root = p['rootUri'][7:]
    \\        if mode == 'crash': sys.stderr.write('no such toolchain\n'); sys.exit(3)
    \\        say({'jsonrpc': '2.0', 'id': m['id'], 'result': {'capabilities': {}}})
    \\        say({'jsonrpc': '2.0', 'id': 'q1', 'method': 'workspace/configuration', 'params': {'items': [{}, {}]}})
    \\        say({'jsonrpc': '2.0', 'id': 9, 'method': 'workspace/applyEdit', 'params': {'edit': {'changes': {p['rootUri'] + '/shop.h': []}}}})
    \\    elif me in ('textDocument/didOpen', 'textDocument/didChange'):
    \\        d = p['textDocument']; u = d['uri']; files[u] = d['text'] if 'text' in d else p['contentChanges'][0]['text']; last[u] = d['version']
    \\        if mode == 'dies' and 'die' in files[u]: sys.exit(1)
    \\        if mode == 'nonsense' and 'odd' in files[u]: out.write(b'hello there\r\n\r\n'); out.flush()
    \\        if mode == 'slow': import time; time.sleep(0.8)
    \\        tell(u, d['version'])
    \\    elif me == 'textDocument/didSave':
    \\        for u in files:
    \\            if u != p['textDocument']['uri']: tell(u, last[u])
    \\    elif me == 'textDocument/didClose': files.pop(p['textDocument']['uri'], None)
    \\    elif me is None and m.get('id') == 'q1' and m.get('result') != [None, None]: sys.exit(4)
    \\    elif me is None and m.get('id') == 9 and m['result']['applied']: sys.exit(5)
    \\    elif me in ('workspace/symbol', 'textDocument/definition', 'textDocument/references', 'textDocument/hover', 'textDocument/rename', 'textDocument/documentSymbol'):
    \\        import re, glob
    \\        def spots(n):
    \\            return [('file://' + f, i, x.start(), l) for f in sorted(glob.glob(root + '/*.[ch]')) for i, l in enumerate(open(f).read().split('\n')) for x in re.finditer(r'\b' + re.escape(n) + r'\b', l)]
    \\        def at(s, n): return {'uri': s[0], 'range': {'start': {'line': s[1], 'character': s[2]}, 'end': {'line': s[1], 'character': s[2] + len(n)}}}
    \\        r = None
    \\        if me == 'workspace/symbol': n = p['query']; r = [{'name': n + '()', 'kind': 12, 'location': at(s, n)} for s in spots(n) if s[3].startswith('int ')][:1]
    \\        elif me == 'textDocument/documentSymbol': r = [{'name': m2.group(1), 'kind': 12, 'range': {'start': {'line': i, 'character': 0}, 'end': {'line': i, 'character': 9}}} for i, l in enumerate(files[p['textDocument']['uri']].split('\n')) for m2 in [re.match(r'int (\w+)', l)] if m2]
    \\        else:
    \\            u, q = p['textDocument']['uri'], p['position']; l = open(u[7:]).read().split('\n')[q['line']]; n = re.match(r'\w+', l[q['character']:]).group(0)
    \\            if me == 'textDocument/definition': r = at(spots(n)[0], n)
    \\            elif me == 'textDocument/references': r = [at(s, n) for s in spots(n)]
    \\            elif me == 'textDocument/hover': r = {'contents': {'kind': 'plaintext', 'value': 'int ' + n + '()'}}
    \\            elif n == 'fixed': say({'jsonrpc': '2.0', 'id': m['id'], 'error': {'code': -32602, 'message': 'Cannot rename: it is fixed'}}); continue
    \\            else:
    \\                c = {}
    \\                for s in spots(n): c.setdefault(s[0], []).append({'range': at(s, n)['range'], 'newText': p['newName']})
    \\                r = {'changes': c}
    \\        say({'jsonrpc': '2.0', 'id': m['id'], 'result': r})
    \\    elif me == 'shutdown': say({'jsonrpc': '2.0', 'id': m['id'], 'result': None})
    \\    elif me == 'exit': sys.exit(0)
    \\
;

const Rig = struct {
    tmp: testing.TmpDir,
    ar: std.heap.ArenaAllocator,
    top: []const u8 = "",
    k: *lsp.Client = undefined,

    fn init(r: *Rig, mode: []const u8, idle_ms: i64) !void {
        r.* = .{ .tmp = testing.tmpDir(.{}), .ar = .init(testing.allocator) };
        errdefer r.deinitDir();
        const a = r.ar.allocator();
        if (@import("../sandbox/sandbox.zig").which(a, io, "python3") == null or shell.check(testing.allocator, io) != null) return error.SkipZigTest;
        for ([_][]const u8{ "p", "cache" }) |d| try r.tmp.dir.createDirPath(io, d);
        for ([_][2][]const u8{ .{ "p/server.py", script }, .{ "p/shop.h", "int one();\nint two();\n" }, .{ "p/main.c", "#include \"shop.h\"\nint x = two();\nint y = bad old;\n" } }) |f| try r.tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
        r.top = try r.tmp.dir.realPathFileAlloc(io, ".", a);
        const root = try r.at("");
        r.k = try .start(testing.allocator, io, .{ .server = &fake, .command = try std.fmt.allocPrint(a, "exec python3 server.py {s}", .{mode}), .root = root, .dir = root, .cache = try std.fs.path.join(a, &.{ r.top, "cache" }), .tmp = try std.fs.path.join(a, &.{ r.top, "lsp" }), .mem_mb = 512, .idle_ms = idle_ms });
        for (0..2000) |_| if (!r.k.loaded.load(.acquire) and !r.k.done.load(.acquire)) std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }

    fn deinitDir(r: *Rig) void {
        r.ar.deinit();
        r.tmp.cleanup();
    }

    fn deinit(r: *Rig) void {
        r.k.deinit();
        r.deinitDir();
    }

    fn at(r: *Rig, rel: []const u8) ![]const u8 {
        return std.fs.path.join(r.ar.allocator(), &.{ r.top, "p", rel });
    }

    /// Writes the file and tells the server.
    fn change(r: *Rig, rel: []const u8, after: []const u8) !u64 {
        const a = r.ar.allocator();
        const p = try std.fs.path.join(a, &.{ "p", rel });
        const before: ?[]const u8 = r.tmp.dir.readFileAlloc(io, p, a, .limited(1 << 20)) catch null;
        try r.tmp.dir.writeFile(io, .{ .sub_path = p, .data = after });
        return r.k.change(.{ .path = try r.at(rel), .before = before, .after = after });
    }

    fn news(r: *Rig, seq: u64) !lsp.News {
        try testing.expect(r.k.wait(seq, 20_000, null, undefined));
        return r.k.take(r.ar.allocator());
    }
};

test "lsp: what a change breaks is new, also in another file, and is told once" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init("", 60_000);
    defer r.deinit();
    const eq = testing.expectEqualStrings;
    // main.c is only shown because it uses the name that changed: its own old error is not new
    var n = try r.news(try r.change("shop.h", "int one();\nint two(int a);\nhm\n"));
    try eq("main.c:2:1: error: two needs a number\n", n.raw);
    try testing.expect(n.n == 1 and n.whole);
    n = try r.news(try r.change("shop.h", "int one();\nint two(int a); // so\n"));
    try eq("", n.raw);
    try testing.expectEqual(@as(usize, 2), n.still_n);
    try eq("main.c:2, main.c:3", n.still);
    // two at a time: only what is wrong in the end counts
    _ = try r.change("main.c", "#include \"shop.h\"\nint x = bad(1;\n");
    n = try r.news(try r.change("main.c", "#include \"shop.h\"\nint x = two(1);\n"));
    try eq("", n.raw);
    try testing.expect(n.clear and n.still_n == 0);
    n = try r.news(try r.change("main.c", "#include \"shop.h\"\nint x = two(1);\nint z = bad new;\n"));
    try eq("main.c:3:9: error: this is bad new;\n", n.raw);
    // a command changed a file meanwhile
    try r.tmp.dir.writeFile(io, .{ .sub_path = "p/main.c", .data = "int q = bad thing;\nint z = bad new;\n" });
    n = try r.news(try r.change("new.c", "int k;\n"));
    try eq("main.c:1:9: error: this is bad thing;\n", n.raw);
    try testing.expect((r.k.took() orelse 9999) < 5000);
    // and the project is read-only for it, whatever it asks
    try testing.expect(!r.k.done.load(.acquire));
}

test "lsp: what the chat was told in other words is not told again, and news that nobody took and that is mended is none" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init("", 60_000);
    defer r.deinit();
    const a = r.ar.allocator();
    const after = "int a = bad one;\nint b = bad two;\n";
    try r.tmp.dir.writeFile(io, .{ .sub_path = "p/n.c", .data = after });
    var n = try r.news(try r.k.change(.{ .path = try r.at("n.c"), .before = null, .after = after, .said = &.{1} }));
    try testing.expectEqualStrings("n.c:2:9: error: this is bad two;\n", n.raw);
    try testing.expect(r.k.wait(try r.change("n.c", "int c = bad three;\n"), 20_000, null, undefined));
    n = try r.news(try r.change("n.c", "int c;\n"));
    try testing.expect(n.n == 0 and n.raw.len == 0 and n.clear);
    n = try r.k.take(a);
    try testing.expect(!n.clear); // once
}

test "lsp: a server that ends, talks nonsense or is slow holds nobody up" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const T = struct { []const u8, []const u8, []const u8 };
    for ([_]T{
        .{ "crash", "x", "it ended by itself (exit 3): no such toolchain" },
        .{ "dies", "die", "it ended by itself (exit 1)" },
        .{ "nonsense", "odd", "it did not answer as it should (NotLsp)" },
    }) |t| {
        var r: Rig = undefined;
        try r.init(t[0], 60_000);
        defer r.deinit();
        const seq = try r.change("a.c", t[1]);
        try testing.expect(!r.k.wait(seq, 20_000, null, undefined));
        for (0..400) |_| if (!r.k.done.load(.acquire)) std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
        try testing.expect(r.k.done.load(.acquire) and !r.k.idle);
        try testing.expectEqualStrings(t[2], r.k.why);
    }
    var r: Rig = undefined;
    try r.init("slow", 60_000);
    defer r.deinit();
    const seq = try r.change("a.c", "int a = bad one;\n");
    const t0 = shell.ms(io);
    try testing.expect(!r.k.wait(seq, 100, null, undefined));
    try testing.expect(shell.ms(io) - t0 < 700);
    const n = try r.news(seq); // later
    try testing.expect(n.n == 1);
}

test "lsp: a server that nobody needs any more ends by itself" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init("", 300);
    defer r.deinit();
    _ = try r.news(try r.change("a.c", "int a;\n"));
    for (0..600) |_| if (!r.k.done.load(.acquire)) std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    try testing.expect(r.k.done.load(.acquire) and r.k.idle and r.k.why.len == 0);
}

test "lsp: a name is found, and asked about by its place" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init("", 60_000);
    defer r.deinit();
    const a = r.ar.allocator();
    const T = struct { @import("lsp_ask.zig").Ask, bool, []const u8 };
    for ([_]T{
        .{ .{ .do = .definition, .name = "two" }, true, "main.c:2-2\nint x = two();" }, // (the stand-in takes the first there is)
        .{ .{ .do = .references, .name = "shop::two()" }, true, "2 lines in 2 files\nmain.c:2: int x = two();\nshop.h:2: int two();" },
        .{ .{ .do = .hover, .name = "two", .path = try r.at("shop.h") }, true, "shop.h:2\nint two()" },
        .{ .{ .do = .symbols, .name = "", .path = try r.at("shop.h") }, true, "1-1 function one\n2-2 function two" },
        .{ .{ .do = .symbols, .name = "one" }, true, "shop.h:1: function one()" },
        .{ .{ .do = .hover, .name = "nothing" }, false, "The language server knows no nothing. search finds it as text." },
    }) |t| {
        const got = (try r.k.question(a, t[0], 20_000, null, undefined)).?;
        try testing.expectEqualStrings(t[2], got.text);
        try testing.expectEqual(t[1], got.ok);
    }
    const n = (try r.k.question(a, .{ .do = .rename, .name = "two", .to = "three" }, 20_000, null, undefined)).?;
    try testing.expect(n.ok and n.edits.len == 2);
    try testing.expectEqualStrings("int one();\nint three();\n", n.edits[1].after);
    // a question that nobody waits for, and one to a server that is gone
    try testing.expect(try r.k.question(a, .{ .do = .hover, .name = "two" }, 0, null, undefined) == null);
    try testing.expect((try r.k.question(a, .{ .do = .hover, .name = "one" }, 20_000, null, undefined)).?.ok);
}
