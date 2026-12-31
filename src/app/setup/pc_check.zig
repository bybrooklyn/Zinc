//! `zn __pc-check`: the parts of dev_tools/other_computers/win-check.ps1 that only Zinc itself can try on a computer
//! that is not at hand: its file tools in a folder of a special kind, what its line gets for each
//! key, the clipboard, and one command in the sandbox. For people there is `zn doctor`.
const std = @import("std");
const builtin = @import("builtin");
const Project = @import("../../agent_tools/files/project.zig").Project;
const search_out = @import("../../agent_tools/code_lookup/search_out.zig");
const term = @import("../terminal_chat/screen/term.zig");
const Allocator = std.mem.Allocator;

pub fn run(io: std.Io, gpa: Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    defer out.flush() catch {};
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const what = if (args.len > 0) args[0] else "";
    if (std.mem.eql(u8, what, "files") and args.len == 2) return @intFromBool(!try files(a, gpa, io, args[1], out));
    if (std.mem.eql(u8, what, "run") and args.len == 2) return @import("../../agent_tools/sandbox/sandbox_try.zig").one(gpa, io, args[1], out) catch |e| {
        try out.print("[it did not start: {s}]\n", .{@errorName(e)});
        return 1;
    };
    if (std.mem.eql(u8, what, "keys")) return keys(io, out);
    if (std.mem.eql(u8, what, "clip")) return clip(a, io, out);
    try out.writeAll("usage: zn __pc-check files DIR | run COMMAND | keys | clip\n");
    return 1;
}

/// Reads, finds, changes and puts back the text files of `dir`, as the model's tools do. They were
/// made for this, by somebody else. True: all of it worked, and they are as they were.
fn files(a: Allocator, gpa: Allocator, io: std.Io, dir: []const u8, out: *std.Io.Writer) !bool {
    var r: [6]u8 = undefined;
    io.random(&r);
    const temp = std.mem.span(@import("../../operating_systems/pc.zig").c.getenv(if (builtin.os.tag == .windows) "TEMP" else "TMPDIR") orelse "/tmp");
    const base = try std.fmt.allocPrint(a, "{s}/zinc-check-{x}", .{ temp, r });
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {}; // (after `p` has let go of it)
    const p = Project.onHeap(gpa, io, dir) catch |e| {
        try out.print("FAIL  open the folder: {s}\n", .{@errorName(e)});
        return false;
    };
    defer p.free();
    p.own_check = false;
    p.undo.base = base;
    var good = true;
    const list = try p.read(a, ".", 0, std.math.maxInt(u32));
    try say(out, &good, list.ok, "list the folder", list.text);
    var d = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (std.mem.endsWith(u8, e.name, ".txt")) try names.append(a, try a.dupe(u8, e.name));
        if (e.kind != .file and e.kind != .directory) try say(out, &good, false, e.name, @tagName(e.kind));
    }
    if (names.items.len == 0) try say(out, &good, false, "find a .txt in it", list.text);
    for (names.items) |n| {
        const was = d.readFileAlloc(io, n, a, .limited(1 << 20)) catch |e| {
            try say(out, &good, false, n, @errorName(e));
            continue;
        };
        const t0 = std.Io.Clock.awake.now(io).nanoseconds;
        const read = try p.read(a, n, 0, std.math.maxInt(u32));
        try say(out, &good, read.ok, try std.fmt.allocPrint(a, "read {s}", .{n}), read.text);
        const word = std.mem.sliceTo(std.mem.trimStart(u8, was, "\xef\xbb\xbf"), ' ');
        var q: std.json.ObjectMap = .empty;
        try q.put(a, "pattern", .{ .string = word });
        const found = try search_out.call(a, p, q, null);
        try say(out, &good, std.mem.indexOf(u8, found.text, n) != null, "find its first word", found.text);
        const edit = try p.change(a, n, word, "changed");
        try say(out, &good, edit.ok, "change it", edit.text);
        const now = d.readFileAlloc(io, n, a, .limited(1 << 20)) catch "";
        const crlf = std.mem.count(u8, was, "\r\n") == std.mem.count(u8, now, "\r\n") and std.mem.count(u8, was, "\n") == std.mem.count(u8, now, "\n");
        try say(out, &good, std.mem.indexOf(u8, now, "changed") != null and crlf, "the change is in it, its line ends stayed", now);
        const back = try p.takeBack(a, 0);
        const after = d.readFileAlloc(io, n, a, .limited(1 << 20)) catch "";
        try say(out, &good, std.mem.eql(u8, was, after), "put it back", if (back.items.len > 0) @tagName(back.items[0].did) else "nothing to take back");
        try out.print("      {s}: {d} ms\n", .{ n, @divTrunc(std.Io.Clock.awake.now(io).nanoseconds - t0, std.time.ns_per_ms) });
    }
    const new = try p.write(a, "made here/new.txt", "one\n");
    try say(out, &good, new.ok, "make a file in a new folder", new.text);
    return good;
}

