//! The language servers that are known here (lsp.zig talks to them), and which of them the user has.
//! None is ever fetched: `get` is what the user can type. One that lies in a project is not taken:
//! it would be the project's program and not the user's (on_path.zig).
const std = @import("std");
const on_path = @import("on_path.zig");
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

/// Where a server may write: the project is read-only for it.
const target = "/zn-home/.cache/zinc-lsp-target";

pub const all = [_]Server{
    .{
        .name = "rust-analyzer",
        .lang = "Rust",
        .ends = "rs rust",
        .marks = "Cargo.toml",
        .cmds = &.{"rust-analyzer"},
        .get = "rustup component add rust-analyzer",
        .init = "{\"cargo\":{\"targetDir\":\"" ++ target ++ "\"},\"checkOnSave\":true,\"numThreads\":4,\"cachePriming\":{\"numThreads\":2},\"files\":{\"watcher\":\"server\"},\"lru\":{\"capacity\":64}}",
        .env = "CARGO_NET_OFFLINE=true ",
        .after_ms = 300, // (cargo check begins some 70 ms after a change)
        .needs_mb = 1200,
        .most_mb = 4096,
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
        .lang = "TypeScript and JavaScript",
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
