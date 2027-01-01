//! `zn host`: start and use Zinc chats on this computer from another one, in a
//! browser, over Tailscale. `zn host` serves (loopback and Tailscale only);
//! `allow`/`forget`/`folders` change the approved folders (host-folders.json, read
//! by the server, written only here); `install`/`uninstall`/`status` manage a
//! systemd user service. The secret is the same one /remote uses.
const std = @import("std");
const libc = @import("../../../operating_systems/pc.zig").c;
const config = @import("../../../config.zig");
const cli_io = @import("../cli_io.zig");
const remote_auth = @import("../../terminal_chat/permissions/remote_auth.zig");
const shutdown = @import("../../../operating_systems/shutdown.zig");
const service = @import("../../setup/service.zig");
const folders = @import("folders.zig");
const host_srv = @import("host_srv.zig");

const usage =
    \\usage: zn host [--port N]
    \\       zn host allow DIR
    \\       zn host forget DIR
    \\       zn host folders
    \\       zn host install [--port N] [--no-start]
    \\       zn host uninstall | status
    \\  Chats in approved folders, from a browser over Tailscale, signed in with the
    \\  /remote authenticator code. Listens on 127.0.0.1 and the Tailscale address only.
    \\
;

const unit_name = "zn-host.service";

pub fn run(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !u8 {
    return runWith(io, gpa, arena, args, out, config.homeDir());
}

pub fn runWith(io: std.Io, gpa: std.mem.Allocator, a: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer, home: []const u8) !u8 {
    if (args.len == 0) return serve(io, gpa, a, args, out, home);
    const sub = args[0];
    if (cli_io.wantsHelp(sub)) return cli_io.badFlag(out, "host", sub, usage);
    if (std.mem.eql(u8, sub, "serve") or std.mem.eql(u8, sub, "run")) return serve(io, gpa, a, args[1..], out, home);
    if (std.mem.startsWith(u8, sub, "-")) return serve(io, gpa, a, args, out, home);
    if (std.mem.eql(u8, sub, "allow")) return allow(io, a, args, out, home, true);
    if (std.mem.eql(u8, sub, "forget")) return allow(io, a, args, out, home, false);
    if (std.mem.eql(u8, sub, "folders")) {
        if (args.len > 1) {
            if (cli_io.wantsHelp(args[1])) return cli_io.badFlag(out, "host", args[1], usage);
            return cli_io.badFlag(out, "host", args[1], usage);
        }
        const list = folders.load(a, io, home) catch {
            try out.writeAll("zn host: host-folders.json cannot be read; mend it or delete it and allow again\n");
            try out.flush();
            return 1;
        };
        if (list.len == 0) {
            try out.writeAll("zn host: no folders approved; zn host allow DIR approves one\n");
        } else {
            for (list) |f| try out.print("{s}\n", .{f});
        }
        try out.flush();
        return 0;
    }
    if (std.mem.eql(u8, sub, "install") or std.mem.eql(u8, sub, "uninstall") or std.mem.eql(u8, sub, "status"))
        return svc(io, a, args, out, home);
    return cli_io.badFlag(out, "host", sub, usage);
}

fn allow(io: std.Io, a: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer, home: []const u8, is_allow: bool) !u8 {
    if (args.len > 1 and cli_io.wantsHelp(args[1])) return cli_io.badFlag(out, "host", args[1], usage);
    if (args.len != 2) {
        try out.writeAll(usage);
        try out.flush();
        return @backingInt(config.ExitCode.usage);
    }
    if (is_allow) {
        const canon = folders.add(a, io, home, args[1]) catch |e| {
            try out.print("zn host: cannot approve '{s}' ({s})\n", .{ args[1], @errorName(e) });
            try out.flush();
            return 1;
        };
        try out.print("zn host: approved {s}\n", .{canon});
    } else {
        const gone = folders.remove(a, io, home, args[1]) catch |e| {
            try out.print("zn host: cannot forget '{s}' ({s})\n", .{ args[1], @errorName(e) });
            try out.flush();
            return 1;
        };
        if (!gone) {
            try out.print("zn host: '{s}' is not approved\n", .{args[1]});
            try out.flush();
            return 1;
        }
        try out.print("zn host: forgot {s}\n", .{args[1]});
    }
    try out.flush();
    return 0;
}

fn serve(io: std.Io, gpa: std.mem.Allocator, a: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer, home: []const u8) !u8 {
    var port: u16 = host_srv.default_port;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const f = args[i];
        if (cli_io.wantsHelp(f)) return cli_io.badFlag(out, "host", f, usage);
        if (!std.mem.eql(u8, f, "--port") or i + 1 >= args.len) return cli_io.badFlag(out, "host", f, usage);
        i += 1;
        port = std.fmt.parseInt(u16, args[i], 10) catch return cli_io.badFlag(out, "host", f, usage);
    }
    var made = false;
    const loaded = remote_auth.Auth.load(a, io, home) catch |e| {
        if (e == error.Damaged) try out.writeAll("zn host: the saved sign-in secret cannot be read. In a chat, /remote reset makes a new one.\n") else try out.print("zn host: the saved sign-in secret cannot be read ({s})\n", .{@errorName(e)});
        try out.flush();
        return 1;
    };
    var auth: remote_auth.Auth = undefined;
    if (loaded) |l| {
        auth = l;
    } else {
        made = true;
        auth = try remote_auth.Auth.make(a, io, home);
    }
    const store = try gpa.create(remote_auth.Auth);
    errdefer gpa.destroy(store);
    store.* = auth;
    auth = store.*;
    if (made) {
        const uri = auth.otpauthUri(a, "zinc") catch "";
        var enc: [32]u8 = undefined;
        try out.print("zn host: no sign-in secret yet; made one. Add it to your authenticator app:\n  {s}\n  Secret: {s}\n", .{ uri, remote_auth.base32Encode(&enc, &auth.secret) });
        try out.flush();
    }
    const srv = host_srv.Server.start(.{ .gpa = gpa, .io = io, .home = home, .auth = store, .port = port }) catch |e| {
        try out.print("zn host: did not start ({s}); is it already running on that port?\n", .{@errorName(e)});
        try out.flush();
        return 1;
    };
    defer {
        srv.deinit();
        std.crypto.secureZero(u8, &store.secret);
        gpa.destroy(store);
    }
    for (srv.bound) |ad| try out.print("zn host: open http://{d}.{d}.{d}.{d}:{d}/host in a browser on your tailnet\n", .{ ad[0], ad[1], ad[2], ad[3], srv.port });
    try out.flush();
    var installed = false;
    if (shutdown.install()) |_| {
        installed = true;
    } else |_| {}
    defer if (installed) shutdown.uninstall();
    while (!shutdown.requested())
        std.Io.sleep(io, .fromMilliseconds(100), .awake) catch break;
    return 0;
}

