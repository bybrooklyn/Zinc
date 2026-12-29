//! errors.zig on what the tools really printed (testdata/errors.txt: recorded, names and paths
//! made neutral).
const std = @import("std");
const errors = @import("errors.zig");
const testing = std.testing;
const all = @embedFile("../testdata/errors.txt");
const root = "/w/shop";

fn sample(name: []const u8) []const u8 {
    var it = std.mem.splitSequence(u8, "\n" ++ all, "\n=== ");
    while (it.next()) |s| if (std.mem.startsWith(u8, s, name) and s[name.len] == '\n') return s[name.len + 1 ..];
    unreachable;
}

test "errors: each tool's errors and failed tests, with their places" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const T = struct { []const u8, []const u8 };
    for ([_]T{
        .{ "zig_build", "err src/till.zig:723, err src/cart.zig:78, err src/cart.zig:375, err src/cart.zig:422" },
        .{ "zig_test", "fail src/cart.zig:123, fail src/till.zig:69" },
        .{ "rust", "err src/lib.rs:2, err src/lib.rs:3, err src/lib.rs:7, err src/lib.rs:8, err src/cart.rs:3, err src/cart.rs:4" },
        .{ "rust_test", "fail src/lib.rs:7, fail src/lib.rs:6, fail src/lib.rs:2, fail " },
        .{ "gcc", "err /usr/lib/gcc/x86_64-pc-linux-gnu/16/include/stddef.h:229, err /usr/include/bits/types.h:52, err /usr/include/stdio.h:954, err a.c:3, err cart.h:3, err a.c:4, warn cart.h:3, warn a.c:4, err b.c:1, warn c.c:2, err c.c, err c.c, err d.c:2, err d.c:2, err d.c:2, err d.c:2, err d.c:3" },
        .{ "clang", "err cart.h:3, err a.c:3, err a.c:3, err a.c:3, err b.c:1, warn c.c:2, err c.c, err c.c, err d.c:2, err d.c:2, err d.c:2, err d.c:2, err d.c:2, err d.c:3, err d.c:3" },
        .{ "cpp", "err t.cpp:5, err t.cpp:5, err /usr/include/c++/16/bits/stl_algo.h:1781" },
        .{ "go", "err shop/a.go:4, err shop/a.go:5, err shop/a.go:8, err shop/a.go:8, err shop/a.go:8, fail b_test.go:7, fail b_test.go:10, fail b_test.go:10, fail , err shop/b.go:4" },
        .{ "tsc", "err a.ts:1, err a.ts:3, err a.ts:5, err a.ts:5, err b.ts:2, err b.ts:3, err b.ts:3" },
        .{ "tsc_pretty", "err a.ts:1, err a.ts:3, err a.ts:5, err a.ts:5, err b.ts:2, err b.ts:3, err b.ts:3" },
        .{ "eslint", "err src/cart.ts:12, err src/cart.ts:993, warn src/cart.ts:995, err src/till.ts:4" },
        .{ "node", "err lib.js:1" },
        .{ "node_test", "fail lib.test.js:2, fail lib.js:1, fail lib.test.js:5" },
        .{ "node_tap", "fail lib.test.js:2, fail lib.test.js:4, fail lib.test.js:5" },
        .{ "bun_test", "fail lib.test.ts:4, fail lib.test.ts:6, fail lib.test.ts:7" },
        .{ "python", "err calc.py:3, err main.py:8" },
        .{ "unittest", "fail test_calc.py:4, fail test_calc.py:3, fail test_calc.py:6" },
        .{ "pytest", "fail test_shop.py:4, fail test_shop.py:7, fail test_shop.py:9, fail test_shop.py:9, fail test_shop.py:10, fail test_shop.py:11" },
        .{ "mypy", "err typed.py:4, err typed.py:1, err typed.py:1, err typed.py:3, err typed.py:4" },
        .{ "godot", "warn main.gd:6, err main.gd:7, err enemy.gd:5, err main.gd:8, err main.gd:16, err main.gd:13" },
        .{ "cmake", "err CMakeLists.txt:12" },
        .{ "java", "err src/A.java:3, err src/A.java:12" },
    }) |t| {
        const f = try errors.find(a, sample(t[0]), root);
        var got: std.ArrayList(u8) = .empty;
        for (f.all) |*b| if (!b.hide) try got.print(a, "{s}{t} {s}", .{ if (got.items.len == 0) "" else ", ", b.kind, try b.place(a) });
        testing.expectEqualStrings(t[1], got.items) catch |e| {
            std.debug.print("in {s}\n", .{t[0]});
            return e;
        };
    }
}

