//! places.zig for Windows: paths with a drive, either slash, names in any case, and the folders
//! where programs keep logins there. What stands for something else than a file under a drive (a
//! network folder, a device, a stream behind a ":") is left alone: it cannot be told where it leads.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn sep(c: u8) bool {
    return c == '/' or c == '\\';
}

pub fn within(p: []const u8, dir: []const u8) bool {
    const d = std.mem.trimEnd(u8, dir, "/\\");
    if (d.len == 0) return p.len > 0 and sep(p[0]);
    return p.len >= d.len and same(p[0..d.len], d) and (p.len == d.len or sep(p[d.len]));
}

/// The same path but for its slashes and its letters' case. (Windows does so for other alphabets
/// too; here such a path is then "elsewhere", which asks.)
pub fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (std.ascii.toLower(x) != std.ascii.toLower(y) and !(sep(x) and sep(y))) return false;
    return true;
}

/// "C:\" and what is behind it; null: no path from a drive's top.
fn drive(p: []const u8) ?struct { [3]u8, []const u8 } {
    if (p.len < 3 or !std.ascii.isAlphabetic(p[0]) or p[1] != ':' or !sep(p[2])) return null;
    return .{ .{ std.ascii.toUpper(p[0]), ':', '\\' }, p[3..] };
}

/// Whether Windows takes the name as it stands: it drops dots and spaces at the end, and some
/// names are devices in every folder.
fn plain(x: []const u8) bool {
    if (x.len == 0 or x[x.len - 1] == '.' or x[x.len - 1] == ' ' or std.mem.indexOfAny(u8, x, ":*?\"<>|") != null) return false;
    for (x) |c| if (c < 0x20) return false;
    const stem = std.mem.trimEnd(u8, std.mem.sliceTo(x, '.'), " ");
    for ([_][]const u8{ "con", "prn", "aux", "nul", "conin$", "conout$" }) |d| if (std.ascii.eqlIgnoreCase(stem, d)) return false;
    return !(stem.len == 4 and (std.ascii.startsWithIgnoreCase(stem, "com") or std.ascii.startsWithIgnoreCase(stem, "lpt")) and std.ascii.isDigit(stem[3]));
}

/// The real path behind `path` as seen from `base`, links followed and names as they are on the
/// drive; null: it cannot be told.
pub fn real(io: std.Io, a: Allocator, base: []const u8, path: []const u8) Allocator.Error!?[]const u8 {
    const top, const rest = drive(path) orelse blk: {
        if (path.len > 0 and sep(path[0])) return null;
        if (path.len > 1 and path[1] == ':') return null; // "C:x" goes from where that drive last stood
        break :blk drive(base) orelse return null;
    };
    var at: []const u8 = if (drive(path) == null) base else try a.dupe(u8, &top);
    var there = true; // `at` exists
    var it = std.mem.tokenizeAny(u8, if (drive(path) == null) path else rest, "/\\");
    while (it.next()) |x| {
        if (std.mem.eql(u8, x, ".")) continue;
        if (std.mem.eql(u8, x, "..")) {
            if (!there) return null; // a link made meanwhile would lead elsewhere
            at = std.fs.path.dirnameWindows(at) orelse at;
            continue;
        }
        if (!plain(x)) return null;
        const next = try std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, at, "/\\"), "\\", x });
        if (!there) {
            at = next;
            continue;
        }
        at = std.Io.Dir.realPathFileAbsoluteAlloc(io, next, a) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => blk: {
                var b: [16]u8 = undefined;
                if (std.Io.Dir.cwd().readLink(io, next, &b)) |_| return null else |l| if (l == error.NameTooLong) return null; // a link to nothing yet
                there = false;
                break :blk next;
            },
            else => return null,
        };
        if (drive(at) == null) return null; // it leads to a network folder or a device
    }
    return at;
}

/// In the user's folder: programs, not their settings.
pub const programs = [_][]const u8{ "AppData/Local/Programs", "scoop/apps" };

/// Where programs keep logins, private messages, and what was typed and visited.
pub const logins = [_][]const u8{
    "AppData/Local/Google/Chrome",       "AppData/Local/Chromium",                "AppData/Local/Microsoft/Edge",                 "AppData/Local/BraveSoftware",
    "AppData/Local/Vivaldi",             "AppData/Roaming/Mozilla",               "AppData/Roaming/Opera Software",               "AppData/Roaming/Thunderbird",
    "AppData/Roaming/Microsoft/Protect", "AppData/Roaming/Microsoft/Credentials", "AppData/Local/Microsoft/Credentials",          "AppData/Local/Microsoft/Vault",
    "AppData/Roaming/Microsoft/Vault",   "AppData/Roaming/Microsoft/Crypto",      "AppData/Roaming/Microsoft/Windows/PowerShell", "AppData/Roaming/GitHub CLI",
    "AppData/Roaming/gcloud",            "AppData/Roaming/NuGet",                 "AppData/Roaming/discord",                      "AppData/Roaming/Signal",
    "AppData/Roaming/Slack",             "AppData/Roaming/Telegram Desktop",      "AppData/Roaming/Bitwarden",                    "AppData/Local/1Password",
    "AppData/Local/Packages",            "AppData/Roaming/Claude",                "AppData/Local/zinc/conversations",
};