// ---- the systemd user service ----

/// systemd exists only on Linux; elsewhere `zn host install` explains itself.
pub fn supported(tag: std.Target.Os.Tag) bool {
    return tag == .linux;
}

pub fn unitText(w: *std.Io.Writer, exe: []const u8, port: u16) !void {
    try w.writeAll("[Unit]\nDescription=Zinc host (zn host)\nAfter=network.target\n\n[Service]\nType=simple\nExecStart=");
    try service.quote(w, exe);
    try w.print(" host --port {d}\n", .{port});
    try w.writeAll("Restart=on-failure\nRestartSec=5\nRestartPreventExitStatus=1\nTimeoutStopSec=30\nEnvironment=ZINC_NO_SCOPE=1\n\n[Install]\nWantedBy=default.target\n");
}

fn systemctl(io: std.Io, a: std.mem.Allocator, args: []const []const u8) bool {
    const argv = a.alloc([]const u8, args.len + 2) catch return false;
    argv[0] = "systemctl";
    argv[1] = "--user";
    @memcpy(argv[2..], args);
    var child = std.process.spawn(io, .{ .argv = argv }) catch return false;
    const t = child.wait(io) catch return false;
    return t.success();
}

fn lingerHint(io: std.Io, a: std.mem.Allocator, out: *std.Io.Writer) !void {
    const user = std.mem.span(libc.getenv("USER") orelse return);
    const p = try std.fmt.allocPrint(a, "/var/lib/systemd/linger/{s}", .{user});
    if (std.Io.Dir.cwd().access(io, p, .{})) |_| return else |_| {}
    try out.print("  to start at boot without logging in:  loginctl enable-linger {s}\n", .{user});
}