test "errors: a long output is shortened to what failed, its end stays, and the whole has a place" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const T = struct { []const u8, []const []const u8, []const []const u8 }; // what is there, what is not
    for ([_]T{
        .{
            "zig_build",
            &.{
                "[Shortened to what failed: 4 different errors, 5 in all. All ",
                "src/cart.zig:422:21: error: use of undeclared identifier 'Item'\n    header: []const Item,\n                    ^~~\n  [1 more like it: src/cart.zig:725]\n",
                " characters ...] ",
                "\nBuild Summary: 7/11 steps succeeded (1 failed)",
            },
            &.{"src/c/part.c -cflags -std=c23 -O2 -Wall -Wextra -Werror -fno-fast-math -ffp-contract=off -- src/c/part.c -cflags -std=c23 -O2 -Wall -Wextra -Werror -fno-fast-math -ffp-contract=off -- src/c/part.c"},
        },
        .{ "gcc", &.{ "different errors, ", "a.c:3:16: error: expected", "    1 | #include \"missing.h\"", "make: Target 'all' not remade" }, &.{ "__u_short", "warning: unused parameter" } },
        .{ "cpp", &.{ "t.cpp:5:91: error: ‘class std::vector<P>’ has no member", "t.cpp:5:41:   required from here", "no match for call to ‘(std::less<void>) (P&, P&)’" }, &.{} },
        .{ "node_test", &.{ "3 tests. ", "-1 !== 3", "    at exports.load (lib.js:1:25)" }, &.{"startSubtestAfterBootstrap"} },
        .{ "unittest", &.{ "3 tests. ", "AssertionError: -1 != 3", "JSONDecodeError: Expecting property", "FAILED (failures=2, errors=1)" }, &.{"raw_decode"} },
        .{ "pytest", &.{ "6 tests. ", "E   assert -1 == 3", ">   def test_load(): calc.load(\"{bad\")", "calc.py:3: in load", "6 failed, 2 passed" }, &.{ "Decode a JSON document", "_default_decoder" } },
        .{ "godot", &.{ "5 different errors, 13 in all; 1 warning left out. ", "SCRIPT ERROR: Invalid access to property or key 'items'", "more times]" }, &.{"no save file"} },
    }) |t| {
        const s = sample(t[0]);
        const got = (try errors.shorten(a, s, .{ .root = root, .saved = "/tmp/out-1.txt" })) orelse {
            std.debug.print("{s} stayed as it is\n", .{t[0]});
            return error.TestUnexpectedResult;
        };
        errdefer std.debug.print("{s}:\n{s}\n", .{ t[0], got });
        try testing.expect(got.len < s.len * 9 / 10);
        try testing.expect(std.mem.indexOf(u8, got, " lines: read_file /tmp/out-1.txt]\n") != null);
        for (t[1]) |x| try testing.expect(std.mem.indexOf(u8, got, x) != null);
        for (t[2]) |x| try testing.expect(std.mem.indexOf(u8, got, x) == null);
        // the last lines are there, but for the middle of a very long one and the project's folder
        var it = std.mem.splitBackwardsScalar(u8, std.mem.trimEnd(u8, s, "\n"), '\n');
        for (0..10) |_| {
            const l = std.mem.trimEnd(u8, it.next() orelse break, " ");
            if (l.len < 300 and std.mem.indexOf(u8, l, root) == null) try testing.expect(std.mem.indexOf(u8, got, l) != null);
        }
    }
}

test "errors: what is short, or has no error that is known here, stays as it is" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const o: errors.Options = .{ .root = root, .saved = "/tmp/out-1.txt" };
    try testing.expect(try errors.shorten(a, sample("go"), o) == null); // under 1,500 bytes
    var long: std.ArrayList(u8) = .empty;
    for (0..400) |i| try long.print(a, "step {d}: copied 12 files, no error so far\n+ src/a.c:{d}:3: error: in a diff\n", .{ i, i });
    try testing.expect(try errors.shorten(a, long.items, o) == null);
    // what another command printed before stays, but not the steps that went well
    long.clearRetainingCapacity();
    for (0..60) |i| try long.print(a, "note {d} of the user's own file\n", .{i});
    for (0..90) |i| try long.print(a, "[ {d}%] Building part {d}\n   Compiling shop{d} v0.1.0\ntest till::t{d} ... ok\n", .{ i, i, i, i });
    try long.appendSlice(a, "src/a.c:3:4: error: no such thing\n");
    const got = (try errors.shorten(a, long.items, o)).?;
    try testing.expect(std.mem.indexOf(u8, got, "note 59 of the user's own file\n[... 25") != null and std.mem.count(u8, got, "Compiling") < 5);
    // one that went well only when it is mostly errors, as a game's log can be
    try testing.expect(try errors.shorten(a, long.items, .{ .root = root, .saved = "/tmp/out-1.txt", .failed = false }) == null);
    try testing.expect(try errors.shorten(a, sample("godot"), .{ .root = root, .saved = "/tmp/out-1.txt", .failed = false }) != null);
    // without a place for the whole nothing is left out
    try testing.expect(try errors.shorten(a, sample("gcc"), .{ .root = root, .saved = "" }) == null);
    try testing.expect(errors.saysFailed("x\nrc=1\n") and errors.saysFailed("exit code: 2\ndone") and !errors.saysFailed("rc=0\n") and !errors.saysFailed("a\nexit\n"));
}