/// Below a drive's top: what the system keeps to itself, and a home's registry file.
pub fn shut(p: []const u8) bool {
    if (p.len < 3) return false;
    for ([_][]const u8{ "Windows/System32/config", "System Volume Information", "$Recycle.Bin", "ProgramData/Microsoft/Crypto", "ProgramData/Microsoft/Vault", "ProgramData/ssh", "Recovery" }) |d| if (within(p[3..], d)) return true;
    return std.ascii.startsWithIgnoreCase(std.fs.path.basenameWindows(p), "ntuser.dat");
}

/// The system's own folders, where nobody has a project.
pub fn ofSystem(p: []const u8) bool {
    if (p.len < 3 or p[1] != ':') return false;
    for ([_][]const u8{ "Windows", "Program Files", "Program Files (x86)", "ProgramData" }) |d| if (within(p[3..], d)) return true;
    return false;
}

const testing = std.testing;

test "places on Windows: slashes, case, and what is no plain name" {
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "C:\\Users\\Me\\p\\a.c", "C:\\Users\\me\\p", true }, .{ "C:/users/me/p", "C:\\Users\\me\\p\\", true }, .{ "C:\\Users\\me\\pq", "C:\\Users\\me\\p", false },
        .{ "D:\\x", "D:\\", true },                             .{ "D:\\x", "C:\\", false },                      .{ "/tmp/x", "/tmp", true },
    }) |t| testing.expectEqual(t[2], within(t[0], t[1])) catch |e| {
        std.debug.print("{s} in {s}\n", .{ t[0], t[1] });
        return e;
    };
    for ([_][]const u8{ "a.txt", ".env", "com10", "console", "a b", "nullable.c" }) |x| try testing.expect(plain(x));
    for ([_][]const u8{ "", "id_rsa.", "id_rsa ", "id_rsa::$DATA", "NUL", "nul.txt", "Com1", "lpt9.log", "a*", "con" }) |x| try testing.expect(!plain(x));
    try testing.expect(shut("C:\\Windows\\System32\\config\\SAM") and shut("C:\\Users\\me\\NTUSER.DAT.LOG1") and !shut("C:\\Windows\\win.ini"));
    try testing.expect(ofSystem("C:\\Program Files\\x") and !ofSystem("C:\\Programs") and !ofSystem("C:\\"));
}

test "places on Windows: by where a path leads" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const Places = @import("places.zig").Places;
    const io = testing.io;
    var t = testing.tmpDir(.{});
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "h/p/src", "h/.ssh", "h/data/other", "h/AppData/Local/Programs/x", "h/AppData/Roaming/GitHub CLI" }) |d| try t.dir.createDirPath(io, d);
    for ([_][]const u8{ "h/p/a.txt", "h/.ssh/config", "h/data/.env" }) |f| try t.dir.writeFile(io, .{ .sub_path = f, .data = "x" });
    const h = try std.fs.path.join(a, &.{ try t.dir.realPathFileAlloc(io, ".", a), "h" });
    const p: Places = .{ .io = io, .root = try std.fs.path.join(a, &.{ h, "p" }), .home = h };
    const T = struct { []const u8, @import("places.zig").Place };
    const up = try std.mem.replaceOwned(u8, a, try std.ascii.allocUpperString(a, h), "\\", "/");
    for ([_]T{
        .{ "src\\x", .inside },                                          .{ "SRC/new.c", .inside },                                            .{ "..\\data\\other", .plain },                  .{ "..\\data/.ENV", .secret },
        .{ "..", .above },                                               .{ "C:\\", if (std.mem.startsWith(u8, h, "C:")) .above else .plain }, .{ "..\\.ssh\\config", .secret },                .{ "..\\.zinc\\x", .hidden },
        .{ "..\\AppData\\Local\\x", .hidden },                           .{ "..\\appdata\\local\\programs\\x", .plain },                       .{ "..\\AppData\\Roaming\\GitHub CLI", .login }, .{ "\\\\box\\share\\x", .unclear },
        .{ "\\\\?\\C:\\x", .unclear },                                   .{ "a.txt::$DATA", .unclear },                                        .{ "a.txt.", .unclear },                         .{ "C:x", .unclear },
        .{ "\\x", .unclear },                                            .{ "NUL", .inside },                                                  .{ "new\\..\\x", .unclear },                     .{ try std.mem.concat(a, u8, &.{ up, "/P/A.TXT" }), .inside },
        .{ try std.mem.concat(a, u8, &.{ h, "/data\\other" }), .plain },
    }) |x| testing.expectEqual(x[1], try p.of(a, p.root, x[0])) catch |e| {
        std.debug.print("{s}\n", .{x[0]});
        return e;
    };
}
