//! The language servers that are known here (lsp.zig talks to them), and which of them the user has.
//! None is ever fetched: `get` is what the user can type. One that lies in a project is not taken:
//! it would be the project's program and not the user's (on_path.zig).
const std = @import("std");
const on_path = @import("../shell/on_path.zig");
const Allocator = std.mem.Allocator;
const win = @import("builtin").os.tag == .windows;
const mac = @import("builtin").os.tag == .macos;

pub const Server = struct {
    name: []const u8, // as the user knows it
    lang: []const u8,
    ends: []const u8, // of files: "ext id", the id as the protocol has it
    marks: []const u8, // a folder with one of these is a root of its own
    cmds: []const []const u8, // the first whose program is there
    get: []const u8, // how to have it
    init: []const u8 = "null", // initializationOptions
    env: []const u8 = "", // NAME=value before the command
    shy: bool = false, // it knows the uses of a name only in files that it was shown, or has read by itself after minutes
    pure: bool = false, // it only reads the project's files, and runs nothing of it
    after_ms: u16 = 250, // so long after a change nothing more has begun, it is taken to be through
    needs_mb: u32, // measured or, where `tried` is false, said by others
    most_mb: u32, // more than that and it is ended
    tried: bool = false,

    /// The id for a file of its language; null: it is not one.
    pub fn id(s: *const Server, path: []const u8) ?[]const u8 {
        const e = std.fs.path.extension(path);
        if (e.len < 2) return null;
        var it = std.mem.tokenizeAny(u8, s.ends, " ,");
        while (it.next()) |x| {
            const lang = it.next() orelse return null;
            if (std.mem.eql(u8, x, e[1..])) return lang;
        }
        return null;
    }
};

/// The compiler that it runs writes into the sandbox's own cache: the project is read-only for it.
const rust_init = "{\"cargo\":{\"targetDir\":\"/zn-home/.cache/zinc-lsp-target\"},\"numThreads\":4,\"cachePriming\":{\"numThreads\":2},\"files\":{\"watcher\":\"server\"},\"lru\":{\"capacity\":64},";

pub const all = [_]Server{
    .{
        .name = "rust-analyzer",
        .lang = "Rust",
        .ends = "rs rust",
        .marks = "Cargo.toml",
        .cmds = &.{"rust-analyzer"},
        .get = "rustup component add rust-analyzer",
        .init = rust_init ++ "\"checkOnSave\":true}",
        .env = "CARGO_NET_OFFLINE=true CARGO_BUILD_JOBS=2 ",
        .after_ms = 300, // (cargo check begins some 70 ms after a change)
        .needs_mb = 600, // and 8 for each crate (`needs`)
        .most_mb = 6144,
        .tried = true,
    },
    .{
        .name = "clangd",
        .lang = "C and C++",
        .ends = "c c, h c, cpp cpp, cc cpp, cxx cpp, hpp cpp, hh cpp, hxx cpp, cu cuda-cpp",
        .marks = "compile_commands.json compile_flags.txt .clangd",
        .cmds = &.{"clangd --background-index --log=error -j=4 --pch-storage=disk --limit-results=200"},
        .get = if (mac) "xcode-select --install" else "your system's package clang or clangd",
        .init = "{\"clangdFileStatus\":true}",
        .shy = true,
        .pure = true,
        .after_ms = 100,
        .needs_mb = 400,
        .most_mb = 3072,
        .tried = true,
    },
    .{
        .name = "zls",
        .lang = "Zig",
        .ends = "zig zig, zon zig",
        .marks = "build.zig",
        .cmds = &.{"zls"},
        .shy = true,
        .get = "zigtools.org/zls/install, the version of your zig",
        .needs_mb = 400,
        .most_mb = 2048,
    },
    .{
        .name = "gopls",
        .lang = "Go",
        .ends = "go go",
        .marks = "go.work go.mod",
        .cmds = &.{"gopls"},
        .get = "go install golang.org/x/tools/gopls@latest",
        .env = "GOFLAGS=-mod=readonly GOPROXY=off ",
        .needs_mb = 800,
        .most_mb = 3072,
    },
    .{
        .name = "typescript-language-server",
        .lang = "TypeScript, JavaScript",
        .ends = "ts typescript, mts typescript, cts typescript, tsx typescriptreact, js javascript, mjs javascript, cjs javascript, jsx javascriptreact",
        .marks = "tsconfig.json jsconfig.json package.json",
        .cmds = &.{ "tsgo --lsp --stdio", "typescript-language-server --stdio" },
        .get = "npm install -g typescript-language-server typescript",
        .needs_mb = 600,
        .most_mb = 3072,
    },
    .{
        .name = "pyright",
        .lang = "Python",
        .ends = "py python, pyi python",
        .marks = "pyproject.toml setup.py requirements.txt",
        .cmds = &.{ "basedpyright-langserver --stdio", "pyright-langserver --stdio", "ty server" },
        .get = "uv tool install basedpyright, or npm install -g pyright",
        .needs_mb = 400,
        .most_mb = 2048,
    },
    .{
        .name = "sourcekit-lsp",
        .lang = "Swift",
        .ends = "swift swift",
        .marks = "Package.swift",
        .cmds = &.{"sourcekit-lsp"},
        .get = if (mac) "xcode-select --install" else "comes with Swift, swift.org/install",
        .needs_mb = 600,
        .most_mb = 3072,
    },
};

