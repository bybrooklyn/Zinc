//! What the test programs themselves wrote (24 December 2026: Python 3, node, bun, go, cargo, zig,
//! ctest), shortened; those of pytest, jest and vitest are after their documentation.
const std = @import("std");
const outcome = @import("outcome.zig");
const testing = std.testing;

const Case = struct { []const u8, []const u8, bool, []const u8 }; // whose, its output, ended well, the line

const cases = [_]Case{
    .{ "unittest", "EF.s\n======\nERROR: test_boom (test_a.T.test_boom)\n----------------------------------------------------------------------\nTraceback (most recent call last):\n  File \"/w/test_a.py\", line 5, in test_boom\n    def test_boom(self): {}['x']\n                         ~~^^^^^\nKeyError: 'x'\n\n======\nFAIL: test_late (test_a.T.test_late)\n----------------------------------------------------------------------\nTraceback (most recent call last):\n  File \"/w/test_a.py\", line 4, in test_late\nAssertionError: False is not true\n\n----------------------------------------------------------------------\nRan 4 tests in 0.001s\n\nFAILED (failures=1, errors=1, skipped=1)\n", false, "2 of 3 failed   test_boom: KeyError: 'x'" },
    .{ "unittest, one", "F\n======\nFAIL: test_late (test_a.T.test_late)\n----------------------------------------------------------------------\nTraceback (most recent call last):\n  File \"/w/test_a.py\", line 4, in test_late\n    self.assertTrue(x)\nAssertionError: False is not true\n\n----------------------------------------------------------------------\nRan 4 tests in 0.001s\n\nFAILED (failures=1)\n", false, "1 of 4 failed   test_late: False is not true" },
    .{ "unittest, well", "....\n----------------------------------------------------------------------\nRan 12 tests in 0.001s\n\nOK (skipped=2, expected failures=1)\n", true, "9 passed" },
    .{ "node", "✔ adds (0.983613ms)\n✖ one mail only (1.350787ms)\nℹ tests 2\nℹ suites 0\nℹ pass 1\nℹ fail 1\nℹ cancelled 0\n\n✖ failing tests:\n\ntest at a.test.js:1:72\n✖ one mail only (1.350787ms)\n  AssertionError [ERR_ASSERTION]: Expected values to be strictly equal:\n  \n  2 !== 1\n  \n      at Test.run (node:internal/test_runner/test:1402:25)\n", false, "1 of 2 failed   one mail only: 2 !== 1" },
    .{ "node, TAP", "TAP version 13\n# Subtest: one mail only\nnot ok 2 - one mail only\n  ---\n  duration_ms: 0.72\n  error: |-\n    Expected values to be strictly equal:\n    \n    2 !== 1\n    \n  code: 'ERR_ASSERTION'\n  ...\n1..2\n# tests 2\n# pass 1\n# fail 1\n", false, "1 of 2 failed   one mail only: 2 !== 1" },
    .{ "bun", "a.test.js:\n1 | test('one mail only')\n    ^\nerror: expect(received).toBe(expected)\n\nExpected: 1\nReceived: 2\n\n      at <anonymous> (/w/a.test.js:1:94)\n(fail) one mail only [11.50ms]\n\n 1 pass\n 1 fail\n 1 expect() calls\nRan 2 tests across 1 file. [47.00ms]\n", false, "1 of 2 failed   one mail only: expected 1, got 2" },
    .{ "go", "--- FAIL: TestLate (0.00s)\n    a_test.go:4: got 2 mails, want 1\nFAIL\nFAIL\tx\t0.001s\nFAIL\n", false, "1 failed   TestLate: got 2 mails, want 1" },
    .{ "go -v", "=== RUN   TestOne\n--- PASS: TestOne (0.00s)\n=== RUN   TestTwo\n--- PASS: TestTwo (0.00s)\nPASS\nok  \tx\t0.001s\n", true, "2 passed" },
    .{ "go, well", "ok  \tx\t0.001s\nok  \tx/y\t(cached)\n?   \tx/z\t[no test files]\n", true, "2 packages passed" },
    .{ "cargo", "running 3 tests\ntest boom ... FAILED\n\nfailures:\n\n---- late stdout ----\n\nthread 'late' (3161383) panicked at src/lib.rs:2:20:\nassertion `left == right` failed\n  left: 2\n right: 1\n\n\nfailures:\n    late\n\ntest result: FAILED. 1 passed; 2 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.00s\n\nerror: test failed, to rerun pass `--lib`\n", false, "2 of 3 failed   late: left 2, right 1" },
    .{ "cargo, two parts", "test result: ok. 5 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.00s\n\ntest result: ok. 7 passed; 0 failed; 1 ignored; 0 measured; 0 filtered out; finished in 0.00s\n", true, "12 passed" },
    .{ "zig build", "error: 'cli.keys.test.the mouse' failed:\n       expected 8, found 7\n       /usr/lib/zig/std/testing.zig:93:17: 0x2e36f29 in expectEqualInner (std.zig)\nfailed command: test\n\nBuild Summary: 10/13 steps succeeded (1 failed); 506/510 tests passed (1 skipped, 3 failed)\n", false, "3 of 509 failed   the mouse: expected 8, found 7" },
    .{ "zig build, well", "Build Summary: 13/13 steps succeeded; 502/503 tests passed (1 skipped)\n", true, "502 passed" },
    .{ "zig test", "1/2 a.test.one...OK\n2/2 a.test.late after a month...expected 4, found 5\nFAIL (TestExpectedEqual)\n/usr/lib/zig/std/testing.zig:93:17: 0x1 in expectEqualInner (std.zig)\n1 passed; 0 skipped; 1 failed.\n", false, "1 of 2 failed   late after a month: expected 4, found 5" },
    .{ "ctest", "50% tests passed, 1 tests failed out of 2\n\nThe following tests FAILED:\n\t  2 - late (Failed)\nErrors while running CTest\n", false, "1 of 2 failed   late" },
    .{ "ctest, well", "100% tests passed, 0 tests failed out of 2\n", true, "2 passed" },
    .{ "pytest", "=================================== FAILURES ===================================\n__________________________________ test_late ___________________________________\n\n    def test_late():\n>       assert late(31)\nE       assert False\nE        +  where False = late(31)\n\ntest_a.py:4: AssertionError\n=========================== short test summary info ============================\nFAILED test_a.py::test_late - assert False\n========================= 1 failed, 3 passed, 2 warnings in 0.02s =========================\n", false, "1 of 4 failed   test_late: assert False" },
    .{ "pytest -q", "....                                                                     [100%]\n4 passed in 0.01s\n", true, "4 passed" },
    .{ "jest", "  ● mail › one mail only\n\n    expect(received).toBe(expected) // Object.is equality\n\n    Expected: 1\n    Received: 2\n\nTest Suites: 1 failed, 1 total\nTests:       1 failed, 14 passed, 15 total\nTime:        0.5 s\n", false, "1 of 15 failed   one mail only: expected 1, got 2" },
    .{ "vitest", " FAIL  a.test.js > mail > one mail only\nAssertionError: expected 2 to be 1 // Object.is equality\n\n Test Files  1 failed (1)\n      Tests  1 failed | 3 passed (4)\n", false, "1 of 4 failed   one mail only: expected 2 to be 1" },
    .{ "a compiler", "src/a.c:3:5: error: expected ';' before 'return'\n    3 |     return 0;\nmake: *** [Makefile:2: all] Error 1\n", false, "exit 1   src/a.c:3: expected ';' before 'return'" },
    .{ "no such program", "bash: line 1: frob: command not found\n", false, "exit 1   bash: line 1: frob: command not found" },
    .{ "nothing said", "", false, "exit 1" },
    .{ "a command", "a.py\nb.py\n", true, "" },
    .{ "words that look like it", "3 passes were made\nI think 4 passed in the end\nOK\n", true, "" },
};

test "outcome: what each test program wrote becomes one line" {
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for (cases) |x| {
        const got = if (try outcome.read(a, x[1], "exit 1", x[2])) |l| try outcome.join(a, l) else "";
        errdefer std.debug.print("{s}\n", .{x[0]});
        try testing.expectEqualStrings(x[3], got);
        if (got.len == 0) continue;
        // and it is found again in what a step shows
        const s = outcome.split(try std.mem.concat(a, u8, &.{ got, "\nmore\n" }), x[2]).?;
        try testing.expectEqualStrings(got, try outcome.join(a, s));
        try testing.expectEqual(!x[2], s.bad);
    }
    try testing.expect(outcome.split("3 files\nx", true) == null and outcome.split("", false) == null);
    try testing.expectEqualStrings("stopped after 3 s: time ran out", outcome.split("stopped after 3 s: time ran out\nx", false).?.how);
}