fn svc(io: std.Io, a: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer, home: []const u8) !u8 {
    const bad = @backingInt(config.ExitCode.usage);
    if (!supported(@import("builtin").os.tag)) {
        try out.writeAll("zn host install needs systemd (Linux). Elsewhere run `zn host` in a terminal.\n");
        try out.flush();
        return bad;
    }
    const sub = args[0];
    var port: u16 = host_srv.default_port;
    var start = true;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const f = args[i];
        if (cli_io.wantsHelp(f)) return cli_io.badFlag(out, "host", f, usage);
        if (std.mem.eql(u8, f, "--no-start") and std.mem.eql(u8, sub, "install")) {
            start = false;
            continue;
        }
        if (!std.mem.eql(u8, f, "--port") or !std.mem.eql(u8, sub, "install") or i + 1 >= args.len)
            return cli_io.badFlag(out, "host", f, usage);
        i += 1;
        port = std.fmt.parseInt(u16, args[i], 10) catch return cli_io.badFlag(out, "host", f, usage);
    }
    const cfg_home = if (libc.getenv("XDG_CONFIG_HOME")) |x| std.mem.span(x) else try std.fmt.allocPrint(a, "{s}/.config", .{home});
    const dir = try std.fmt.allocPrint(a, "{s}/systemd/user", .{cfg_home});
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, unit_name });

    if (std.mem.eql(u8, sub, "uninstall")) {
        _ = systemctl(io, a, &.{ "disable", "--now", unit_name });
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
        _ = systemctl(io, a, &.{"daemon-reload"});
        try out.print("zn host: removed {s}\n", .{path});
        try out.flush();
        return 0;
    }
    if (std.mem.eql(u8, sub, "status")) {
        if (std.Io.Dir.cwd().access(io, path, .{})) |_| {} else |_| {
            try out.writeAll("zn host: not installed; `zn host install` starts it with the computer\n");
            try out.flush();
            return 1;
        }
        try out.flush();
        _ = systemctl(io, a, &.{ "status", "--no-pager", unit_name });
        try lingerHint(io, a, out);
        try out.flush();
        return 0;
    }
    // install
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = libc.readlink("/proc/self/exe", &exe_buf, exe_buf.len);
    const exe = if (n > 0) exe_buf[0..@intCast(n)] else "zn";
    var buf: std.Io.Writer.Allocating = .init(a);
    try unitText(&buf.writer, exe, port);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = buf.written() });
    try out.print("zn host: wrote {s}\n", .{path});
    try out.flush();
    if (!systemctl(io, a, &.{"daemon-reload"})) try out.writeAll("zn host: systemctl --user daemon-reload failed (is a user systemd running?)\n");
    if (start) {
        const ok = systemctl(io, a, &.{ "enable", unit_name }) and systemctl(io, a, &.{ "restart", unit_name });
        if (!ok) try out.writeAll("zn host: could not start it; see systemctl --user status zn-host\n");
    }
    try out.print("  logs:   journalctl --user -u zn-host -f\n  status: zn host status\n", .{});
    try lingerHint(io, a, out);
    try out.flush();
    return 0;
}