/// How a server starts in this project: what it will need, which grows with it, and what it can do
/// without when there is not enough for all of it.
pub const Fit = struct {
    mb: u32, // it needs so much
    init: []const u8 = "",
    own_crates: bool = false,
};

const cargo_mb = 900; // the compiler, two at a time

/// Null: `free` MB are not enough.
pub fn fit(a: Allocator, io: std.Io, s: *const Server, dir: []const u8, cache: []const u8, home: []const u8, free: u32) !union(enum) { ok: Fit, needs: u32 } {
    if (!std.mem.eql(u8, s.name, "rust-analyzer")) return if (free < s.needs_mb) .{ .needs = s.needs_mb } else .{ .ok = .{ .mb = s.needs_mb } };
    const lock = std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ dir, "Cargo.lock" }), a, .limited(8 << 20)) catch "";
    const crates: u32 = @intCast(@min(std.mem.count(u8, lock, "[[package]]"), 5000));
    const mb = s.needs_mb + 8 * crates;
    if (free < mb) return .{ .needs = mb };
    const whole = free >= mb + cargo_mb;
    return .{
        .ok = .{
            .mb = if (whole) mb + cargo_mb else mb,
            .init = if (whole) s.init else rust_init ++ "\"checkOnSave\":false}", // its own look finds most errors, but not who borrows what
            .own_crates = try unpacked(a, io, lock, try std.fs.path.join(a, &.{ cache, ".cargo/registry/src" })) > try unpacked(a, io, lock, try std.fs.path.join(a, &.{ home, ".cargo/registry/src" })),
        },
    };
}

/// How many of the crates in a Cargo.lock lie there.
fn unpacked(a: Allocator, io: std.Io, lock: []const u8, src: []const u8) !usize {
    var top = std.Io.Dir.cwd().openDir(io, src, .{ .iterate = true }) catch return 0;
    defer top.close(io);
    var n: usize = 0;
    var dirs = top.iterate();
    while (dirs.next(io) catch null) |d| {
        var it = std.mem.splitSequence(u8, lock, "[[package]]\nname = \"");
        _ = it.next();
        while (it.next()) |x| {
            const name = x[0 .. std.mem.indexOfScalar(u8, x, '"') orelse continue];
            const v = "version = \"";
            const at = (std.mem.indexOf(u8, x, v) orelse continue) + v.len;
            const ver = x[at .. std.mem.indexOfScalarPos(u8, x, at, '"') orelse continue];
            top.access(io, try std.fmt.allocPrint(a, "{s}/{s}-{s}", .{ d.name, name, ver }), .{}) catch continue;
            n += 1;
        }
    }
    return n;
}

