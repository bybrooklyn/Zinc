//! The other computer, for the tests: a stand-in for ssh that never leaves this one. It carries the
//! port over itself and runs what it is told in a shell with a home and a `zn` of its own.
const std = @import("std");
const tunnel = @import("tunnel.zig");
const libc = @import("../../operating_systems/pc.zig").c;

const ssh =
    \\#!/usr/bin/python3
    \\import os, socket, subprocess, sys, threading, time
    \\d = os.path.dirname(os.path.abspath(sys.argv[0]))
    \\def has(n):
    \\    try: return open(d + '/' + n).read().strip()
    \\    except OSError: return ''
    \\with open(d + '/log', 'a') as f: f.write('%d %s\n' % (os.getpid(), ' '.join(sys.argv[1:])))
    \\if has('says'):
    \\    sys.stderr.write(has('says') + '\r\n'); sys.exit(255)
    \\if has('slow'): time.sleep(float(has('slow')))
    \\what = sys.argv[-1]
    \\if has('windows') and not what.startswith('zn '):
    \\    sys.stderr.write("'exec' is not recognized as an internal or external command,\r\n"); sys.exit(1)
    \\_, here, _, there = sys.argv[sys.argv.index('-L') + 1].split(':')
    \\s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    \\try: s.bind(('127.0.0.1', int(here))); s.listen(16)
    \\except OSError: s = None; sys.stderr.write('channel_setup_fwd_listener_tcpip: cannot listen to port: ' + here + '\r\n'); sys.stderr.flush()
    \\def pour(a, b):
    \\    try:
    \\        while True:
    \\            x = a.recv(65536)
    \\            if not x: break
    \\            b.sendall(x)
    \\        b.shutdown(socket.SHUT_WR)
    \\    except OSError: pass
    \\def carry():
    \\    while True:
    \\        c, _ = s.accept()
    \\        if has('dead') == str(os.getpid()): keep.append(c); continue
    \\        try: o = socket.create_connection(('127.0.0.1', int(there)))
    \\        except OSError: c.close(); continue
    \\        for p in ((c, o), (o, c)): threading.Thread(target=pour, args=p, daemon=True).start()
    \\keep = []
    \\if s: threading.Thread(target=carry, daemon=True).start()
    \\P = subprocess.PIPE # (what runs over there never holds what ssh has here)
    \\p = subprocess.Popen(['/bin/sh', '-c', what], bufsize=0, stdin=P, stdout=P, stderr=P, start_new_session=True, env={'HOME': d, 'PATH': d + '/bin:/usr/bin:/bin', 'D': d})
    \\def pipe(a, b, end=lambda: None):
    \\    try:
    \\        while True:
    \\            x = os.read(a, 65536)
    \\            if not x: break
    \\            if has('dead') != str(os.getpid()): os.write(b, x)
    \\    except OSError: pass
    \\    end()
    \\threading.Thread(target=pipe, args=(0, p.stdin.fileno(), p.stdin.close), daemon=True).start()
    \\outs = [threading.Thread(target=pipe, args=(a.fileno(), b)) for a, b in ((p.stdout, 1), (p.stderr, 2))]
    \\for x in outs: x.start()
    \\r = p.wait()
    \\for x in outs: x.join()
    \\os._exit(r if r >= 0 else 255)
    \\
;

const zn =
    \\#!/bin/sh
    \\trap '' PIPE # (nobody listens any more while it speaks: it still says that it ended)
    \\[ "$1" = over-ssh ] || exit 1
    \\if [ -f "$D/old" ]; then echo "zn: unknown command 'over-ssh'" >&2; exit 1; fi
    \\word() { printf '%s\n' "zinc-over-ssh {\"zinc\":\"1.2.0\",\"speaks\":1,\"port\":$(cat "$D/port"),\"state\":\"$(cat "$D/state")\",\"why\":\"out of memory\",\"model\":\"qwen4-35b-a3b\",\"props\":$(cat "$D/props")}"; }
    \\echo "Welcome to this computer"
    \\word
    \\while read -r x; do
    \\  case $x in start) cat "$D/started" >"$D/state";; esac
    \\  word
    \\done
    \\echo over >>"$D/ends"
    \\
;

pub const Pc = struct {
    tmp: std.testing.TmpDir,
    dir: []const u8,
    a: std.mem.Allocator, // an arena

    /// `port`: a Zinc server that answers.
    pub fn init(p: *Pc, a: std.mem.Allocator, port: u16) !void {
        const io = std.testing.io;
        if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
        std.Io.Dir.cwd().access(io, "/usr/bin/python3", .{}) catch return error.SkipZigTest;
        p.* = .{ .tmp = std.testing.tmpDir(.{}), .dir = "", .a = a };
        errdefer p.tmp.cleanup();
        p.dir = try p.tmp.dir.realPathFileAlloc(io, ".", a);
        try p.tmp.dir.createDirPath(io, "bin");
        const exe: std.Io.Dir.WriteFileOptions = .{ .sub_path = "ssh", .data = ssh, .flags = .{ .permissions = .fromMode(0o755) } };
        try p.tmp.dir.writeFile(io, exe);
        try p.tmp.dir.writeFile(io, .{ .sub_path = "bin/zn", .data = zn, .flags = exe.flags });
        try p.put("port", try std.fmt.allocPrint(a, "{d}", .{port}));
        try p.put("state", "up");
        try p.put("props", try std.json.Stringify.valueAlloc(a, @as([]const u8, "{\"model_path\":\"/m\",\"total_slots\":2,\"default_generation_settings\":{\"n_ctx\":70000,\"card_ctx\":0}}"), .{}));
        try p.put("started", "up");
        tunnel.program = try std.fs.path.join(a, &.{ p.dir, "ssh" });
    }

    pub fn deinit(p: *Pc) void {
        tunnel.program = null;
        p.tmp.cleanup();
    }

    pub fn put(p: *Pc, name: []const u8, s: []const u8) !void {
        try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = s });
    }

    pub fn get(p: *Pc, name: []const u8) []const u8 {
        return p.tmp.dir.readFileAlloc(std.testing.io, name, p.a, .limited(1 << 20)) catch "";
    }

    /// How often ssh was started.
    pub fn times(p: *Pc) usize {
        return std.mem.count(u8, p.get("log"), "\n");
    }

    /// The last ssh that was started.
    pub fn pid(p: *Pc) libc.pid_t {
        const l = std.mem.trimEnd(u8, p.get("log"), "\n");
        const at = if (std.mem.lastIndexOfScalar(u8, l, '\n')) |i| i + 1 else 0;
        return std.fmt.parseInt(libc.pid_t, std.mem.sliceTo(l[at..], ' '), 10) catch 0;
    }
};
