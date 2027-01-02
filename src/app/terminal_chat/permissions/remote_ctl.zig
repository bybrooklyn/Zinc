//! `/remote`: this chat, reachable from a phone or another computer while it stands. On:
//! the config's secret is made the first time (remote_auth.zig) and shown once, as a QR code
//! and its text, straight onto this terminal; replies then go through events.zig's Tee to
//! remote_srv.zig's server. The secret is never a note, never an event and never a message:
//! it is written to `c.log` alone, past the Tee. Off: server stopped, log closed, and the
//! chat is as it was. The addresses printed end in /remote: the page that steers this chat.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Chat = @import("../repl.zig").Chat;
const events = @import("../events.zig");
const panel = @import("../screen/panel.zig");
const prefs = @import("../slash_commands/prefs.zig");
const qr = @import("qr.zig");
const remote_auth = @import("remote_auth.zig");
const remote_srv = @import("remote_srv.zig");
const turn = @import("../turn.zig");

/// The box's side of /remote (loop.zig owns it, for the chat's life). Null on the chat:
/// there is no interactive input box, and /remote says so.
pub const Ctl = struct {
    chat: ?remote_srv.Chat = null, // the composer behind the server (remote_srv.forComposer)
    addrs: ?[]const [4]u8 = null, // tests: loopback only; null: loopback, Tailscale, LAN
    log: ?*events.Log = null,
    tee: ?*events.Tee = null,
    auth: ?*remote_auth.Auth = null, // on the heap: the server keeps its address across a reset
    srv: ?*remote_srv.Server = null,
    was_to: ?turn.Sink = null, // what replies went to before the Tee took them
    retired: std.ArrayList(Retired) = .empty, // stopped beside a running turn: freed at the next step (reap)

    const Retired = struct { tee: ?*events.Tee = null, log: ?*events.Log = null, auth: ?*remote_auth.Auth = null };

    /// `/remote`, `/remote on`, `/remote off`, `/remote reset`, from the chat's thread.
    pub fn run(c: *Chat, arg: []const u8) !void {
        const ctl = c.ctl orelse {
            try c.note("/remote needs the interactive input box.", .{});
            return;
        };
        if (ctl.chat == null) {
            try c.note("/remote needs the interactive input box.", .{});
            return;
        }
        if (arg.len == 0 or std.mem.eql(u8, arg, "on")) {
            if (ctl.srv != null) return ctl.addresses(c);
            ctl.turnOn(c, false) catch |e| try ctl.startFail(c, e);
            return;
        }
        if (std.mem.eql(u8, arg, "off")) {
            if (ctl.srv == null) return c.note("/remote is off.", .{});
            try c.note("/remote is off.", .{}); // through the Tee first: another screen hears it too
            ctl.stopSoon(c);
            return;
        }
        if (std.mem.eql(u8, arg, "reset")) {
            ctl.stopAll(c); // also takes every token back, with the server
            ctl.turnOn(c, true) catch |e| try ctl.startFail(c, e);
            return;
        }
        try c.fail("/remote on|off|reset", .{});
    }

    fn startFail(ctl: *Ctl, c: *Chat, e: anyerror) !void {
        _ = ctl;
        if (e == error.Damaged) return c.fail("The saved sign-in secret cannot be read. /remote reset makes a new one.", .{});
        if (e == error.NoHome) return c.fail("Remote control has no home folder here. Set HOME, then /remote on again.", .{});
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const home = homeOf(c) orelse return c.fail("Remote control did not start ({s}). No home folder is known here; set HOME, then /remote on again.", .{@errorName(e)});
        const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ home, @import("../../../config.zig").dataDirName(c.io, home) });
        if (e == error.AddressInUse) return c.fail("Remote control did not start ({s}): its address is already taken, perhaps by a chat that is still open. /remote off, then /remote on again.", .{@errorName(e)});
        try c.fail("Remote control did not start ({s}). Its sign-in secret is kept in {s}/remote-auth.json; check that {s} is a folder you can write to, then try /remote on again.", .{ @errorName(e), dir, dir });
    }

    /// At an interactive start (loop.zig): the setting says whether to start, or to ask once.
    pub fn atStart(ctl: *Ctl, c: *Chat) void {
        if (ctl.chat == null or ctl.srv != null) return; // (a restart adopted it)
        if (c.learn_text.len > 0) return; // learn chats start no remote control, whatever the setting; /remote typed still works
        switch (c.remote_want) {
            .off => {},
            .on => ctl.turnOn(c, false) catch |e| ctl.startFail(c, e) catch {},
            .ask => {
                if (@import("builtin").is_test) return; // never asked in tests
                const show = c.disp.panel orelse return; // no box: nobody to ask
                const q = [_]panel.Question{.{ .text = "Make new sessions reachable from your phone or another computer?", .choices = &.{
                    .{ .label = "Yes", .note = "This chat can be followed and steered from it. /remote off stops it in this chat." },
                    .{ .label = "No", .note = "The setting stays off, until /config changes it." },
                }, .other = "" }};
                const picked = prefs.pick(c, show, q[0]) catch return;
                const i = picked orelse return; // closed without a word: ask again next time
                const yes = i == 0;
                c.remote_want = if (yes) .on else .off;
                ctl.saveWant(c, if (yes) "on" else "off") catch {};
                if (yes) ctl.turnOn(c, false) catch |e| ctl.startFail(c, e) catch {};
            },
        }
    }

    /// Save chat.remote ("on"/"off"), as prefs.save does for chat.own; said when it cannot be.
    fn saveWant(_: *Ctl, c: *Chat, last: []const u8) !void {
        var ar: std.heap.ArenaAllocator = .init(c.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const put = try std.fmt.allocPrint(a, "{{\"chat\":{{\"remote\":\"{s}\"}}}}", .{last});
        const home = homeOf(c) orelse return error.NoHome;
        const can_http = if (c.eng == .remote) blk: {
            const r = c.eng.remote;
            break :blk r.who != null or r.port != 0;
        } else false;
        const saved = if (can_http) blk: {
            prefs.save(a, c, put) catch break :blk false;
            break :blk true;
        } else blk: {
            const got = (@import("../../../server/api/settings/settings_api.zig").handle(a, c.io, home, "PUT", "/zinc/settings", put, null, .{ .peer = .loopback, .keyed = true }) catch break :blk false) orelse break :blk false;
            break :blk std.mem.startsWith(u8, got.status, "200");
        };
        if (!saved) {
            const where = if (homeOf(c)) |h| try std.fmt.allocPrint(a, " in {s}/{s}", .{ h, @import("../../../config.zig").dataDirName(c.io, h) }) else "";
            try c.note("That setting could not be saved{s}, so it is asked again the next time. Check that folder can be written, then /config sets it again.", .{where});
        }
    }

    /// Start the server (and, the first time or on `replace`, show the secret once). What
    /// was here from a failed start goes first.
    fn turnOn(ctl: *Ctl, c: *Chat, replace: bool) !void {
        ctl.stopSoon(c); // (a Tee a running turn still holds goes to reap, not under it)
        const home = homeOf(c) orelse return error.NoHome;
        var ar: std.heap.ArenaAllocator = .init(c.gpa); // what reading and writing the file takes
        defer ar.deinit();
        const temp = ar.allocator();
        var made = false;
        const auth = blk: {
            if (replace) {
                made = true;
                break :blk try remote_auth.Auth.make(temp, c.io, home);
            }
            if (try remote_auth.Auth.load(temp, c.io, home)) |a| break :blk a;
            made = true;
            break :blk try remote_auth.Auth.make(temp, c.io, home);
        };
        const store = try c.gpa.create(remote_auth.Auth);
        store.* = auth;
        ctl.auth = store;

        const log = c.gpa.create(events.Log) catch |e| {
            ctl.stopSoon(c);
            return e;
        };
        log.* = .{ .gpa = c.gpa, .io = c.io };
        ctl.log = log;
        const tee = c.gpa.create(events.Tee) catch |e| {
            ctl.stopAll(c);
            return e;
        };
        tee.* = .{ .log = log, .to = c.to orelse c.disp.sink() };
        ctl.tee = tee;
        ctl.was_to = c.to;
        c.to = tee.sink();
        c.tee = tee;

        if (made or replace) showSecret(c, ctl.auth.?);
        const srv = remote_srv.Server.start(.{ .gpa = c.gpa, .io = c.io, .auth = ctl.auth.?, .log = log, .chat = ctl.chat.?, .home = home, .addrs = ctl.addrs }) catch |e| {
            ctl.stopSoon(c);
            return e;
        };
        ctl.srv = srv;
        ctl.addresses(c) catch {}; // (the server stands, addresses or not)
    }

    /// A restart handed this server over whole: its secret, its sign-ins, its
    /// events and its bound sockets. Nothing is shown or bound again.
    pub fn adopt(ctl: *Ctl, c: *Chat, auth: remote_auth.Auth, kept: []const events.Event, last: u64, listeners: []@import("../../../operating_systems/pc.zig").c.fd_t, bound: [][4]u8, port: u16) !void {
        if (ctl.srv != null or ctl.chat == null) return;
        const home = homeOf(c) orelse "";
        const store = try c.gpa.create(remote_auth.Auth);
        errdefer c.gpa.destroy(store);
        store.* = auth;
        ctl.auth = store;
        const log = try c.gpa.create(events.Log);
        log.* = .{ .gpa = c.gpa, .io = c.io };
        ctl.log = log;
        try log.restore(kept, last);
        const tee = try c.gpa.create(events.Tee);
        tee.* = .{ .log = log, .to = c.to orelse c.disp.sink() };
        ctl.tee = tee;
        ctl.was_to = c.to;
        c.to = tee.sink();
        c.tee = tee;
        ctl.srv = try remote_srv.Server.adopt(.{ .gpa = c.gpa, .io = c.io, .auth = store, .log = log, .chat = ctl.chat.?, .home = home }, listeners, bound, port);
    }

    /// The addresses to open, as a note: they are no secret, and another screen may see them.
    fn addresses(ctl: *Ctl, c: *Chat) !void {
        const s = ctl.srv orelse return;
        for (s.bound) |ad| try c.note("Open http://{d}.{d}.{d}.{d}:{d}/remote on your phone or another computer.", .{ ad[0], ad[1], ad[2], ad[3], s.port });
    }

    /// Stop the server at once, close the log and put the chat's own sink back, but keep
    /// the Tee, the log and the secret alive in `retired`: a running turn may still hold
    /// the Tee's sink (chat/sending.zig captured it for the step), and freeing it under
    /// that turn is a use after free. reap() frees them at the next step, on the chat's
    /// thread, where no sink copy is live. Safe when already off.
    pub fn stopSoon(ctl: *Ctl, c: *Chat) void {
        if (ctl.srv) |s| {
            s.stop();
            s.deinit();
            ctl.srv = null;
        }
        if (ctl.tee != null) { // only what turnOn took is put back
            c.to = ctl.was_to;
            c.tee = null;
            ctl.was_to = null;
        }
        if (ctl.tee == null and ctl.log == null and ctl.auth == null) return;
        var r: Retired = .{ .tee = ctl.tee, .log = ctl.log, .auth = ctl.auth };
        ctl.tee = null;
        ctl.log = null;
        ctl.auth = null;
        ctl.retired.append(c.gpa, r) catch {
            freeOne(c, r);
            r = .{};
        };
    }

    /// Free what stopSoon retired. On the chat's thread between steps (applyNow), or when
    /// the chat goes (stopAll): never beside a turn that holds the Tee's sink.
    pub fn reap(ctl: *Ctl, c: *Chat) void {
        for (ctl.retired.items) |r| freeOne(c, r);
        ctl.retired.clearRetainingCapacity();
    }

    fn freeOne(c: *Chat, r: Retired) void {
        if (r.tee) |t| {
            t.deinit();
            c.gpa.destroy(t);
        }
        if (r.log) |l| {
            l.close();
            l.deinit();
            c.gpa.destroy(l);
        }
        if (r.auth) |a| {
            std.crypto.secureZero(u8, &a.secret);
            c.gpa.destroy(a);
        }
    }

    /// Stop the server, close the log, put the chat's own sink back and free it all.
    /// For when no turn runs: the chat goes, or a start failed at rest.
    pub fn stopAll(ctl: *Ctl, c: *Chat) void {
        ctl.stopSoon(c);
        ctl.reap(c);
        ctl.retired.deinit(c.gpa);
        ctl.retired = .empty; // (a second stopAll stays safe, as it was)
    }
};