test "lsp servers: rust-analyzer needs more for each crate, does without the compiler when memory is short, and has the crates that are there" {
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const top = try t.dir.realPathFileAlloc(io, ".", a);
    const cache = try std.fs.path.join(a, &.{ top, "c" });
    const home = try std.fs.path.join(a, &.{ top, "h" });
    for ([_][]const u8{ "p", "c/.cargo/registry/src/i/serde-1.0.2", "c/.cargo/registry/src/i/syn-2.0.0", "h/.cargo/registry/src/i/serde-1.0.2" }) |d| try t.dir.createDirPath(io, d);
    try t.dir.writeFile(io, .{ .sub_path = "p/Cargo.lock", .data = "version = 4\n\n[[package]]\nname = \"serde\"\nversion = \"1.0.2\"\n\n[[package]]\nname = \"syn\"\nversion = \"2.0.0\"\n" });
    const dir = try std.fs.path.join(a, &.{ top, "p" });
    const s = &all[0];
    const full = (try fit(a, io, s, dir, cache, home, 8000)).ok;
    try std.testing.expect(full.mb == 616 + cargo_mb and full.own_crates and std.mem.indexOf(u8, full.init, "checkOnSave\":true") != null);
    const less = (try fit(a, io, s, dir, home, cache, 700)).ok;
    try std.testing.expect(less.mb == 616 and !less.own_crates and std.mem.indexOf(u8, less.init, "checkOnSave\":false") != null);
    _ = try std.json.parseFromSliceLeaky(std.json.Value, a, less.init, .{});
    try std.testing.expectEqual(@as(u32, 616), (try fit(a, io, s, dir, cache, home, 600)).needs);
    try std.testing.expectEqual(@as(u32, 400), (try fit(a, io, &all[1], dir, cache, home, 399)).needs);
}

/// (tests) A server in place of all of these, and how it starts.
pub const Stand = struct { s: *const Server, cmd: []const u8 };
pub var stand_in: if (is_test) ?Stand else void = if (is_test) null else {};
const is_test = @import("builtin").is_test;

/// The one for this file; null: its language has none here.
pub fn of(path: []const u8) ?*const Server {
    if (is_test) if (stand_in) |x| return if (x.s.id(path) != null) x.s else null;
    for (&all) |*s| if (s.id(path) != null) return s;
    return null;
}

/// The command that starts it, its program by its whole path; null: the user does not have it.
pub fn command(a: Allocator, io: std.Io, s: *const Server) !?[]const u8 {
    if (win) return null;
    if (is_test) if (stand_in) |x| return x.cmd;
    for (s.cmds) |c| {
        const n = std.mem.indexOfScalar(u8, c, ' ') orelse c.len;
        const p = on_path.which(a, c[0..n]) orelse continue;
        if (std.mem.eql(u8, c[0..n], "rust-analyzer") and !try real(a, io, p)) continue;
        return try std.mem.concat(a, u8, &.{ "exec env ", s.env, "nice -n 15 ", c });
    }
    return null;
}

/// rustup puts a link of this name on PATH whether its toolchain has the program or not.
fn real(a: Allocator, io: std.Io, p: []const u8) !bool {
    const at = std.Io.Dir.cwd().realPathFileAlloc(io, p, a) catch return false;
    if (!std.mem.startsWith(u8, std.fs.path.basename(at), "rustup")) return true;
    const home = if (std.c.getenv("RUSTUP_HOME")) |h| std.mem.span(h) else try std.fs.path.join(a, &.{ std.mem.span(std.c.getenv("HOME") orelse return false), ".rustup" });
    var d = std.Io.Dir.cwd().openDir(io, try std.fs.path.join(a, &.{ home, "toolchains" }), .{ .iterate = true }) catch return false;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        d.access(io, try std.fs.path.join(a, &.{ e.name, "bin/rust-analyzer" }), .{}) catch continue;
        return true;
    }
    return false;
}

test "lsp servers: which one a file has" {
    const eq = std.testing.expectEqualStrings;
    for ([_][3][]const u8{
        .{ "a/b.rs", "rust-analyzer", "rust" },
        .{ "x.h", "clangd", "c" },
        .{ "x.hpp", "clangd", "cpp" },
        .{ "x.tsx", "typescript-language-server", "typescriptreact" },
        .{ "x.py", "pyright", "python" },
        .{ "Package.swift", "sourcekit-lsp", "swift" },
    }) |t| {
        const s = of(t[0]).?;
        try eq(t[1], s.name);
        try eq(t[2], s.id(t[0]).?);
    }
    for ([_][]const u8{ "a.md", "Makefile", "rs", ".rs", "x.typescript" }) |p| try std.testing.expect(of(p) == null);
    for (&all) |*s| {
        try std.testing.expect(s.needs_mb < s.most_mb and s.cmds.len > 0 and s.get.len > 0);
        var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer ar.deinit();
        _ = try std.json.parseFromSliceLeaky(std.json.Value, ar.allocator(), s.init, .{});
    }
}
