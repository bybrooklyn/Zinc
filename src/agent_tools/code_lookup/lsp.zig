//! A language server of the user's (lsp_servers.zig), kept beside the chat: it is told of each change
//! and tells which errors are new, also in other files. It runs as a command does, in the same
//! sandbox (shell.zig): the project is read-only for it, there is no network, no login is in its
//! environment, and two named pipes in a folder of its own lead to it. What it wants to change
//! itself is refused. All that it says is data: it is shown as the text of an error, never followed.
//! One thread talks to it. The chat puts its changes into a list and waits as long as it likes.
const std = @import("std");
const shell = @import("../shell/shell.zig");
const wire = @import("lsp_wire.zig");
const servers = @import("lsp_servers.zig");
const others = @import("lsp_others.zig");
const asks = @import("lsp_ask.zig");
const js = @import("../../server/api/formats/json_fast.zig");
const deep = @import("../../server/api/formats/json_deep.zig");
const c = @import("../../operating_systems/pc.zig").c;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Flag = std.atomic.Value(bool);
const win = @import("builtin").os.tag == .windows;

const quiet_ms = 120; // nothing more came for so long
const load_ms = 500; // a server that has not begun to answer by then takes seconds
const settle_ms = 20_000; // and longer than this nobody waits for it
const max_open = 24; // files
const max_shown = 40; // errors of one time

pub const Change = struct {
    path: []const u8, // whole
    before: ?[]const u8, // null: a new file
    after: []const u8,
    said: []const u32 = &.{}, // lines whose errors the model has been told already
};

pub const Options = struct {
    server: *const servers.Server,
    command: []const u8,
    root: []const u8, // the project
    dir: []const u8, // the server's own root in it
    cache: []const u8,
    tmp: []const u8, // a new folder, for this server alone
    home: []const u8 = "",
    held: ?@import("../files/held.zig").Held = null,
    mem_mb: u32,
    init: []const u8 = "", // in place of the server's own initializationOptions
    own_crates: bool = false,
    idle_ms: i64 = 10 * 60 * 1000,
};

/// What it found since it was last asked.
pub const News = struct {
    raw: []const u8 = "", // "a.c:3:5: error: ..." each
    n: usize = 0, // so many
    still: []const u8 = "", // places of those from before
    still_n: usize = 0,
    clear: bool = false, // there were some, and now there are none
    whole: bool = false, // it was through with the last change
};

const Diag = struct { line: u32, col: u32, msg: []const u8, hash: u64 };
const Set = struct {
    ar: std.heap.ArenaAllocator,
    all: []const Diag = &.{},
};

const Doc = struct {
    open: bool = false,
    v: i64 = 0, // sent
    got: i64 = 0, // and the one it last spoke of
    busy: bool = false, // clangd says so
    odd: bool = false, // it was read without its flags: nothing of it counts
    size: u64 = 0, // on disk, when it was sent
    mtime: i96 = 0,
    used: i64 = 0,
    pushed: Set,
    pulled: Set,
    told: std.ArrayList(u64) = .empty, // the errors that are known
    lines: std.ArrayList(u32) = .empty, // those told since the last change
    // nothing is known of the time before the change: of what it answers, and of what it says by itself
    new_pull: bool = true,
    new_push: bool = true,
};

