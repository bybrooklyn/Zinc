//! write_file and edit_file of the web chat (docs/29): the coding agent's edit and write code
//! (edit.zig, edits.zig, whole.zig, beneath.zig) on the conversation's workspace. No link is
//! followed and only plain files are touched: what run_code left there cannot lead elsewhere.
const std = @import("std");
const builtin = @import("builtin");
const tool = @import("../tool.zig");
const files = @import("../files/files.zig");
const edit = @import("../files/edit.zig");
const edits = @import("../files/edits.zig");
const whole = @import("../files/whole.zig");
const beneath = @import("../files/beneath.zig");
const line_diff = @import("../files/line_diff.zig");
const project = @import("../files/project.zig");
const ws = @import("../sandbox/sandbox_files.zig");
const sandbox = @import("../sandbox/sandbox.zig");
const Allocator = std.mem.Allocator;
const Obj = std.json.ObjectMap;

/// A file these tools write or change is at most this long.
pub const max_file = 4 << 20;
const max_diff_lines = 200;

pub fn addAll(reg: *tool.Registry) !void {
    try reg.add(.{ .name = "write_file", .description = "Create a file in the workspace, or replace all of it. Use this, not run_code, to write a file.", .schema =
        \\{"type":"object","properties":{"path":{"type":"string","description":"relative to the workspace"},"content":{"type":"string"},"description":{"type":"string","description":"what this call does, 3-8 words, past tense"}},"required":["path","content"]}
    , .verb = "Writing", .subject = "path", .serial = true, .chat = true, .call = write });
    try reg.add(.{ .name = "edit_file", .description = "Change part of a workspace file. old_string must stand in the file once, copied exactly with its indentation: keep it short. For a long block give its first lines as old_string and its last lines as until: all between goes too. Use this for a change, not write_file.", .schema =
        \\{"type":"object","properties":{"path":{"type":"string","description":"relative to the workspace"},"old_string":{"type":"string"},"new_string":{"type":"string"},"until":{"type":"string","description":"the block's last lines, once after old_string"},"description":{"type":"string","description":"what this call does, 3-8 words, past tense"}},"required":["path","old_string","new_string"]}
    , .verb = "Editing", .subject = "path", .serial = true, .chat = true, .call = change });
}

fn no(a: Allocator, comptime fmt: []const u8, args: anytype) !tool.Result {
    const s = try std.fmt.allocPrint(a, fmt, args);
    return .{ .ok = false, .text = s, .summary = s };
}

/// The path inside the workspace; `/work/…` is the workspace as run_code sees it.
fn inside(a: Allocator, in: []const u8) ![]const u8 {
    var p = std.mem.trim(u8, in, " \t\r\n");
    if (std.mem.startsWith(u8, p, "/work/")) p = p["/work/".len..];
    if (p.len == 0 or p[0] == '/' or p[0] == '\\' or p[0] == '~' or (p.len > 1 and p[1] == ':')) return error.BadPath;
    if (p[p.len - 1] == '/' or p[p.len - 1] == '\\') return error.BadPath;
    return files.cleanPath(a, p);
}

const At = struct { dir: std.Io.Dir, io: std.Io, rel: []const u8, old: ?[]const u8 };

/// The workspace, the path in it and what the file holds now (null: there is none).
fn open(c: *tool.Ctx, path: []const u8) !union(enum) { at: At, no: tool.Result } {
    const a = c.arena;
    const store = c.env.store orelse return error.NoFileStore;
    const io = c.env.io orelse return error.NoIo;
    const rel = inside(a, path) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return .{ .no = try no(a, "{s}: give a file's path inside the workspace, without \"..\".", .{path}) },
    };
    var dir = try std.Io.Dir.cwd().openDir(io, try store.workspace(a, c.conversation), .{});
    errdefer dir.close(io);
    const old = read(a, io, dir, rel) catch |e| {
        const r = switch (e) {
            error.OutOfMemory => return e,
            error.AccessDenied, error.SymLinkLoop => try no(a, "{s}: a link stands on this path, and links are not followed.", .{rel}),
            error.NotAFile, error.IsDir => try no(a, "{s} is not a plain file.", .{rel}),
            error.NotDir => try no(a, "{s}: a part of this path is a file, not a folder.", .{rel}),
            error.TooLarge => try no(a, "{s} is larger than {d} MB, too much for the file tools. Use run_code on it.", .{ rel, max_file >> 20 }),
            else => try no(a, "{s}: {s}", .{ rel, @errorName(e) }),
        };
        dir.close(io);
        return .{ .no = r };
    };
    return .{ .at = .{ .dir = dir, .io = io, .rel = rel, .old = old } };
}

fn read(a: Allocator, io: std.Io, dir: std.Io.Dir, rel: []const u8) !?[]const u8 {
    var at = dir;
    var name = rel;
    // the folders over it, through no link
    if (builtin.os.tag != .windows) if (std.fs.path.dirname(rel)) |d| {
        at = beneath.folder(dir, d) catch |e| return if (e == error.FileNotFound) null else e;
        name = std.fs.path.basename(rel);
    };
    defer if (at.handle != dir.handle) at.close(io);
    const st = at.statFile(io, name, .{ .follow_symlinks = false }) catch |e| return if (e == error.FileNotFound) null else e;
    if (st.kind == .sym_link) return error.AccessDenied;
    if (st.kind != .file) return error.NotAFile;
    const f = try beneath.openRead(io, at, name); // a FIFO put there since does not hang it
    defer f.close(io);
    var buf: [4096]u8 = undefined;
    var r = f.reader(io, &buf);
    return r.interface.allocRemaining(a, .limited(max_file)) catch |e| switch (e) {
        error.StreamTooLong => error.TooLarge,
        else => e,
    };
}

