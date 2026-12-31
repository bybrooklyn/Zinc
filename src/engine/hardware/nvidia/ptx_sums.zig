//! kernels/ptx.sums: for each committed PTX file the SHA-256 of the kernel sources it was built from
//! and its own, so that neither changes without the other. `zig build ptx` writes it, ptx_pin_test.zig
//! compares. Comments and spacing do not count: a change there needs no CUDA compiler.
const std = @import("std");
const pin = @import("ptx_pin.zig");
const Sha = std.crypto.hash.sha2.Sha256;

pub const dir_path = "src/engine/hardware/nvidia/kernels";
pub const file_name = "ptx.sums";

/// The file's text for what lies in `dir` now.
pub fn render(io: std.Io, a: std.mem.Allocator, dir: std.Io.Dir) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    for (pin.pins) |p| {
        var sources: Sha = .init(.{});
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        try addSource(io, a, dir, p.src, &seen, &sources);
        var ptx: [32]u8 = undefined;
        Sha.hash(try dir.readFileAlloc(io, p.file, a, .limited(64 << 20)), &ptx, .{});
        try w.writer.print("{s} {x} {x}\n", .{ p.file, sources.finalResult(), ptx });
    }
    return w.written();
}

/// `path` and every file it includes, each once.
fn addSource(io: std.Io, a: std.mem.Allocator, dir: std.Io.Dir, path: []const u8, seen: *std.StringHashMapUnmanaged(void), h: *Sha) !void {
    if ((try seen.getOrPut(a, path)).found_existing) return;
    const text = try code(a, try dir.readFileAlloc(io, path, a, .limited(4 << 20)));
    h.update(path);
    h.update("\n");
    h.update(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        const at = "#include \"";
        if (!std.mem.startsWith(u8, l, at)) continue;
        const name = l[at.len .. std.mem.indexOfScalarPos(u8, l, at.len, '"') orelse continue];
        if (std.mem.eql(u8, name, "zinc_hip_compat.h")) continue; // (AMD's build only)
        const beside = if (std.fs.path.dirname(path)) |d| try std.fmt.allocPrint(a, "{s}/{s}", .{ d, name }) else name;
        dir.access(io, beside, .{}) catch {
            try addSource(io, a, dir, name, seen, h);
            continue;
        };
        try addSource(io, a, dir, beside, seen, h);
    }
}

/// C without its comments, and with one space or line end for each run of them.
fn code(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var gap: u8 = '\n'; // what stands before the next character: 0 for nothing
    while (i < s.len) {
        if (std.mem.startsWith(u8, s[i..], "//")) {
            i = std.mem.indexOfScalarPos(u8, s, i, '\n') orelse s.len;
        } else if (std.mem.startsWith(u8, s[i..], "/*")) {
            i = if (std.mem.indexOfPos(u8, s, i + 2, "*/")) |e| e + 2 else s.len;
            if (gap == 0) gap = ' ';
        } else if (std.ascii.isWhitespace(s[i])) {
            if (s[i] == '\n') gap = '\n' else if (gap == 0) gap = ' ';
            i += 1;
        } else {
            if (gap != 0 and out.items.len > 0) try out.append(a, gap);
            gap = 0;
            const from = i;
            i += 1;
            if (s[from] == '"') { // a text, whole
                while (i < s.len and s[i] != '"' and s[i] != '\n') i += if (s[i] == '\\') 2 else 1;
                i = @min(i + 1, s.len);
            }
            try out.appendSlice(a, s[from..i]);
        }
    }
    return out.items;
}

test "comments and spacing do not count, code does" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const x = try code(a, "#include \"a.cuh\" // why\n\nint  f(/* n */ int n) {\n    return n; }\n");
    try std.testing.expectEqualStrings("#include \"a.cuh\"\nint f( int n) {\nreturn n; }", x);
    try std.testing.expectEqualStrings(x, try code(a, "/* new */\n#include \"a.cuh\"\nint f( int n) {\n\treturn n; } // end"));
    try std.testing.expectEqualStrings("p(\"a // b  \\\" c\");", try code(a, "p(\"a // b  \\\" c\");"));
}
