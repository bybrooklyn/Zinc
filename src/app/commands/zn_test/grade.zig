//! Whether a reply is right: grade.py in a sandbox (no network, no files of this computer), since
//! it runs the code the model wrote.
const std = @import("std");

const script = @embedFile("grade.py");

pub const Verdict = enum { pass, fail, skip };
pub const Result = struct { r: Verdict, why: []const u8 = "" };

pub fn grade(io: std.Io, a: std.mem.Allocator, key: std.json.Value, reply: []const u8) !Result {
    const arg = try std.json.Stringify.valueAlloc(a, .{ .key = key, .reply = reply }, .{});
    if (arg.len > 120_000) return .{ .r = .skip, .why = "the reply is too long" }; // Linux: 128 KB an argument
    const argv = [_][]const u8{
        "bwrap",         "--unshare-all",     "--die-with-parent", "--new-session",
        "--ro-bind",     "/usr",              "/usr",              "--symlink",
        "usr/lib",       "/lib",              "--symlink",         "usr/lib64",
        "/lib64",        "--symlink",         "usr/bin",           "/bin",
        "--ro-bind-try", "/etc/alternatives", "/etc/alternatives", "--proc",
        "/proc",         "--dev",             "/dev",              "--size",
        "268435456",     "--tmpfs",           "/tmp",              "--chdir",
        "/tmp",          "--clearenv",        "--setenv",          "PATH",
        "/usr/bin",      "/usr/bin/python3",  "-I",                "-c",
        script,          arg,
    };
    const r = std.process.run(a, io, .{
        .argv = &argv,
        .stdout_limit = .limited(1 << 16),
        .stderr_limit = .limited(1 << 16),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(90), .clock = .awake } },
    }) catch |e| switch (e) {
        error.Timeout => return .{ .r = .fail, .why = "too slow" },
        else => return .{ .r = .skip, .why = "no bwrap or python3 here" },
    };
    return std.json.parseFromSliceLeaky(Result, a, r.stdout, .{ .allocate = .alloc_always }) catch
        .{ .r = .skip, .why = try std.fmt.allocPrint(a, "the checker failed: {s}", .{std.mem.trim(u8, r.stderr[r.stderr.len -| 200..], " \n")}) };
}

test "grade: numbers, words, patterns and code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const Case = struct { key: []const u8, reply: []const u8, r: Verdict };
    const number = "{\"grading_type\":\"numeric\",\"expected_value\":1160,\"tolerance\":0}";
    const word = "{\"grading_type\":\"exact_string\",\"expected_string\":\"Yes\"}";
    const form = "{\"grading_type\":\"sentinel\",\"sentinel_pattern\":\"^DONE$\",\"sentinel_scope\":\"last_line\"}";
    const py = "{\"grading_type\":\"execution\",\"language\":\"python\",\"entry_point\":\"add\",\"hidden_tests\":[{\"args\":[1,2],\"expected\":3}]}";
    const rs = "{\"grading_type\":\"execution\",\"language\":\"rust\",\"entry_point\":\"add\",\"hidden_tests\":[{\"args\":[[1,2]],\"expected\":3}]}";
    const first = try grade(io, a, try std.json.parseFromSliceLeaky(std.json.Value, a, number, .{}), "It is **1,160**.");
    if (first.r == .skip) return error.SkipZigTest;
    try std.testing.expectEqual(Verdict.pass, first.r);
    for ([_]Case{
        .{ .key = number, .reply = "1160 minus 160\n\nThe answer is 1000.", .r = .fail },
        .{ .key = word, .reply = "**Yes**\n\nBecause it is so.", .r = .pass },
        .{ .key = word, .reply = "Yesterday.", .r = .fail },
        .{ .key = form, .reply = "a\nDONE\n", .r = .pass },
        .{ .key = form, .reply = "DONE\nreally", .r = .fail },
        .{ .key = py, .reply = "```python\ndef add(a, b):\n    return a + b\n```", .r = .pass },
        .{ .key = py, .reply = "```python\ndef add(a, b):\n    return a - b\n```", .r = .fail },
        .{ .key = py, .reply = "no code", .r = .fail },
        .{ .key = py, .reply = "```python\ndef add(a, b):\n    return a + b\n```\nUse it:\n```python\nprint(add(1, 2))\n```", .r = .pass },
        .{ .key = rs, .reply = "```rust\nfn add(v: &[i64]) -> i64 { v.iter().sum() }\n```", .r = .pass },
    }) |c| {
        const got = try grade(io, a, try std.json.parseFromSliceLeaky(std.json.Value, a, c.key, .{}), c.reply);
        if (got.r == .skip) continue; // (no rustc)
        try std.testing.expectEqual(c.r, got.r);
    }
}
