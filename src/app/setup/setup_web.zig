//! `zn setup --web [--port N]`: the chat UI's setup wizard, on a server with no model yet.
//! It runs the same steps as `zn setup` and, when done, restarts itself as `zn serve`.
const std = @import("std");
const config = @import("../../config.zig");
const http = @import("../../server/api/http.zig");
const ui_embed = @import("../../server/web_page/ui_embed.zig");
const setup_web = @import("../../server/api/settings/setup_web.zig");

/// --port's value (8080 without it); null and the flag at fault in `bad`.
fn portArg(args: []const []const u8, bad: *[]const u8) ?u16 {
    var port: u16 = 8080;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--port") and i + 1 < args.len) {
            i += 1;
            port = std.fmt.parseInt(u16, args[i], 10) catch {
                bad.* = "--port";
                return null;
            };
        } else if (std.mem.startsWith(u8, args[i], "-")) {
            bad.* = args[i];
            return null;
        }
    }
    return port;
}

pub fn run(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    var bad: []const u8 = "";
    const port = portArg(args, &bad) orelse return @import("../commands/cli_io.zig").badFlag(out, "setup --web", bad, "usage: zn setup --web [--port N]\n");
    const home = config.homeDir();
    const data_dir = try std.fmt.allocPrint(arena, "{s}/{s}", .{ home, config.dataDirName(io, home) });
    try setup_web.configure(arena, io, data_dir, port);

    const bundle: ?*const ui_embed.Bundle = if (ui_embed.embedded.entries.len > 0) &ui_embed.embedded else null;
    const ui_path = try std.fmt.allocPrint(arena, "{s}/ui", .{data_dir});
    const ui_dir: ?std.Io.Dir = if (bundle != null) null else std.Io.Dir.cwd().openDir(io, ui_path, .{}) catch null;
    if (bundle == null and ui_dir == null) {
        try out.print("zn setup --web: this zn has no chat UI built in and {s} is missing; use `zn setup`\n", .{ui_path});
        try out.flush();
        return 1;
    }
    const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/", .{port});
    try out.print("zn setup: open {s} to set up in the browser (Ctrl-C stops)\n", .{url});
    try out.flush();
    // best effort: a desktop opens the page; a server without one just prints the URL
    const desktop = @import("../../operating_systems/desktop.zig");
    var b: [desktop.most][]const u8 = undefined;
    if (desktop.may(&b, &.{ "xdg-open", url })) |argv| if (std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore })) |child| {
        _ = child;
    } else |_| {};
    _ = try http.serve(gpa, .{ .port = port, .io = io, .ui_bundle = bundle, .ui_dir = ui_dir }, out);
    return 0;
}

test "setup --web: a bad or missing port is refused, not replaced by 8080" {
    var bad: []const u8 = "";
    try std.testing.expectEqual(@as(?u16, 8080), portArg(&.{}, &bad));
    try std.testing.expectEqual(@as(?u16, 9000), portArg(&.{ "--port", "9000" }, &bad));
    for ([_][]const []const u8{ &.{ "--port", "x" }, &.{ "--port", "70000" }, &.{ "--port", "-1" }, &.{"--port"} }) |args| {
        bad = "";
        try std.testing.expectEqual(@as(?u16, null), portArg(args, &bad));
        try std.testing.expectEqualStrings("--port", bad);
    }
}