/// The data home, as settings load it: the chat's own, else over who answers, else the coder's.
fn homeOf(c: *const Chat) ?[]const u8 {
    if (c.home.len > 0) return c.home;
    if (c.eng == .remote) if (c.eng.remote.who) |w| {
        const d = std.mem.trimEnd(u8, w.data, "/");
        return std.fs.path.dirname(d) orelse d;
    };
    if (c.coder) |k| if (k.home.len > 0) return k.home;
    const h = @import("../../../config.zig").homeDir();
    return if (h.len > 0) h else null;
}

/// The QR code and the secret, onto this terminal only: straight to `c.log`, never through
/// c.note or c.fail (the Tee would keep them), never into the conversation.
fn showSecret(c: *Chat, auth: *remote_auth.Auth) void {
    var ar: std.heap.ArenaAllocator = .init(c.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const hn = @import("../../../tests/speed/whole_model/perf_env.zig").hostName(a, c.io);
    const label = if (hn.len > 0 and hn.len <= 32) hn else "zinc";
    const uri = auth.otpauthUri(a, label) catch return;
    if (c.disp.docked) c.disp.gap(.page) catch {};
    const square = qr.encode(c.gpa, uri) catch null;
    if (square) |s| {
        defer qr.freeSquare(c.gpa, s);
        qr.draw(c.log, s) catch {};
    } else {
        c.log.print("{s}\n", .{uri}) catch {};
    }
    var enc: [32]u8 = undefined;
    const secret = remote_auth.base32Encode(&enc, &auth.secret);
    c.log.print("Secret: {s}\n", .{secret}) catch {};
    c.log.print("Please scan with an authenticator app, or type the secret in by hand.\n", .{}) catch {};
    c.log.flush() catch {};
}

var fake_dummy: u8 = 0;

const Fake = struct {
    fn chat() remote_srv.Chat {
        return .{ .ctx = &fake_dummy, .push = push, .stop = stop, .answer = answer, .state = state };
    }
    fn push(_: *anyopaque, _: []const u8) anyerror!bool {
        return true;
    }
    fn stop(_: *anyopaque) void {}
    fn answer(_: *anyopaque, _: u64, _: []const []const u8) anyerror!bool {
        return false;
    }
    fn state(_: *anyopaque, _: Allocator) anyerror!remote_srv.State {
        return .{ .busy = false };
    }
};

test "/remote: the secret is on the terminal once and nowhere in the events; off restores the chat" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", aa);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var r: @import("../who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0 };
    var c = Chat.init(a, io, .{ .remote = &r }, &out.writer, false);
    defer c.deinit();
    c.home = home;
    var ctl: Ctl = .{ .chat = Fake.chat(), .addrs = &.{.{ 127, 0, 0, 1 }} };
    c.ctl = &ctl;
    defer ctl.stopAll(&c);

    const All = struct {
        fn of(log: *events.Log, allocator: Allocator) ![]u8 {
            var got: std.ArrayList(u8) = .empty;
            var rd: events.Reader = .{ .log = log };
            while (try rd.next(allocator, false)) |e| try got.appendSlice(allocator, e.data);
            return got.items;
        }
    };

    try std.testing.expect(try c.line("/remote on"));
    const auth = ctl.auth.?;
    const first_secret = auth.secret;
    var enc: [32]u8 = undefined;
    const secret = remote_auth.base32Encode(&enc, &auth.secret);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), secret) != null); // on the terminal, as text
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "scan with an authenticator app") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "http://127.0.0.1:") != null);
    try std.testing.expect(ctl.srv != null and c.tee != null and c.to != null);
    try std.testing.expectEqual(@as(usize, 0), c.convo.msgs.items.len); // and not a message for the model
    try c.note("hello remote", .{});
    const logged = try All.of(ctl.log.?, aa);
    try std.testing.expect(std.mem.indexOf(u8, logged, secret) == null); // no trace in the events
    try std.testing.expect(std.mem.indexOf(u8, logged, "otpauth") == null);
    try std.testing.expect(std.mem.indexOf(u8, logged, "Secret:") == null);
    try std.testing.expect(std.mem.indexOf(u8, logged, "hello remote") != null); // a note does go through

    const shown_at = out.written().len;
    try std.testing.expect(try c.line("/remote")); // while on: the addresses again
    try std.testing.expect(std.mem.indexOf(u8, out.written()[shown_at..], "http://127.0.0.1:") != null);

    try std.testing.expect(try c.line("/remote off"));
    try std.testing.expect(ctl.srv == null and ctl.log == null and ctl.auth == null);
    try std.testing.expect(c.tee == null and c.to == null); // as before: no Tee
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "/remote is off.") != null);

    try std.testing.expect(try c.line("/remote on")); // again: addresses, but the secret was shown once
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), secret));

    try std.testing.expect(try c.line("/remote reset")); // a new secret, shown again, on the terminal only
    const fresh = ctl.auth.?;
    var enc2: [32]u8 = undefined;
    const secret2 = remote_auth.base32Encode(&enc2, &fresh.secret);
    try std.testing.expect(!std.mem.eql(u8, &first_secret, &fresh.secret));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), secret2) != null);
    const logged2 = try All.of(ctl.log.?, aa);
    try std.testing.expect(std.mem.indexOf(u8, logged2, secret2) == null);
    try std.testing.expect(std.mem.indexOf(u8, logged2, secret) == null);
}