pub const Client = struct {
    gpa: Allocator,
    io: std.Io,
    ar: std.heap.ArenaAllocator, // as long as it lives
    o: Options,
    in: c_int = -1, // to it
    out: c_int = -1, // from it
    wake: [2]c_int = .{ -1, -1 },
    halt: Flag = .init(false),
    over: Flag = .init(false), // the program has ended
    loaded: Flag = .init(false), // it has read the project and answers
    done: Flag = .init(false), // and so has the thread that talks to it
    why: []const u8 = "", // valid once `done`
    idle: bool = false, // it ended because nothing was asked of it
    runner: ?std.Thread = null,
    talker: ?std.Thread = null,
    got: anyerror!shell.Out = error.Unfinished,

    mu: std.atomic.Mutex = .unlocked, // for these
    list: std.ArrayList(Item) = .empty,
    asked: ?*Asked = null,
    seq: u64 = 0,
    through: u64 = 0, // up to this change it has been looked at
    seen: u64 = 0, // up to this one a first look was taken, while a compiler still runs
    took_ms: ?i64 = null, // the last one; the first does not count: the project is read with it
    news: std.ArrayList(u8) = .empty,
    news_n: usize = 0,
    still: std.ArrayList(u8) = .empty,
    still_n: usize = 0,
    clear: bool = false,
    taken: bool = false, // the chat has told it: from now on that is known

    // the talker's own
    now: std.ArrayList(One) = .empty, // what `news` is about
    r: wire.Reader,
    docs: std.StringArrayHashMapUnmanaged(*Doc) = .empty,
    ready: bool = false,
    utf8: bool = false, // it counts bytes in a line, else UTF-16
    said: []const u8 = "", // with the error that it answered
    pull: bool = false, // it answers what is wrong with a file
    work: std.ArrayList(u64) = .empty, // what it says it is busy with
    heard: i64 = 0,
    sent: i64 = 0,
    id: i64 = 0,
    want: i64 = -1,
    reply: ?Value = null,
    failed: ?i64 = null, // its code
    reply_ar: std.heap.ArenaAllocator,
    last: ?others.Edit = null, // the change that errors are measured by
    last_ar: std.heap.ArenaAllocator,
    dirty: bool = false, // it said something since the last look

    const One = struct { d: *Doc, hash: u64, line: u32 };
    const Item = struct { ar: std.heap.ArenaAllocator, x: Change, seq: u64 };
    /// A question of the chat's, which waits for it. It is freed by whoever comes last.
    const Asked = struct { ar: std.heap.ArenaAllocator, q: asks.Ask, got: ?asks.Answer = null, state: std.atomic.Value(u8) = .init(0) };

    /// Starts it. `gpa` is used by its threads too.
    pub fn start(gpa: Allocator, io: std.Io, o: Options) !*Client {
        if (win) return error.Unsupported;
        const k = try gpa.create(Client);
        errdefer gpa.destroy(k);
        k.* = .{ .gpa = gpa, .io = io, .ar = .init(gpa), .o = o, .r = .{ .gpa = gpa }, .reply_ar = .init(gpa), .last_ar = .init(gpa) };
        errdefer k.free();
        const a = k.ar.allocator();
        k.o.command = try a.dupe(u8, o.command);
        k.o.root = try a.dupe(u8, o.root);
        k.o.dir = try a.dupe(u8, o.dir);
        k.o.cache = try a.dupe(u8, o.cache);
        k.o.tmp = try a.dupe(u8, o.tmp);
        k.o.home = try a.dupe(u8, o.home);
        k.o.init = try a.dupe(u8, if (o.init.len > 0) o.init else o.server.init);
        try std.Io.Dir.cwd().createDirPath(io, k.o.tmp);
        k.in = try fifo(a, k.o.tmp, "in");
        k.out = try fifo(a, k.o.tmp, "out");
        if (c.pipe(&k.wake) != 0) return error.SystemResources;
        for (k.wake) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        k.runner = try std.Thread.spawn(.{}, run, .{k});
        errdefer k.end();
        k.talker = try std.Thread.spawn(.{}, talk, .{k});
        return k;
    }

    /// Both ends stay open here, so that neither side waits for the other to come.
    fn fifo(a: Allocator, dir: []const u8, name: []const u8) !c_int {
        const p = try std.fs.path.joinZ(a, &.{ dir, name });
        _ = c.unlink(p);
        if (mkfifo(p, 0o600) != 0) return error.SystemResources;
        const fd = c.open(p, .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true });
        return if (fd < 0) error.SystemResources else fd;
    }

    fn end(k: *Client) void {
        k.halt.store(true, .release);
        k.ring();
        if (k.talker) |t| t.join();
        if (k.runner) |t| t.join();
        k.talker = null;
        k.runner = null;
    }

    /// Ends it, whatever it does. (It has nothing of ours that could be lost.)
    pub fn deinit(k: *Client) void {
        k.end();
        const gpa = k.gpa;
        k.free();
        gpa.destroy(k);
    }

    fn free(k: *Client) void {
        for ([_]c_int{ k.in, k.out, k.wake[0], k.wake[1] }) |fd| if (fd >= 0) {
            _ = c.close(fd);
        };
        std.Io.Dir.cwd().deleteTree(k.io, k.o.tmp) catch {};
        for (k.list.items) |*x| x.ar.deinit();
        k.list.deinit(k.gpa);
        if (k.asked) |x| x.ar.deinit();
        k.news.deinit(k.gpa);
        k.now.deinit(k.gpa);
        k.still.deinit(k.gpa);
        for (k.docs.keys(), k.docs.values()) |p, d| k.drop(p, d);
        k.docs.deinit(k.gpa);
        k.work.deinit(k.gpa);
        k.r.deinit();
        k.reply_ar.deinit();
        k.last_ar.deinit();
        k.ar.deinit();
    }

    fn drop(k: *Client, p: []const u8, d: *Doc) void {
        d.pushed.ar.deinit();
        d.pulled.ar.deinit();
        d.told.deinit(k.gpa);
        d.lines.deinit(k.gpa);
        k.gpa.destroy(d);
        k.gpa.free(p);
    }

    fn lock(k: *Client) void {
        while (!k.mu.tryLock()) std.atomic.spinLoopHint();
    }

    fn ring(k: *Client) void {
        _ = c.write(k.wake[1], "x", 1);
    }

    /// A file was changed, and stands on the disk so. The number to wait for.
    pub fn change(k: *Client, x: Change) !u64 {
        var ar: std.heap.ArenaAllocator = .init(k.gpa);
        errdefer ar.deinit();
        const a = ar.allocator();
        const own: Change = .{ .path = try a.dupe(u8, x.path), .before = if (x.before) |b| try a.dupe(u8, b) else null, .after = try a.dupe(u8, x.after), .said = try a.dupe(u32, x.said) };
        k.lock();
        defer k.mu.unlock();
        try k.list.append(k.gpa, .{ .ar = ar, .x = own, .seq = k.seq + 1 });
        k.seq += 1;
        k.ring();
        return k.seq;
    }

    /// Waits until it is through with `seq`; false: it is not, or it ended, or it still reads the project.
    pub fn wait(k: *Client, seq: u64, ms: i64, stop: ?*const fn (*anyopaque) bool, ctx: *anyopaque) bool {
        const until = shell.ms(k.io) + ms;
        const start_ = @min(until, shell.ms(k.io) + load_ms);
        while (true) {
            {
                k.lock();
                defer k.mu.unlock();
                if (k.through >= seq) return true;
                // (what its compiler finds comes later than anybody waits)
                if (k.seen >= seq and k.loaded.load(.acquire) and k.pull and (k.took_ms orelse ms) >= ms) return false;
            }
            if (k.done.load(.acquire) or shell.ms(k.io) >= if (k.loaded.load(.acquire)) until else start_) return false;
            if (stop) |f| if (f(ctx)) return false;
            std.Io.sleep(k.io, .fromMilliseconds(5), .awake) catch return false;
        }
    }

    /// Asks it. Null: it did not answer within `ms`, or ended.
    pub fn question(k: *Client, a: Allocator, q: asks.Ask, ms: i64, stop: ?*const fn (*anyopaque) bool, ctx: *anyopaque) !?asks.Answer {
        var ar: std.heap.ArenaAllocator = .init(k.gpa);
        const x = ar.allocator().create(Asked) catch |e| {
            ar.deinit();
            return e;
        };
        x.* = .{ .ar = ar, .q = undefined };
        const own = x.ar.allocator();
        x.q = .{ .do = q.do, .name = try own.dupe(u8, q.name), .path = try own.dupe(u8, q.path), .to = try own.dupe(u8, q.to) };
        {
            k.lock();
            defer k.mu.unlock();
            if (k.asked) |old| old.ar.deinit(); // (one that nobody waited for, and that was not begun)
            k.asked = x;
        }
        k.ring();
        const until = shell.ms(k.io) + ms;
        while (x.state.load(.acquire) != 2) {
            const over = k.done.load(.acquire) or shell.ms(k.io) >= until or (stop != null and stop.?(ctx));
            if (!over) {
                std.Io.sleep(k.io, .fromMilliseconds(5), .awake) catch {};
                continue;
            }
            k.lock();
            defer k.mu.unlock();
            if (k.asked == x) { // not begun
                k.asked = null;
                x.ar.deinit();
                return null;
            }
            if (x.state.swap(1, .acq_rel) == 0) return null; // the other side frees it
            break;
        }
        var end_ = x.ar;
        defer end_.deinit();
        const got = x.got orelse return null;
        const edits = try a.alloc(asks.Edit, got.edits.len);
        for (edits, got.edits) |*o, e| o.* = .{ .path = try a.dupe(u8, e.path), .before = try a.dupe(u8, e.before), .after = try a.dupe(u8, e.after) };
        return .{ .ok = got.ok, .text = try a.dupe(u8, got.text), .edits = edits };
    }

    /// On the talker's thread.
    fn attend(k: *Client) !void {
        k.lock();
        const x = k.asked orelse return k.mu.unlock();
        k.asked = null;
        k.mu.unlock();
        defer if (x.state.swap(2, .acq_rel) == 1) { // nobody waits any more
            var ar = x.ar;
            ar.deinit();
        };
        try k.follow();
        x.got = try asks.answer(k, x.ar.allocator(), x.q);
    }

    /// Something new that nobody took, about a change that it is through with.
    pub fn waiting(k: *Client) bool {
        k.lock();
        defer k.mu.unlock();
        return k.news_n > 0 and k.through == k.seq;
    }

    /// Whether something is to be told of `seq` already, though it is not through.
    pub fn some(k: *Client, seq: u64) bool {
        k.lock();
        defer k.mu.unlock();
        return k.news_n > 0 and k.seen >= seq;
    }

    /// How long the last change took; null: that is not known yet.
    pub fn took(k: *Client) ?i64 {
        k.lock();
        defer k.mu.unlock();
        return k.took_ms;
    }

    /// What is new. It is told once.
    pub fn take(k: *Client, a: Allocator) !News {
        k.lock();
        defer k.mu.unlock();
        const n: News = .{ .raw = try a.dupe(u8, k.news.items), .n = k.news_n, .still = try a.dupe(u8, k.still.items), .still_n = k.still_n, .clear = k.clear, .whole = k.through == k.seq };
        k.news.clearRetainingCapacity();
        k.still.clearRetainingCapacity();
        k.news_n = 0;
        k.still_n = 0;
        k.clear = false;
        k.taken = true;
        return n;
    }

    fn halted(ctx: *anyopaque) bool {
        const k: *Client = @ptrCast(@alignCast(ctx));
        return k.halt.load(.acquire);
    }

    fn run(k: *Client) void {
        k.got = k.program();
        k.over.store(true, .release);
        k.ring();
    }

    fn program(k: *Client) !shell.Out {
        const a = k.ar.allocator(); // (nobody else takes from it any more)
        const t = shell.own_tmp;
        return shell.run(a, k.io, .{
            .root = k.o.root,
            // (what it says on its way out is kept, a little of it)
            .command = try std.fmt.allocPrint(a, "cd {s} && {{ {s}; }} 2>&1 < \"{s}/in\" > \"{s}/out\" | {{ head -c 2000; cat > /dev/null; }}", .{ try word(a, k.o.dir), k.o.command, t, t }),
            .cache = k.o.cache,
            .tmp = k.o.tmp,
            .look = true,
            .held = k.o.held,
            .out = .all,
            .timeout_s = 7 * 24 * 3600,
            .stop = halted,
            .stop_ctx = k,
            .mem_mb = k.o.mem_mb,
            .own_crates = k.o.own_crates,
            .cores = @intCast(@min(4, @max(1, (std.Thread.getCpuCount() catch 4) / 2))),
        });
    }

    fn talk(k: *Client) void {
        var e: ?anyerror = null;
        k.session() catch |x| {
            e = x;
        };
        k.halt.store(true, .release);
        if (k.runner) |t| t.join();
        k.runner = null;
        if (!k.idle) k.why = k.reason(e) catch "";
        k.done.store(true, .release);
    }

    /// Why it is gone, in a few words. `runner` is at its end.
    fn reason(k: *Client, e: ?anyerror) ![]const u8 {
        const a = k.ar.allocator();
        const r = k.got catch |x| return std.fmt.allocPrint(a, "it did not start ({s})", .{shell.inWords(x)});
        if (r.end == .exited and (r.code == 137 or r.code == 128 + 9)) return std.fmt.allocPrint(a, "it needed more than {d} MB of memory", .{k.o.mem_mb});
        const said = std.mem.trim(u8, r.text, " \n");
        if (r.end == .exited) return std.fmt.allocPrint(a, "it ended by itself (exit {d}){s}{s}", .{ r.code, if (said.len > 0) ": " else "", said[0..@min(said.len, 300)] });
        return std.fmt.allocPrint(a, "it did not answer as it should ({s})", .{if (e) |x| @errorName(x) else "no error"});
    }

    // --- the talker ---

    fn session(k: *Client) !void {
        try k.hello();
        var used = shell.ms(k.io);
        while (!k.halt.load(.acquire)) {
            if (k.first()) {
                try k.changes();
                used = shell.ms(k.io);
                continue;
            }
            if (k.wanted()) {
                try k.attend();
                used = shell.ms(k.io);
                continue;
            }
            try k.listen(500);
            // (rust's own check, or a slow file, speaks after we stopped to wait)
            if (k.dirty and k.calm()) try k.look(true);
            if (shell.ms(k.io) - used > k.o.idle_ms) {
                k.idle = true;
                _ = k.ask("shutdown", null, 2000) catch {};
                return k.tell("exit", null);
            }
        }
    }

    fn first(k: *Client) bool {
        k.lock();
        defer k.mu.unlock();
        return k.list.items.len > 0;
    }

    fn wanted(k: *Client) bool {
        k.lock();
        defer k.mu.unlock();
        return k.asked != null;
    }

    fn hello(k: *Client) !void {
        var ar: std.heap.ArenaAllocator = .init(k.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const at = try wire.uri(a, k.o.dir);
        const yes = .{ .dynamicRegistration = false };
        const got = try k.ask("initialize", .{
            .processId = null,
            .clientInfo = .{ .name = "Zinc" },
            .rootUri = at,
            .workspaceFolders = &.{.{ .uri = at, .name = std.fs.path.basename(k.o.dir) }},
            .initializationOptions = try js.parse(a, k.o.init),
            .capabilities = .{
                .general = .{ .positionEncodings = &.{"utf-8"} },
                .window = .{ .workDoneProgress = true },
                .workspace = .{ .applyEdit = false, .configuration = true, .workspaceFolders = true, .didChangeWatchedFiles = yes },
                .textDocument = .{
                    .synchronization = .{ .didSave = true },
                    .publishDiagnostics = .{ .versionSupport = true, .relatedInformation = false },
                    .diagnostic = yes,
                    .hover = .{ .contentFormat = &.{"plaintext"} },
                },
                .experimental = .{ .serverStatusNotification = true },
            },
        }, 60_000);
        if (get(got, "capabilities")) |v| {
            k.pull = get(v, "diagnosticProvider") != null;
            if (get(v, "positionEncoding")) |x| k.utf8 = x == .string and std.mem.eql(u8, x.string, "utf-8");
        }
        try k.tell("initialized", struct {}{});
        // rust-analyzer says when it has read the project; the others answer at once
        k.ready = !std.mem.eql(u8, k.o.server.name, "rust-analyzer");
        const until = shell.ms(k.io) + 180_000;
        while (!k.ready and shell.ms(k.io) < until) try k.listen(200);
        k.ready = true;
        k.loaded.store(true, .release);
    }

    /// All that is waiting, and then one look at what it says.
    fn changes(k: *Client) !void {
        const t0 = shell.ms(k.io);
        try k.settle();
        for (k.docs.values()) |d| d.lines.clearRetainingCapacity();
        try k.follow();
        var seq: u64 = 0;
        while (true) {
            k.lock();
            var x: Item = if (k.list.items.len > 0) k.list.orderedRemove(0) else {
                k.mu.unlock();
                break;
            };
            k.mu.unlock();
            defer x.ar.deinit();
            seq = x.seq;
            try k.one(x.ar.allocator(), x.x);
        }
        const until = shell.ms(k.io) + settle_ms;
        var early = false;
        while (!k.calm() and shell.ms(k.io) < until) {
            if (k.first()) return; // the next one is there: it is looked at with that
            try k.listen(30);
            const now = shell.ms(k.io);
            if (early or now - k.sent < quiet_ms or (!k.pull and now - k.heard < quiet_ms)) continue;
            early = true; // what the server itself finds; the compiler that it runs takes longer
            try k.look(false);
            k.lock();
            k.seen = seq;
            k.mu.unlock();
        }
        try k.look(true);
        k.lock();
        defer k.mu.unlock();
        if (k.through > 0) k.took_ms = shell.ms(k.io) - t0;
        k.through = seq;
    }

    /// Whether it has nothing more to say.
    pub fn calm(k: *Client) bool {
        const now = shell.ms(k.io);
        if (!k.ready or k.work.items.len > 0 or now - k.heard < quiet_ms or now - k.sent < k.o.server.after_ms) return false;
        for (k.docs.values()) |d| {
            if (d.busy) return false;
            if (d.open and !k.pull and d.got < d.v and now - k.sent < 3000) return false;
        }
        return true;
    }

    fn one(k: *Client, a: Allocator, x: Change) !void {
        const d = try k.doc(x.path);
        if (!d.open) if (x.before) |b| {
            // what was wrong before is not new
            try k.open(a, x.path, d, b);
            const until = shell.ms(k.io) + settle_ms;
            while (!k.calm() and shell.ms(k.io) < until) try k.listen(30);
            try k.pulls();
            try k.know(d);
            d.new_pull = false;
            d.new_push = k.pull; // (then that is a compiler's, which has not run on this)
        };
        _ = k.last_ar.reset(.retain_capacity);
        k.last = try others.edit(k.last_ar.allocator(), x.path, x.before, x.after);
        if (d.open) try k.send(a, x.path, d, x.after) else try k.open(a, x.path, d, x.after);
        d.lines.clearRetainingCapacity();
        try d.lines.appendSlice(k.gpa, x.said);
        k.stand(x.path, d);
        try k.saved(a, x.path, x.before == null);
        for (try others.find(a, k.io, k.o.dir, k.o.home, k.o.server, x.path, k.last.?)) |p| {
            const y = try k.doc(p);
            y.used = shell.ms(k.io);
            if (y.open) continue;
            const text = std.Io.Dir.cwd().readFileAlloc(k.io, p, a, .limited(1 << 20)) catch continue;
            try k.open(a, p, y, text);
            k.stand(p, y);
        }
        try k.fewer(a);
    }

    pub fn doc(k: *Client, p: []const u8) !*Doc {
        const g = try k.docs.getOrPut(k.gpa, p);
        if (g.found_existing) return g.value_ptr.*;
        errdefer _ = k.docs.swapRemove(p);
        const own = try k.gpa.dupe(u8, p);
        errdefer k.gpa.free(own);
        const d = try k.gpa.create(Doc);
        d.* = .{ .pushed = .{ .ar = .init(k.gpa) }, .pulled = .{ .ar = .init(k.gpa) } };
        g.key_ptr.* = own;
        g.value_ptr.* = d;
        return d;
    }

    pub fn open(k: *Client, a: Allocator, p: []const u8, d: *Doc, text: []const u8) !void {
        d.v += 1;
        d.open = true;
        d.used = shell.ms(k.io);
        try k.tell("textDocument/didOpen", .{ .textDocument = .{ .uri = try wire.uri(a, p), .languageId = k.o.server.id(p) orelse "", .version = d.v, .text = text } });
    }

    fn send(k: *Client, a: Allocator, p: []const u8, d: *Doc, text: []const u8) !void {
        d.v += 1;
        d.used = shell.ms(k.io);
        try k.tell("textDocument/didChange", .{ .textDocument = .{ .uri = try wire.uri(a, p), .version = d.v }, .contentChanges = &.{.{ .text = text }} });
    }

    fn saved(k: *Client, a: Allocator, p: []const u8, new: bool) !void {
        const at = try wire.uri(a, p);
        try k.tell("workspace/didChangeWatchedFiles", .{ .changes = &.{.{ .uri = at, .type = @as(u8, if (new) 1 else 2) }} });
        try k.tell("textDocument/didSave", .{ .textDocument = .{ .uri = at } });
    }

    /// Remembers what of it is on the disk.
    pub fn stand(k: *Client, p: []const u8, d: *Doc) void {
        const st = std.Io.Dir.cwd().statFile(k.io, p, .{}) catch return;
        d.size = st.size;
        d.mtime = st.mtime.nanoseconds;
    }

    /// Files that a command or the user changed since.
    fn follow(k: *Client) !void {
        var ar: std.heap.ArenaAllocator = .init(k.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        for (k.docs.keys(), k.docs.values()) |p, d| {
            if (!d.open or k.waits(p)) continue;
            const st = std.Io.Dir.cwd().statFile(k.io, p, .{}) catch {
                try k.close(a, p, d);
                continue;
            };
            if (st.size == d.size and st.mtime.nanoseconds == d.mtime) continue;
            const text = std.Io.Dir.cwd().readFileAlloc(k.io, p, a, .limited(4 << 20)) catch continue;
            try k.send(a, p, d, text);
            k.stand(p, d);
            try k.saved(a, p, false);
        }
    }

    /// A change to it is in the list.
    fn waits(k: *Client, p: []const u8) bool {
        k.lock();
        defer k.mu.unlock();
        for (k.list.items) |*x| if (std.mem.eql(u8, x.x.path, p)) return true;
        return false;
    }

    fn close(k: *Client, a: Allocator, p: []const u8, d: *Doc) !void {
        d.open = false;
        d.busy = false;
        d.new_pull = true;
        d.new_push = true;
        for ([_]*Set{ &d.pushed, &d.pulled }) |s| {
            s.all = &.{};
            _ = s.ar.reset(.free_all);
        }
        d.told.clearRetainingCapacity();
        try k.tell("textDocument/didClose", .{ .textDocument = .{ .uri = try wire.uri(a, p) } });
    }

    /// The files that were longest not needed are closed again.
    fn fewer(k: *Client, a: Allocator) !void {
        while (true) {
            var n: usize = 0;
            var old: ?usize = null;
            for (k.docs.values(), 0..) |d, i| if (d.open) {
                n += 1;
                if (old == null or d.used < k.docs.values()[old.?].used) old = i;
            };
            if (n <= max_open) return;
            try k.close(a, k.docs.keys()[old.?], k.docs.values()[old.?]);
        }
    }

    /// Asks for the errors of the open files, where it answers that.
    pub fn pulls(k: *Client) !void {
        if (!k.pull) return;
        var ar: std.heap.ArenaAllocator = .init(k.gpa);
        defer ar.deinit();
        var i: usize = 0; // (an answer can bring a file that was not in the list)
        while (i < k.docs.count()) : (i += 1) {
            const p, const d = .{ k.docs.keys()[i], k.docs.values()[i] };
            if (!d.open) continue;
            const q = .{ .textDocument = .{ .uri = try wire.uri(ar.allocator(), p) } };
            const got = for (0..5) |_| {
                break k.ask("textDocument/diagnostic", q, 10_000) catch |e| {
                    if (e != error.Refused) return e;
                    if (k.failed != -32801 and k.failed != -32802) break null; // else: it is not so far, or changed its mind
                    try k.listen(100);
                    continue;
                };
            } else null;
            const v = got orelse continue;
            if (get(v, "kind")) |x| if (x == .string and std.mem.eql(u8, x.string, "unchanged")) continue;
            try k.keep(d, &d.pulled, get(v, "items"));
        }
    }

    fn keep(k: *Client, d: *Doc, s: *Set, v: ?Value) !void {
        _ = s.ar.reset(.retain_capacity);
        s.all = &.{};
        const a = s.ar.allocator();
        if (v == null or v.? != .array) return;
        var out: std.ArrayList(Diag) = .empty;
        if (s == &d.pushed) d.odd = false;
        for (v.?.array.items) |x| {
            const code = get(x, "code");
            if (code) |y| if (y == .string and (std.mem.startsWith(u8, y.string, "drv_") or std.mem.eql(u8, y.string, "pp_file_not_found"))) {
                d.odd = true;
            };
            if (get(x, "severity")) |y| if (y == .integer and y.integer > 1) continue;
            const from = get(get(x, "range") orelse continue, "start") orelse continue;
            const msg = get(x, "message") orelse continue;
            if (msg != .string or out.items.len >= 500) continue;
            const m = try oneLine(a, msg.string);
            var h: std.hash.Wyhash = .init(0);
            for (m) |ch| if (!std.ascii.isDigit(ch)) h.update(&.{ch});
            try out.append(a, .{ .line = num(get(from, "line")) +| 1, .col = num(get(from, "character")) +| 1, .msg = m, .hash = h.final() });
        }
        s.all = out.items;
        _ = k;
    }

    pub fn know(k: *Client, d: *Doc) !void {
        d.told.clearRetainingCapacity();
        for ([_][]const Diag{ d.pulled.all, d.pushed.all }) |l| for (l) |x| try d.told.append(k.gpa, x.hash);
    }

    /// What the chat has told by now is known.
    fn settle(k: *Client) !void {
        k.lock();
        const told = k.taken;
        k.taken = false;
        k.mu.unlock();
        if (!told) return;
        for (k.now.items) |x| {
            try x.d.told.append(k.gpa, x.hash);
            try x.d.lines.append(k.gpa, x.line);
        }
        k.now.clearRetainingCapacity();
    }

    /// Compares what is wrong now with what is known, and leaves the rest for the chat. What was left
    /// for it before and is mended by now goes. `whole`: it is through, so what a file seen for the
    /// first time has is known from now on.
    fn look(k: *Client, whole: bool) anyerror!void {
        try k.pulls();
        k.dirty = false;
        try k.settle();
        var ar: std.heap.ArenaAllocator = .init(k.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        var raw: std.ArrayList(u8) = .empty;
        var still: std.ArrayList(u8) = .empty;
        var old: usize = 0;
        var had = false;
        var new: std.ArrayList(One) = .empty;
        for (k.docs.keys(), k.docs.values()) |p, d| {
            had = had or d.told.items.len > 0;
            if (d.odd) continue;
            var left: std.ArrayList(u64) = .empty; // of the known ones
            try left.appendSlice(a, d.told.items);
            var lines: std.ArrayList(u32) = .empty; // told already in other words, by the compiler or by another check
            try lines.appendSlice(a, d.lines.items);
            var text: ?[]const u8 = null;
            var here = false;
            for ([_][]const Diag{ d.pulled.all, d.pushed.all }, [_]bool{ d.new_pull, d.new_push }) |l, fresh| for (l) |x| {
                here = true;
                const place = try std.fmt.allocPrint(a, "{s}:{d}", .{ k.rel(p), x.line });
                if (std.mem.indexOfScalar(u64, left.items, x.hash)) |i| {
                    _ = left.swapRemove(i);
                    if (std.mem.indexOfScalar(u32, lines.items, x.line) != null) continue;
                    try lines.append(a, x.line);
                    old += 1;
                    if (old <= 8) try still.print(a, "{s}{s}", .{ if (old == 1) "" else ", ", place });
                    continue;
                }
                const seen = std.mem.indexOfScalar(u32, lines.items, x.line) != null;
                if (seen or (fresh and !try k.touched(a, p, x, &text))) {
                    try d.told.append(k.gpa, x.hash);
                    continue;
                }
                try lines.append(a, x.line);
                try new.append(a, .{ .d = d, .hash = x.hash, .line = x.line });
                if (new.items.len <= max_shown) try raw.print(a, "{s}:{d}: error: {s}\n", .{ place, x.col, x.msg });
            };
            if (!here or d.told.items.len > 2000) try k.know(d);
            if (whole) {
                d.new_pull = false;
                d.new_push = false;
            }
        }
        if (old > 8) try still.appendSlice(a, ", ...");
        k.lock();
        if (k.taken) { // while we looked: what it took is not new now
            k.mu.unlock();
            return k.look(whole);
        }
        defer k.mu.unlock();
        k.now.clearRetainingCapacity();
        try k.now.appendSlice(k.gpa, new.items);
        k.news.clearRetainingCapacity();
        k.still.clearRetainingCapacity();
        try k.news.appendSlice(k.gpa, raw.items);
        try k.still.appendSlice(k.gpa, still.items);
        k.news_n = k.now.items.len;
        k.still_n = old;
        k.clear = k.news_n == 0 and old == 0 and (had or k.clear);
    }

    /// The first look at a file: does its error have to do with the change?
    fn touched(k: *Client, a: Allocator, p: []const u8, x: Diag, text: *?[]const u8) !bool {
        const e = if (k.last) |*e| e else return false;
        if (text.* == null) text.* = std.Io.Dir.cwd().readFileAlloc(k.io, p, a, .limited(4 << 20)) catch "";
        return e.touches(p, x.line, x.msg, text.*.?);
    }

    pub fn rel(k: *const Client, p: []const u8) []const u8 {
        return if (shell.under(p, k.o.root)) p[k.o.root.len + 1 ..] else p;
    }

    /// A question, and its answer. It stands until the next one.
    pub fn ask(k: *Client, method: []const u8, params: anytype, ms: i64) !Value {
        k.id += 1;
        _ = k.reply_ar.reset(.retain_capacity);
        k.reply = null;
        k.failed = null;
        k.said = "";
        k.want = k.id;
        defer k.want = -1;
        try k.put(if (@TypeOf(params) == @TypeOf(null)) .{ .jsonrpc = "2.0", .id = k.id, .method = method } else .{ .jsonrpc = "2.0", .id = k.id, .method = method, .params = params });
        const until = shell.ms(k.io) + ms;
        while (k.reply == null) {
            if (k.failed != null) return error.Refused;
            if (shell.ms(k.io) >= until) return error.NoAnswer;
            try k.listen(100);
        }
        return k.reply.?;
    }

    fn tell(k: *Client, method: []const u8, params: anytype) !void {
        try k.put(if (@TypeOf(params) == @TypeOf(null)) .{ .jsonrpc = "2.0", .method = method } else .{ .jsonrpc = "2.0", .method = method, .params = params });
        k.sent = shell.ms(k.io);
    }

    fn put(k: *Client, x: anytype) !void {
        var ar: std.heap.ArenaAllocator = .init(k.gpa);
        defer ar.deinit();
        const s = try wire.frame(ar.allocator(), try std.json.Stringify.valueAlloc(ar.allocator(), x, .{}));
        const until = shell.ms(k.io) + 30_000;
        var at: usize = 0;
        while (at < s.len) {
            const n = c.write(k.in, s[at..].ptr, s.len - at);
            if (n > 0) {
                at += @intCast(n);
                continue;
            }
            if (k.over.load(.acquire)) return error.Ended;
            if (shell.ms(k.io) >= until) return error.DoesNotRead;
            try k.hear(20); // (it may wait for us to read; what it says is looked at later)
        }
    }

    /// Takes what comes within `ms`, or less when the chat has something.
    pub fn listen(k: *Client, ms: c_int) !void {
        try k.hear(ms);
        while (try k.r.next()) |m| try k.handle(m);
    }

    fn hear(k: *Client, ms: c_int) !void {
        if (k.halt.load(.acquire)) return error.Halted;
        var p = [2]c.pollfd{ .{ .fd = k.out, .events = c.POLL.IN, .revents = 0 }, .{ .fd = k.wake[0], .events = c.POLL.IN, .revents = 0 } };
        if (c.poll(&p, 2, ms) <= 0) return;
        var b: [65536]u8 = undefined;
        if (p[1].revents != 0) {
            _ = c.read(k.wake[0], &b, 64);
            if (k.over.load(.acquire)) return error.Ended;
        }
        if (p[0].revents == 0) return;
        const n = c.read(k.out, &b, b.len);
        if (n > 0) try k.r.add(b[0..@intCast(n)]);
    }

    fn handle(k: *Client, m: []const u8) !void {
        if (deep.tooDeep(m)) return error.TooDeep;
        var ar: std.heap.ArenaAllocator = .init(k.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const v = js.view(a, m) catch |e| return if (e == error.OutOfMemory) e else error.NotJson;
        if (v != .object) return;
        const id = get(v, "id");
        const method = if (get(v, "method")) |x| (if (x == .string) x.string else return) else {
            if (id == null or id.? != .integer or id.?.integer != k.want) return;
            if (get(v, "error")) |e| {
                k.failed = if (get(e, "code")) |x| (if (x == .integer) x.integer else 0) else 0;
                k.said = if (get(e, "message")) |x| (if (x == .string) try oneLine(k.reply_ar.allocator(), x.string) else "") else "";
            } else k.reply = try js.parse(k.reply_ar.allocator(), try js.text(a, get(v, "result") orelse .null));
            return;
        };
        const p = get(v, "params") orelse .null;
        if (id) |i| return k.answer(a, i, method, p);
        k.heard = shell.ms(k.io);
        const is = std.mem.eql;
        if (is(u8, method, "textDocument/publishDiagnostics")) {
            const d = try k.doc(try k.pathOf(a, p) orelse return);
            try k.keep(d, &d.pushed, get(p, "diagnostics"));
            const ver = get(p, "version");
            d.got = if (ver != null and ver.? == .integer) ver.?.integer else d.v;
            k.dirty = true;
        } else if (is(u8, method, "textDocument/clangd.fileStatus")) {
            const d = k.docs.get(try k.pathOf(a, p) orelse return) orelse return;
            if (get(p, "state")) |s| if (s == .string) {
                d.busy = d.open and !is(u8, s.string, "idle");
            };
        } else if (is(u8, method, "experimental/serverStatus")) {
            if (get(p, "quiescent")) |q| if (q == .bool and q.bool) {
                k.ready = true;
            };
        } else if (is(u8, method, "$/progress")) {
            const token = try js.text(a, get(p, "token") orelse return);
            const kind = get(get(p, "value") orelse return, "kind") orelse return;
            // (clangd reads a whole project for minutes, and answers meanwhile)
            if (kind != .string or std.mem.indexOf(u8, token, "backgroundIndex") != null) return;
            const h = std.hash.Wyhash.hash(0, token);
            const at = std.mem.indexOfScalar(u64, k.work.items, h);
            if (is(u8, kind.string, "begin") and at == null and k.work.items.len < 64) try k.work.append(k.gpa, h);
            if (is(u8, kind.string, "end")) if (at) |i| {
                _ = k.work.swapRemove(i);
            };
        }
    }

    /// The file that a message is about: only one in the project.
    fn pathOf(k: *Client, a: Allocator, p: Value) !?[]const u8 {
        const u = get(p, "uri") orelse return null;
        const at = try wire.path(a, if (u == .string) u.string else return null) orelse return null;
        return if (shell.under(at, k.o.root) and std.mem.indexOf(u8, at, "/../") == null) at else null;
    }

    /// It asks us. Nothing of the user's is changed for it.
    fn answer(k: *Client, a: Allocator, id: Value, method: []const u8, p: Value) !void {
        const is = std.mem.eql;
        if (is(u8, method, "workspace/configuration")) {
            const n = if (get(p, "items")) |x| (if (x == .array) x.array.items.len else 0) else 0;
            const l = try a.alloc(?u8, @min(n, 100));
            @memset(l, null);
            return k.put(.{ .jsonrpc = "2.0", .id = id, .result = l });
        }
        if (is(u8, method, "workspace/applyEdit")) return k.put(.{ .jsonrpc = "2.0", .id = id, .result = .{ .applied = false, .failureReason = "Zinc changes files itself" } });
        if (is(u8, method, "workspace/workspaceFolders") or is(u8, method, "window/workDoneProgress/create") or is(u8, method, "client/registerCapability") or is(u8, method, "client/unregisterCapability") or is(u8, method, "window/showMessageRequest") or std.mem.endsWith(u8, method, "/refresh"))
            return k.put(.{ .jsonrpc = "2.0", .id = id, .result = @as(?u8, null) });
        return k.put(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = @as(i32, -32601), .message = "not here" } });
    }
};

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

pub fn get(v: Value, name: []const u8) ?Value {
    if (v != .object) return null;
    const x = v.object.get(name) orelse return null;
    return if (x == .null) null else x;
}

pub fn num(v: ?Value) u32 {
    const x = v orelse return 0;
    return if (x == .integer and x.integer >= 0 and x.integer < 1 << 31) @intCast(x.integer) else 0;
}

/// Its words up to the first empty line, in one, without what drives a terminal.
fn oneLine(a: Allocator, s: []const u8) ![]const u8 {
    const head = std.mem.trim(u8, s[0 .. std.mem.indexOf(u8, s, "\n\n") orelse s.len], " \n");
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, head, '\n');
    while (it.next()) |l| {
        const t = std.mem.trim(u8, l, " \t\r");
        if (t.len == 0 or std.mem.startsWith(u8, t, "`#[")) continue;
        if (out.items.len > 0) try out.appendSlice(a, ". ");
        try out.appendSlice(a, t);
        if (out.items.len > 400) break;
    }
    const cut = out.items[0..@min(out.items.len, 400)];
    return @import("../../app/terminal_chat/permissions/plainly.zig").of(a, if (std.unicode.utf8ValidateSlice(cut)) cut else cut[0 .. std.mem.lastIndexOfScalar(u8, cut, ' ') orelse 0]);
}

fn word(a: Allocator, s: []const u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{ "'", try std.mem.replaceOwned(u8, a, s, "'", "'\\''"), "'" });
}

test {
    _ = wire;
    _ = servers;
    _ = others;
    _ = asks;
    if (!win) _ = @import("lsp_test.zig");
}
