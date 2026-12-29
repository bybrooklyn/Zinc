//! kernels.cpp for the Metal simulator: the .metal files metal.zig embeds, in its order, with
//! every `threadgroup` array of a kernel made static (a section a kernel, so the simulator can
//! fill and measure it), then the table of kernels. gen DIR OUT; DIR holds metal.zig.
const std = @import("std");

/// The kernel a line `kernel void NAME(` begins.
fn kernelName(line: []const u8) ?[]const u8 {
    const pre = "kernel void ";
    if (!std.mem.startsWith(u8, line, pre)) return null;
    const end = std.mem.indexOfScalar(u8, line, '(') orelse return null;
    return line[pre.len..end];
}

/// Whether a line inside a kernel declares threadgroup memory (not a pointer to some).
fn declares(line: []const u8) bool {
    const t = std.mem.trimStart(u8, line, " \t");
    if (!std.mem.startsWith(u8, t, "threadgroup ")) return false;
    const head = t[0 .. std.mem.indexOfAny(u8, t, "[;=(") orelse t.len];
    return std.mem.indexOfScalar(u8, head, '*') == null;
}

fn word(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Whether a line has a pointer or reference that names no address space (`float *x`). Metal refuses
/// it; `thread` is an empty macro here, so clang would not.
pub fn bare(raw: []const u8) bool {
    const line = raw[0 .. std.mem.indexOf(u8, raw, "//") orelse raw.len];
    for ([_][]const u8{ "float", "uint", "int", "uchar", "char", "ushort", "short", "ulong", "half", "bool", "atomic_uint", "atomic_int", "uint3", "uint4", "float4" }) |ty| {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, line, at, ty)) |i| {
            at = i + ty.len;
            if (i > 0 and word(line[i - 1])) continue;
            const rest = std.mem.trimStart(u8, line[at..], " ");
            if (rest.len < 2 or (rest[0] != '*' and rest[0] != '&') or rest[1] == '&') continue;
            const from = if (std.mem.findLastAny(u8, line[0..i], "(,;{<")) |j| j + 1 else 0;
            const named = for ([_][]const u8{ "device ", "constant ", "threadgroup ", "thread " }) |q| {
                if (std.mem.indexOf(u8, line[from..i], q) != null) break true;
            } else false;
            if (!named) return true;
        }
    }
    return false;
}

const Kernel = struct { name: []const u8, nulls: bool = false };

fn translate(out: *std.Io.Writer, src: []const u8, list: *std.ArrayList(Kernel), a: std.mem.Allocator) !void {
    var in: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const line = try std.mem.replaceOwned(u8, a, raw, "[[threadgroup(", "[[tg_mem("); // (threadgroup is a macro here)
        if (kernelName(line)) |n| {
            in = n;
            try list.append(a, .{ .name = n });
        }
        if (in != null and std.mem.endsWith(u8, line, "NULLS, IDX) {")) list.items[list.items.len - 1].nulls = true;
        if (in != null and declares(line)) {
            try out.print("static __attribute__((section(\"tg_{s}\"))) {s}\n", .{ in.?, line });
        } else try out.print("{s}\n", .{line});
        if (std.mem.eql(u8, line, "}")) in = null; // a kernel ends at a brace in the first column
    }
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const cwd = std.Io.Dir.cwd();
    const dir = args[1];
    var text: std.Io.Writer.Allocating = .init(a);
    const out = &text.writer;
    var kernels: std.ArrayList(Kernel) = .empty;
    const list = try cwd.readFileAlloc(init.io, try std.fs.path.join(a, &.{ dir, "metal.zig" }), a, .unlimited);
    const pre = "@embedFile(\"";
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, list, at, pre)) |i| {
        const s = i + pre.len;
        at = std.mem.indexOfScalarPos(u8, list, s, '"') orelse break;
        if (!std.mem.endsWith(u8, list[s..at], ".metal")) continue;
        const path = try std.fs.path.join(a, &.{ dir, list[s..at] });
        try out.print("#line 1 \"{s}\"\n", .{path});
        const src = try cwd.readFileAlloc(init.io, path, a, .unlimited);
        var lines = std.mem.splitScalar(u8, src, '\n');
        var n: usize = 1;
        while (lines.next()) |line| : (n += 1) if (bare(line)) {
            std.debug.print("{s}:{d}: error: a pointer or reference without its address space: {s}\n", .{ path, n, line });
            return error.NoAddressSpace;
        };
        try translate(out, src, &kernels, a);
    }
    try out.writeAll("#include \"thunk.h\"\n");
    for (kernels.items) |k| try out.print("SIM_TG({s})\n", .{k.name});
    try out.writeAll("const SimKernel sim_kernels[] = {\n");
    for (kernels.items) |k| try out.print("    SIM_KERNEL({s}, {}),\n", .{ k.name, k.nulls });
    try out.print("}};\nconst int sim_n_kernels = {d};\n", .{kernels.items.len});
    try cwd.writeFile(init.io, .{ .sub_path = args[2], .data = text.written() });
}

test "a kernel's threadgroup arrays become static, pointers to them stay" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var text: std.Io.Writer.Allocating = .init(arena.allocator());
    var kernels: std.ArrayList(Kernel) = .empty;
    const src =
        \\static inline void h(threadgroup float *p) {
        \\}
        \\kernel void k_a(device float *x [[buffer(0)]], IDX) {
        \\    threadgroup float y[4 * 8];
        \\    threadgroup float *z = y;
        \\}
        \\kernel void k_b(device float *x [[buffer(0)]], NULLS, IDX) {
        \\}
    ;
    try translate(&text.writer, src, &kernels, arena.allocator());
    try std.testing.expectEqualStrings("k_a", kernels.items[0].name);
    try std.testing.expect(!kernels.items[0].nulls and kernels.items[1].nulls);
    try std.testing.expect(std.mem.indexOf(u8, text.written(), "static __attribute__((section(\"tg_k_a\")))     threadgroup float y[4 * 8];\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text.written(), "\n    threadgroup float *z = y;\n") != null);
}

test "a pointer without its address space is refused, products and qualified ones are not" {
    try std.testing.expect(bare("static float f(float *p, device float *q) {"));
    try std.testing.expect(bare("    return ((uint *)q)[x];"));
    try std.testing.expect(!bare("static float f(thread float &p, device const float *q, uint n) {"));
    try std.testing.expect(!bare("    device const ushort *r = (device const ushort *)w + n; // float *x"));
    try std.testing.expect(!bare("    uint a = n * 3, b = uint(a) * c;"));
}