test "/remote: a home that is no folder is said with its path, and what to do" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "home", .data = "no folder" });
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, "home", aa);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var r: @import("../who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0 };
    var c = Chat.init(a, io, .{ .remote = &r }, &out.writer, false);
    defer c.deinit();
    c.home = home;
    var ctl: Ctl = .{ .chat = Fake.chat(), .addrs = &.{.{ 127, 0, 0, 1 }} };
    c.ctl = &ctl;
    defer ctl.stopAll(&c);
    try std.testing.expect(try c.line("/remote on"));
    try std.testing.expect(ctl.srv == null); // nothing started
    const said = out.written();
    try std.testing.expect(std.mem.indexOf(u8, said, "Remote control did not start (NotDir)") != null);
    try std.testing.expect(std.mem.indexOf(u8, said, home) != null); // the path, named
    try std.testing.expect(std.mem.indexOf(u8, said, "remote-auth.json") != null);
    try std.testing.expect(std.mem.indexOf(u8, said, "/remote on again") != null); // and what to do
}

test "/remote: a learn chat starts no remote control at launch, whatever the setting; typed /remote still works" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", aa);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var r: @import("../who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0 };
    var c = Chat.init(a, io, .{ .remote = &r }, &out.writer, false);
    defer c.deinit();
    c.home = home;
    c.learn_text = "TEACH"; // what `zinc learn` set
    var ctl: Ctl = .{ .chat = Fake.chat(), .addrs = &.{.{ 127, 0, 0, 1 }} };
    c.ctl = &ctl;
    defer ctl.stopAll(&c);
    for ([_]@import("../repl.zig").RemoteMode{ .on, .ask }) |want| {
        c.remote_want = want;
        ctl.atStart(&c);
        try std.testing.expect(ctl.srv == null); // nothing started, no question that saves a setting
        try std.testing.expect((try remote_auth.Auth.load(aa, io, home)) == null);
        try std.testing.expectEqualStrings("", out.written());
    }
    try std.testing.expect(try c.line("/remote on")); // typed by hand: still works
    try std.testing.expect(ctl.srv != null);
}

