//! Whose program is at the other end of a loopback connection. 127.0.0.1 belongs to every
//! user of a computer, so "from this machine" is not yet "from the person whose chats these
//! are". Linux names the user of the other socket (sock_diag, what `ss -e` reads) in
//! microseconds; nobody has to type a key for it.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("../../operating_systems/pc.zig").c;
const linux = std.os.linux;

/// `me`: this user, or root (who reads the files on disk anyway). `unknown`: this system does
/// not say (not Linux, a kernel without sock_diag), or its answer means nothing (WSL).
pub const Owner = enum { me, stranger, unknown };

/// The user id of the last stranger `of` saw on this thread.
pub threadlocal var last_uid: u32 = std.math.maxInt(u32);

pub fn of(fd: c.fd_t) Owner {
    if (comptime builtin.os.tag != .linux) return .unknown;
    var ours: Addr = undefined;
    var theirs: Addr = undefined;
    const family = Addr.ends(fd, &ours, &theirs) orelse return .unknown;
    last_uid = std.math.maxInt(u32);
    if (look(family, theirs, ours)) |s| {
        last_uid = s.uid;
        return judge(s, c.geteuid());
    }
    // No such socket. Its program is gone, unless nothing can be looked up at all: our own end
    // (or the listener on its port) is always there
    if (look(family, ours, theirs) == null) return .unknown;
    // WSL shares its loopback with Windows, whose programs have no socket in this kernel
    const release = std.posix.uname().release;
    return if (std.ascii.findIgnoreCase(std.mem.sliceTo(&release, 0), "microsoft") != null) .unknown else .stranger;
}

const Sock = struct { state: u8, uid: u32, inode: u32 };

/// A socket its program has closed has no inode, and older kernels call its user 0: sending a
/// request and closing at once must not turn a stranger into root.
fn judge(s: Sock, my_uid: u32) Owner {
    const held = s.inode != 0 and switch (s.state) {
        1, 4, 5, 8 => true, // ESTABLISHED, FIN_WAIT1, FIN_WAIT2 (it only stopped sending), CLOSE_WAIT
        else => false,
    };
    return if (held and (s.uid == my_uid or s.uid == 0)) .me else .stranger;
}

/// An address and port as sock_diag takes them: network byte order, IPv4 in the first 4 bytes.
const Addr = struct {
    ip: [16]u8 = @splat(0),
    port: u16 = 0,

    /// Both ends of `fd` and their family; null when it is not a connected TCP socket.
    fn ends(fd: c.fd_t, ours: *Addr, theirs: *Addr) ?u8 {
        const a = get(fd, c.getsockname, ours) orelse return null;
        const b = get(fd, c.getpeername, theirs) orelse return null;
        return if (a == b) a else null;
    }

    fn get(fd: c.fd_t, comptime name: anytype, out: *Addr) ?u8 {
        var ss: c.sockaddr.storage = undefined;
        var len: c.socklen_t = @sizeOf(c.sockaddr.storage);
        if (name(fd, @ptrCast(&ss), &len) != 0) return null;
        out.* = .{};
        switch (@as(*const c.sockaddr, @ptrCast(&ss)).family) {
            c.AF.INET => {
                const in: *const c.sockaddr.in = @ptrCast(&ss);
                out.port = in.port;
                @memcpy(out.ip[0..4], std.mem.asBytes(&in.addr));
                return c.AF.INET;
            },
            c.AF.INET6 => {
                const in: *const c.sockaddr.in6 = @ptrCast(&ss);
                out.* = .{ .port = in.port, .ip = in.addr };
                return c.AF.INET6;
            },
            else => return null,
        }
    }
};

const by_family = 20; // SOCK_DIAG_BY_FAMILY
const Id = extern struct { sport: u16, dport: u16, src: [16]u8, dst: [16]u8, iface: u32 = 0, cookie: [2]u32 = @splat(~@as(u32, 0)) };
const Head = extern struct { len: u32, type: u16, flags: u16, seq: u32 = 1, pid: u32 = 0 };
const Request = extern struct { head: Head, family: u8, protocol: u8 = 6, ext: u8 = 0, pad: u8 = 0, states: u32 = ~@as(u32, 0), id: Id };
const Answer = extern struct { head: Head, family: u8, state: u8, timer: u8, retrans: u8, id: Id, expires: u32, rqueue: u32, wqueue: u32, uid: u32, inode: u32 };