fn write(_: *const tool.Tool, c: *tool.Ctx, args: Obj) anyerror!tool.Result {
    const a = c.arena;
    const path = tool.str(args, "path") orelse return error.MissingArgument;
    var text = tool.str(args, "content") orelse return error.MissingArgument;
    const at = switch (try open(c, path)) {
        .at => |x| x,
        .no => |r| return r,
    };
    var dir = at.dir;
    defer dir.close(at.io);
    if (at.old) |b| {
        // a model writes neither of the two, and does not mean to take them away
        if (edit.dos(b) and !edit.dos(text)) text = try edit.endings(a, text, true);
        const bom = "\xef\xbb\xbf";
        if (std.mem.startsWith(u8, b, bom) and !std.mem.startsWith(u8, text, bom)) text = try std.mem.concat(a, u8, &.{ bom, text });
        if (std.mem.eql(u8, b, text)) return .{ .text = try std.fmt.allocPrint(a, "{s} already holds this text.", .{at.rel}), .summary = "Nothing to change" };
    }
    const n = lineCount(text);
    const said = try std.fmt.allocPrint(a, "{s} {s}, {d} line{s}.", .{ if (at.old == null) "Created" else "Wrote", at.rel, n, if (n == 1) "" else "s" });
    return put(c, at, text, said);
}

fn change(_: *const tool.Tool, c: *tool.Ctx, args: Obj) anyerror!tool.Result {
    const a = c.arena;
    const path = tool.str(args, "path") orelse return error.MissingArgument;
    const ch: edits.Change = .{
        .old = tool.str(args, "old_string") orelse return error.MissingArgument,
        .new = tool.str(args, "new_string") orelse return error.MissingArgument,
        .until = if (tool.str(args, "until")) |u| (if (u.len > 0) u else null) else null,
    };
    const at = switch (try open(c, path)) {
        .at => |x| x,
        .no => |r| return r,
    };
    var dir = at.dir;
    defer dir.close(at.io);
    const text = at.old orelse return no(a, "{s}: no such file.", .{at.rel});
    if (std.mem.indexOfScalar(u8, text[0..@min(text.len, 8192)], 0) != null) return no(a, "{s} is not a text file: use run_code on it.", .{at.rel});
    const out = if (ch.until) |u| try edits.between(a, text, ch.old, u, ch.new) else try edit.apply(a, text, ch.old, ch.new);
    const e = switch (out) {
        .ok => |e| e,
        else => return project.Project.refusal(a, at.rel, text, ch, out, null),
    };
    return put(c, at, e.text, try std.fmt.allocPrint(a, "Changed {s} at line {d}.", .{ at.rel, e.line }));
}

fn lineCount(s: []const u8) usize {
    return std.mem.count(u8, s, "\n") + @intFromBool(s.len > 0 and s[s.len - 1] != '\n');
}

fn put(c: *tool.Ctx, at: At, after: []const u8, said: []const u8) !tool.Result {
    const a = c.arena;
    if (after.len > max_file) return no(a, "{s} would be larger than {d} MB.", .{ at.rel, max_file >> 20 });
    // run_code's quota holds for these too
    const root = try c.env.store.?.workspace(a, c.conversation);
    var cut = false;
    const used = ws.usage(try ws.snapshotCut(a, at.io, root, &cut), cut);
    const quota = (sandbox.Limits{}).quota_bytes;
    const before = at.old orelse "";
    if (after.len > before.len and used -| before.len +| after.len > quota) return no(a, "{s}: the workspace is at its quota. Delete files first.", .{at.rel});
    // (as anyerror: each system's put has its own set, and not each error is in all of them)
    whole.put(at.io, at.dir, at.rel, at.old, after) catch |e| return switch (@as(anyerror, e)) {
        error.OutOfMemory => error.OutOfMemory,
        error.PathAlreadyExists => no(a, "{s} changed meanwhile: read it again.", .{at.rel}),
        error.AccessDenied, error.PermissionDenied => no(a, "{s}: not allowed (a link on the path, or write-protected).", .{at.rel}),
        error.NoSpaceLeft, error.DiskQuota => no(a, "{s}: the drive is full. Nothing was changed.", .{at.rel}),
        else => no(a, "{s}: {s}", .{ at.rel, @errorName(e) }),
    };
    const d = try line_diff.between(a, try edit.split(a, before), try edit.split(a, after), 3);
    const out = try a.alloc(tool.FileOut, 1);
    out[0] = .{ .name = at.rel, .url = try std.fmt.allocPrint(a, "/zinc/files/w/{s}/{s}", .{ c.conversation, at.rel }) };
    return .{ .text = said, .summary = said, .files = out, .file = .{ .path = at.rel, .added = d.add, .removed = d.del, .lines = lineCount(after) }, .diff = firstLines(try std.mem.concat(a, u8, d.hunks), max_diff_lines) };
}

fn firstLines(s: []const u8, n: usize) []const u8 {
    var i: usize = 0;
    for (0..n) |_| i = (std.mem.indexOfScalarPos(u8, s, i, '\n') orelse return s) + 1;
    return s[0..i];
}

test {
    _ = @import("ws_files_test.zig");
}