test "/remote without the interactive box says so, and makes nothing" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", aa);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var r: @import("../who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0 };
    var c = Chat.init(a, io, .{ .remote = &r }, &out.writer, false);
    defer c.deinit();
    c.home = home;
    try std.testing.expect(try c.line("/remote"));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "/remote needs the interactive input box.") != null);
    try std.testing.expect((try remote_auth.Auth.load(aa, io, home)) == null);
}

test "/remote: an adopted server keeps its port, its sign-ins and its events" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const libc = @import("../../../operating_systems/pc.zig").c;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar: std.heap.ArenaAllocator = .init(a);
    defer ar.deinit();
    const aa = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", aa);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var r: @import("../who_answers/remote.zig").Remote = .{ .gpa = a, .port = 0 };
    var c = Chat.init(a, io, .{ .remote = &r }, &out.writer, false);
    defer c.deinit();
    c.home = home;
    var ctl: Ctl = .{ .chat = Fake.chat(), .addrs = &.{.{ 127, 0, 0, 1 }} };
    c.ctl = &ctl;
    defer ctl.stopAll(&c);
    // the socket a restart hands over, already bound
    const fd = libc.socket(libc.AF.INET, libc.SOCK.STREAM, 0);
    try std.testing.expect(fd >= 0);
    var one: c_int = 1;
    _ = libc.setsockopt(fd, libc.SOL.SOCKET, libc.SO.REUSEADDR, &one, @sizeOf(c_int));
    var addr: libc.sockaddr.in = .{ .family = libc.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try std.testing.expect(libc.bind(fd, @ptrCast(&addr), @sizeOf(libc.sockaddr.in)) == 0);
    try std.testing.expect(libc.listen(fd, 16) == 0);
    var bound_addr: libc.sockaddr.in = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    var len: libc.socklen_t = @sizeOf(libc.sockaddr.in);
    _ = libc.getsockname(fd, @ptrCast(&bound_addr), &len);
    const port = std.mem.bigToNative(u16, bound_addr.port);
    var auth = try remote_auth.Auth.make(aa, io, home);
    const now: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
    const code = remote_auth.totp(&auth.secret, now);
    const token = (try auth.verify(io, &code, now)).?;
    const listeners = try a.alloc(libc.fd_t, 1);
    listeners[0] = fd;
    const bound = try a.alloc([4]u8, 1);
    bound[0] = .{ 127, 0, 0, 1 };
    const kept = [_]events.Event{.{ .seq = 5, .kind = "zinc.note", .data = "{\"type\":\"zinc.note\",\"line\":\"before\"}" }};
    try ctl.adopt(&c, auth, &kept, 5, listeners, bound, port);
    try std.testing.expect(ctl.srv != null and ctl.srv.?.port == port);
    try std.testing.expect(ctl.auth.?.checkToken(&token, now)); // signed in before, still signed in
    var rd: events.Reader = .{ .log = ctl.log.?, .after = 4 };
    const ev = (try rd.next(aa, false)).?;
    try std.testing.expectEqual(@as(u64, 5), ev.seq);
    try std.testing.expectEqualStrings("", out.written()); // nothing shown again
}