/// The TCP socket at `at` that is connected to `to`, or null. The kernel answers inside send().
fn look(family: u8, at: Addr, to: Addr) ?Sock {
    const fd = c.socket(linux.AF.NETLINK, linux.SOCK.RAW | linux.SOCK.CLOEXEC, linux.NETLINK.SOCK_DIAG);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    const req: Request = .{
        .head = .{ .len = @sizeOf(Request), .type = by_family, .flags = 1 }, // NLM_F_REQUEST
        .family = family,
        .id = .{ .sport = at.port, .dport = to.port, .src = at.ip, .dst = to.ip },
    };
    if (c.send(fd, &req, @sizeOf(Request), 0) != @sizeOf(Request)) return null;
    var ans: Answer = undefined;
    const n = c.recv(fd, &ans, @sizeOf(Answer), linux.MSG.DONTWAIT);
    if (n != @sizeOf(Answer) or ans.head.type != by_family) return null;
    return .{ .state = ans.state, .uid = ans.uid, .inode = ans.inode };
}

test "the layouts are the kernel's" {
    try std.testing.expectEqual(48, @sizeOf(Id));
    try std.testing.expectEqual(16 + 56, @sizeOf(Request));
    try std.testing.expectEqual(16 + 72, @sizeOf(Answer));
}

test "this user and root are me; anyone else, and a socket nobody holds any more, is a stranger" {
    const T = struct { Sock, Owner };
    for ([_]T{
        .{ .{ .state = 1, .uid = 1000, .inode = 7 }, .me },
        .{ .{ .state = 5, .uid = 1000, .inode = 7 }, .me }, // it said all it had to say and waits
        .{ .{ .state = 1, .uid = 0, .inode = 7 }, .me },
        .{ .{ .state = 1, .uid = 1001, .inode = 7 }, .stranger },
        .{ .{ .state = 1, .uid = 65534, .inode = 7 }, .stranger },
        .{ .{ .state = 4, .uid = 0, .inode = 0 }, .stranger }, // closed: user 0 is made up
        .{ .{ .state = 6, .uid = 0, .inode = 0 }, .stranger },
        .{ .{ .state = 10, .uid = 1000, .inode = 7 }, .stranger }, // a listener on the port it had
    }) |t| try std.testing.expectEqual(t[1], judge(t[0], 1000));
}

test "over real TCP: this process is me, half closed too; after its close it is not" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // a plain IPv4 client, and one with an IPv6 socket on the same IPv4 address (Java, Go)
    for ([_]bool{ false, true }) |mapped| {
        const l = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        defer _ = c.close(l);
        var addr: c.sockaddr.in = .{ .family = c.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        try std.testing.expectEqual(0, c.bind(l, @ptrCast(&addr), @sizeOf(c.sockaddr.in)));
        try std.testing.expectEqual(0, c.listen(l, 1));
        var len: c.socklen_t = @sizeOf(c.sockaddr.in);
        try std.testing.expectEqual(0, c.getsockname(l, @ptrCast(&addr), &len));
        const client = c.socket(if (mapped) c.AF.INET6 else c.AF.INET, c.SOCK.STREAM, 0);
        if (client < 0 and mapped) return; // no IPv6 here
        var six: c.sockaddr.in6 = .{ .port = addr.port, .flowinfo = 0, .scope_id = 0, .addr = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1 } };
        const rc = if (mapped) c.connect(client, @ptrCast(&six), @sizeOf(c.sockaddr.in6)) else c.connect(client, @ptrCast(&addr), @sizeOf(c.sockaddr.in));
        try std.testing.expectEqual(0, rc);
        const s = c.accept(l, null, null);
        defer _ = c.close(s);
        if (of(s) == .unknown) return error.SkipZigTest; // this kernel does not say
        try std.testing.expectEqual(Owner.me, of(s));
        _ = c.shutdown(client, c.SHUT.WR);
        try std.testing.expectEqual(Owner.me, of(s));
        _ = c.close(client);
        try std.testing.expectEqual(Owner.stranger, of(s));
    }
    // a socket without an address (tests, local tools)
    var pair: [2]c.fd_t = undefined;
    try std.testing.expectEqual(0, c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    defer for (pair) |f| {
        _ = c.close(f);
    };
    try std.testing.expectEqual(Owner.unknown, of(pair[0]));
}
