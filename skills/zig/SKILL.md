---
name: zig
description: Zig 0.17 code, build.zig and compile errors. Use before writing or fixing any .zig file or build.zig.
---
# Zig 0.17

Most Zig code you remember is older and no longer compiles. Check `zig version` and `minimum_zig_version` in `build.zig.zon`. These notes are for 0.17.

**"root source file struct 'X' has no member named 'Y'" means the API moved or went.** Do not guess a second name. Look it up in the std folder that `zig env` prints (`std_dir`): `grep -n "pub fn readFileAlloc" $STD/Io/Dir.zig`. More old-to-new names: [old-to-new.md](old-to-new.md).

## 1. main, io, stdout

Everything that touches files, time, processes or locks takes an `io`. `std.io`, `std.fs.cwd` and `std.fs.File` are gone.

```zig
const std = @import("std");

// WRONG: const out = std.io.getStdOut().writer();
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator(); // freed at exit; init.gpa for the rest
    const args = try init.minimal.args.toSlice(arena); // not std.process.argsAlloc

    var buf: [1024]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &buf);
    const out = &fw.interface;
    try out.print("{d} args\n", .{args.len});
    try out.flush(); // without this nothing appears
}
```

## 2. Lists and maps: no allocator stored, pass it each time

```zig
const std = @import("std");

test "list and maps" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList(u32) = .empty; // WRONG: .init(gpa), or .{}
    defer list.deinit(gpa);
    try list.append(gpa, 1);
    try std.testing.expectEqual(1, list.pop());

    var m: std.StringHashMapUnmanaged(u32) = .empty;
    defer m.deinit(gpa);
    try m.put(gpa, "a", 1);

    var managed = std.AutoHashMap(u32, u32).init(gpa); // this one still keeps it
    defer managed.deinit();
    try managed.put(1, 2);
}
```

## 3. Files and processes

```zig
const std = @import("std");

test "files and processes" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir; // in a program: std.Io.Dir.cwd()

    try dir.createDirPath(io, "a/b"); // was makePath
    try dir.writeFile(io, .{ .sub_path = "a/x.txt", .data = "one\ntwo\n" });
    const text = try dir.readFileAlloc(io, "a/x.txt", gpa, .limited(1 << 20));
    defer gpa.free(text);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n'); // was trimRight
    try std.testing.expectEqualStrings("one", lines.next().?);

    // std.process.Child.init is gone
    const r = try std.process.run(gpa, io, .{ .argv = &.{ "echo", "hi" } });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    try std.testing.expectEqualStrings("hi\n", r.stdout);
    var child = try std.process.spawn(io, .{ .argv = &.{"true"} });
    _ = try child.wait(io);
}
```

## 4. Time, locks, tasks

```zig
const std = @import("std");

fn one() u32 {
    return 1;
}

test "time, lock, task" {
    const io = std.testing.io;
    const start = std.Io.Timestamp.now(io, .awake); // std.time.milliTimestamp is gone
    try io.sleep(.fromMilliseconds(1), .awake); // was std.Thread.sleep
    try std.testing.expect(start.untilNow(io, .awake).toMilliseconds() >= 1);

    var m: std.Io.Mutex = .init; // was std.Thread.Mutex
    try m.lock(io);
    m.unlock(io);

    var f = io.async(one, .{}); // there is no async/await keyword
    try std.testing.expectEqual(1, f.await(io));
}
```

## 5. Language changes

```zig
const std = @import("std");

const P = struct {
    x: u8,
    pub fn format(p: P, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("x={d}", .{p.x});
    }
};

test "language" {
    const zeros: [3]u8 = @splat(0); // WRONG: [_]u8{0} ** 3   (`**` is removed)
    try std.testing.expectEqual(0, zeros[2]);

    var big: u32 = 200;
    _ = &big;
    const small: u8 = @intCast(big); // one argument; the type comes from the left
    try std.testing.expectEqual(200, small);

    var buf: [8]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, "{f}", .{P{ .x = 1 }}); // {f} calls format
    try std.testing.expectEqualStrings("x=1", s);

    // @typeInfo keeps parallel arrays: there is no .fields
    const info = @typeInfo(P).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        try std.testing.expectEqualStrings("x", name);
        try std.testing.expect(T == u8);
    }
    const U4 = @Int(.unsigned, 4); // was std.meta.Int / @Type
    try std.testing.expectEqual(15, std.math.maxInt(U4));
}
```

Also gone: `usingnamespace`, `@cImport` (use the `translate-c` package in build.zig).

## 6. build.zig

```zig build
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{}); // -Doptimize=debug|safe|fast|small

    // WRONG: addExecutable(.{ .root_source_file = ... })
    const exe = b.addExecutable(.{
        .name = "app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true, // was exe.linkLibC()
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs(); // WRONG: if (b.args) |a| run.addArgs(a);
    b.step("run", "Run the app").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = exe.root_module });
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(tests).step);
    if (optimize == .debug) {} // was .Debug
}
```

Libraries: `b.addLibrary(.{ .linkage = .static, ... })`, not `addStaticLibrary`.

## 7. Build, test, read errors

- `zig build`, `zig build test`, `zig test file.zig --test-filter "part of a name"`, `zig fmt --check .`
- Read the FIRST error and its `note:` lines; later ones often follow from it.
- Unused locals and parameters, and a `var` never changed, are errors. Use `const`, or delete it.
- Only code that is reached gets analyzed: a function no test calls can hide errors. Call it from a test.
- Tests use `std.testing.allocator`: it fails the test on a leak. Free with `defer` right after the allocation.