test "errors: zig's panic keeps its own steps, and a log's error its text" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const f = try errors.find(a,
        \\thread 71 panic: index out of bounds: index 5, len 3
        \\/w/shop/src/main.zig:3:5: 0x1234 in main (main.zig)
        \\    a[i] = 1;
        \\     ^
        \\/usr/lib/zig/std/start.zig:789:88: 0x11f3ab8 in callMain (std.zig)
        \\    return wrapMain(root.main());
        \\                    ^
        \\???:?:?: 0x16a6984 in _start (???)
        \\error(till): no paper
        \\warning(till): little ink
        \\Segmentation fault (core dumped)
    , root);
    try testing.expectEqual(@as(usize, 4), f.all.len);
    try testing.expectEqualStrings("src/main.zig:3", try f.all[0].place(a));
    try testing.expectEqualStrings(
        \\thread 71 panic: index out of bounds: index 5, len 3
        \\src/main.zig:3:5: 0x1234 in main (main.zig)
        \\    a[i] = 1;
        \\     ^
    , try errors.tell(a, f.lines, f.all[0..1], root, testing.io));
    try testing.expect(f.all[1].kind == .err and f.all[2].kind == .warn and f.all[3].kind == .err);
}

test "errors: an error in the middle of a very long output is found, others keep their place" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: std.ArrayList(u8) = .empty;
    for (0..3000) |i| {
        try s.print(a, "[{d}/3000] Building part {d}\n", .{ i, i });
        if (i == 1500) try s.appendSlice(a, "/w/shop/src/a.c:12:3: error: unknown thing\n   12 | x = y;\n      |   ^\n");
        if (i > 1500 and i % 10 == 0) try s.print(a, "src/b{d}.c:{d}:3: error: the like 'n{d}'\n", .{ i, i, i });
    }
    const got = (try errors.shorten(a, s.items, .{ .root = root, .saved = "/tmp/out-1.txt" })).?;
    try testing.expect(got.len < 12 << 10);
    try testing.expect(std.mem.indexOf(u8, got, "\nsrc/a.c:12:3: error: unknown thing\n   12 | x = y;\n      |   ^\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "more, only their places: src/b") != null);
    try testing.expect(std.mem.endsWith(u8, got, "[2999/3000] Building part 2999\n"));
}

test "errors: the code at a place comes from the project's file when the tool shows none" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var t = testing.tmpDir(.{});
    defer t.cleanup();
    try t.dir.writeFile(testing.io, .{ .sub_path = "a.go", .data = "package p\n\nfunc f() {\n\tx := 1\n}\n" });
    const here = try t.dir.realPathFileAlloc(testing.io, ".", a);
    const f = try errors.find(a, "./a.go:4:2: declared and not used: x\n/etc/passwd:1:1: error: no\n", here);
    try testing.expectEqualStrings("./a.go:4:2: declared and not used: x\n      3 | func f() {\n      4 | \tx := 1\n      5 | }\n/etc/passwd:1:1: error: no", try errors.tell(a, f.lines, f.all, here, testing.io));
}

test "errors: any cut of any output is read without a fault, and the size stays in bounds" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    var r: std.Random.DefaultPrng = .init(testing.random_seed);
    for (0..300) |_| {
        _ = ar.reset(.retain_capacity);
        const a = ar.allocator();
        var s: std.ArrayList(u8) = .empty;
        for (0..r.random().intRangeAtMost(usize, 1, 6)) |_| {
            const from = r.random().uintLessThan(usize, all.len);
            try s.appendSlice(a, all[from..@min(all.len, from + r.random().uintLessThan(usize, 5000))]);
            if (r.random().boolean()) try s.append(a, '\n');
        }
        if (s.items.len == 0) continue; // (each cut was empty: nothing to change or shorten)
        for (0..r.random().uintLessThan(usize, 20)) |_| s.items[r.random().uintLessThan(usize, s.items.len)] = r.random().int(u8);
        if (try errors.shorten(a, s.items, .{ .root = root, .saved = "/tmp/out-1.txt" })) |got| {
            try testing.expect(got.len < s.items.len and got.len < 24 << 10);
            try testing.expect(std.mem.startsWith(u8, got, "[Shortened to what failed: "));
        }
    }
}

test "errors: a File line without a name is no place" {
    const placeIn = @import("errors_tools.zig").placeIn;
    try std.testing.expect(placeIn("  File \", line 3, in <module>") == null);
    const p = placeIn("  File \"a.py\", line 3, in <module>").?;
    try std.testing.expect(std.mem.eql(u8, p.file, "a.py") and p.line == 3);
}