fn say(out: *std.Io.Writer, good: *bool, ok: bool, what: []const u8, text: []const u8) !void {
    try out.print("{s}  {s}\n", .{ if (ok) "ok  " else "FAIL", what });
    if (ok) return;
    good.* = false;
    var it = std.mem.tokenizeAny(u8, text[0..@min(text.len, 600)], "\r\n");
    while (it.next()) |l| try out.print("      {s}\n", .{l});
}

const asked = [_][]const u8{
    "Enter",
    "the letters  a  and any letter English does not have (ä é ß ñ ...), if your keyboard has one",
    "Shift+Enter",
    "Alt+Enter",
    "the arrow up",
    "Ctrl+arrow left",
    "Backspace",
    "Ctrl+Backspace",
    "Ctrl+C",
    "Ctrl+Z",
    "Alt+V",
    "Ctrl+V   (a short text is in the clipboard)",
    "Win+.  and take a smiley   (or skip)",
    "nothing: make the window smaller with the mouse   (or skip)",
};

/// What the chat's line gets for each of these, as bytes. The questions go to stderr, what came to
/// `out`, which goes into the report.
fn keys(io: std.Io, out: *std.Io.Writer) !u8 {
    var eb: [512]u8 = undefined;
    var ew = std.Io.File.stderr().writerStreaming(io, &eb);
    const w = &ew.interface;
    var raw = term.Raw.enter(0, w) catch {
        try out.writeAll("no console to read keys from\n");
        return 1;
    };
    defer raw.leave();
    term.watchResize();
    try w.writeAll("\nPress what stands there. No key for some seconds skips it.\n\n");
    for (asked, 1..) |what, i| {
        try w.print("  {d} of {d}   {s}  ", .{ i, asked.len, what });
        try w.flush();
        var b: [256]u8 = undefined;
        var n: usize = 0;
        var eof = false;
        const end = term.nowMs() + 7000;
        var quiet: i64 = end;
        while (!eof and n < b.len and term.nowMs() < quiet) {
            const got = term.readSome(0, b[n..], @intCast(@max(0, @min(200, quiet - term.nowMs()))), &eof);
            if (got == 0 and !term.resized()) continue;
            if (got == 0 and n == 0 and i == asked.len) n = if (std.fmt.bufPrint(&b, "(now {d} wide)", .{term.width(2)})) |x| x.len else |_| 0;
            n += got;
            quiet = @min(end, term.nowMs() + 900);
        }
        try out.print("{s}: ", .{what[0 .. std.mem.indexOf(u8, what, "   ") orelse what.len]});
        if (n == 0) try out.writeAll("nothing came");
        for (b[0..n]) |c| if (c >= 0x20 and c < 0x7f) try out.writeByte(c) else try out.print("<{x:0>2}>", .{c});
        try out.writeByte('\n');
        try w.writeAll(if (n > 0) "ok\n" else "-\n");
        try w.flush();
    }
    return 0;
}

/// What Alt+V would take from the clipboard.
fn clip(a: Allocator, io: std.Io, out: *std.Io.Writer) !u8 {
    const picture = @import("../../agent_tools/files/picture.zig");
    switch (@import("../terminal_chat/typing/attach.zig").clipboard(a, io)) {
        .no, .out_of_reach => |why| try out.print("{s}\n", .{why}),
        .text => |t| try out.print("text, {d} bytes: {s}\n", .{ t.len, t[0..@min(t.len, 200)] }),
        .picture => |b| switch (picture.open("", b)) {
            .ok => |p| try out.print("picture, {d}x{d}, {d} bytes\n", .{ p.w, p.h, b.len }),
            .no => |why| try out.print("picture that {s}\n", .{why}),
        },
    }
    return 0;
}

test "pc check: the file tools in a folder made for it, and it is left as it was" {
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{ .iterate = true });
    defer t.cleanup();
    var ar: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try t.dir.writeFile(io, .{ .sub_path = "a b.txt", .data = "\xef\xbb\xbfzincword one\r\ntwo\r\n" });
    var out: std.Io.Writer.Allocating = .init(a);
    const ok = try files(a, std.testing.allocator, io, try t.dir.realPathFileAlloc(io, ".", a), &out.writer);
    if (!ok) std.debug.print("{s}", .{out.written()});
    try std.testing.expect(ok);
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\xef\xbb\xbfzincword one\r\ntwo\r\n", try t.dir.readFile(io, "a b.txt", &b));
}
