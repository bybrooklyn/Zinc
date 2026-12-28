# Zig: old names and their 0.17 replacements

| Old | Now |
|---|---|
| `std.heap.GeneralPurposeAllocator` | `init.gpa`; by hand `std.heap.DebugAllocator(.{}) = .init` (marked deprecated for `SafeAllocator` in 0.17) |
| `std.ArrayList(T).init(a)` | `.empty`, allocator per call; `std.array_list.Managed(T)` still compiles |
| `std.AutoArrayHashMap(K, V)` | `std.array_hash_map.Auto(K, V) = .empty` |
| `std.BoundedArray` | `var l: std.ArrayList(T) = .initBuffer(&buf); try l.appendBounded(x);` |
| `std.io.fixedBufferStream` | `var w: std.Io.Writer = .fixed(&buf);`, `var r: std.Io.Reader = .fixed(text);` |
| growing writer | `var a: std.Io.Writer.Allocating = .init(gpa);` use `&a.writer`, read `a.written()` |
| `std.json.stringify` | `std.json.Stringify.value(v, .{}, writer)` |
| `std.mem.split` / `tokenize` | `splitScalar`, `splitSequence`, `splitAny`, `tokenizeScalar`, `tokenizeAny` |
| `std.mem.trimLeft` / `trimRight` | `trimStart` / `trimEnd` |
| `std.net` | `std.Io.net` |
| `std.rand` | `std.Random` |
| `std.Thread.Pool`, `WaitGroup` | `std.Io.Group`: `g.async(io, f, .{}); try g.await(io);` |
| `std.process.getEnvVarOwned` | `init.environ_map.get("HOME")` |
| `std.meta.fields(T)` | `@typeInfo(T).@"struct".field_names` |
| `@enumFromInt` / `@intFromEnum` | `@fromBackingInt` / `@backingInt` (old ones deprecated) |
| `errdefer \|err\|` | removed: `catch \|err\|` around an inner function |
| PriorityQueue `init` / `add` / `remove` | `.empty`, `push(gpa, x)`, `pop()` |

```zig
const std = @import("std");

test "the table's forms" {
    const gpa = std.testing.allocator;

    var debug: std.heap.DebugAllocator(.{}) = .init;
    defer _ = debug.deinit();
    _ = debug.allocator();

    var m: std.array_hash_map.Auto(u32, u32) = .empty;
    defer m.deinit(gpa);
    try m.put(gpa, 1, 2);

    var four: [4]u8 = undefined;
    var l: std.ArrayList(u8) = .initBuffer(&four);
    try l.appendBounded(1);

    var a: std.Io.Writer.Allocating = .init(gpa);
    defer a.deinit();
    try std.json.Stringify.value(.{ .a = 1 }, .{}, &a.writer);
    try std.testing.expectEqualStrings("{\"a\":1}", a.written());

    var q: std.PriorityQueue(u32, void, order) = .empty;
    defer q.deinit(gpa);
    try q.push(gpa, 2);
    try std.testing.expectEqual(2, q.pop());

    var g: std.Io.Group = .init;
    g.async(std.testing.io, nothing, .{});
    try g.await(std.testing.io);
}

fn order(_: void, x: u32, y: u32) std.math.Order {
    return std.math.order(x, y);
}

fn nothing() void {}
```
