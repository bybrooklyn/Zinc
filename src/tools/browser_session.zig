//! One page in the browser of browser_start.zig: what it may load is judged here (browser_policy.zig),
//! what goes wrong on it is noted, and it is opened, looked at, clicked, typed into and pictured.
const std = @import("std");
const cdp = @import("browser_cdp.zig");
const boot = @import("browser_start.zig");
const policy = @import("browser_policy.zig");
const handles = @import("handles.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Obj = std.json.ObjectMap;

const helper = @embedFile("browser_page.js");
pub const view_w = 1024; // both multiples of 32: the model gets the picture pixel for pixel
pub const view_h = 704;
const load_ms = 15_000;
const call_ms = 10_000;
const settle_ms = 3000;
const quiet_ms = 150;
const max_notes = 40;

pub const Session = struct {
    gpa: Allocator,
    io: std.Io,
    proc: boot.Running,
    conn: cdp.Conn = undefined,
    rules: policy.Rules,
    notes: std.ArrayList([]const u8) = .empty, // errors since they were last taken
    pending: std.StringHashMapUnmanaged([]const u8) = .empty, // request id -> address
    page: []const u8 = "", // its target, which is its top frame too
    ctx: ?i64 = null, // the helper's world in the document
    loaded: bool = false,
    loading: bool = false,
    documents: u64 = 0, // how many the top frame has had
    stirred: i64 = 0, // when the network last did something
    up: bool = false,

    /// `rules.root` and strings stay the caller's.
    pub fn start(gpa: Allocator, io: std.Io, exe: []const u8, near: []const u8, rules: policy.Rules, stop: ?*const fn (*anyopaque) bool, stop_ctx: *anyopaque) !*Session {
        const s = try gpa.create(Session);
        s.* = .{ .gpa = gpa, .io = io, .proc = boot.start(gpa, io, exe, near, rules.ports) catch |e| {
            gpa.destroy(s);
            return e;
        }, .rules = rules };
        s.conn = .{ .gpa = gpa, .io = io, .r = s.proc.r, .w = s.proc.w, .ctx = s, .event = handle, .stop = stop, .stop_ctx = stop_ctx };
        errdefer s.close();
        var ar: std.heap.ArenaAllocator = .init(gpa);
        defer ar.deinit();
        const a = ar.allocator();
        // for every page there is, before one is asked for anything
        _ = try s.conn.call(a, "Fetch.enable", "{\"patterns\":[{\"urlPattern\":\"*\"}]}", false, load_ms);
        _ = try s.conn.call(a, "Browser.setDownloadBehavior", "{\"behavior\":\"deny\",\"eventsEnabled\":true}", false, call_ms);
        _ = try s.conn.call(a, "Browser.grantPermissions", "{\"permissions\":[]}", false, call_ms); // all else is refused
        const t = try s.conn.call(a, "Target.createTarget", "{\"url\":\"about:blank\"}", false, call_ms);
        s.page = try gpa.dupe(u8, text(t, "targetId") orelse return error.BrowserGone);
        const at = try s.conn.call(a, "Target.attachToTarget", try std.fmt.allocPrint(a, "{{\"targetId\":{s},\"flatten\":true}}", .{try cdp.str(a, s.page)}), false, call_ms);
        s.conn.session = try gpa.dupe(u8, text(at, "sessionId") orelse return error.BrowserGone);
        for ([_][]const u8{ "Page.enable", "Runtime.enable", "Network.enable", "Log.enable" }) |m| _ = try s.conn.call(a, m, "{}", true, call_ms);
        _ = try s.conn.call(a, "Network.setCacheDisabled", "{\"cacheDisabled\":true}", true, call_ms);
        _ = try s.conn.call(a, "Emulation.setDeviceMetricsOverride", std.fmt.comptimePrint("{{\"width\":{d},\"height\":{d},\"deviceScaleFactor\":1,\"mobile\":false}}", .{ view_w, view_h }), true, call_ms);
        s.up = true; // windows from here on are the page's doing
        _ = try s.conn.call(a, "Target.setDiscoverTargets", "{\"discover\":true}", false, call_ms);
        return s;
    }

    pub fn close(s: *Session) void {
        const gpa = s.gpa;
        s.proc.end(gpa, s.io);
        for (s.notes.items) |n| gpa.free(n);
        s.notes.deinit(gpa);
        s.forgetRequests();
        s.pending.deinit(gpa);
        gpa.free(s.page);
        gpa.free(s.conn.session);
        s.conn.deinit();
        gpa.destroy(s);
    }

    fn forgetRequests(s: *Session) void {
        var it = s.pending.iterator();
        while (it.next()) |e| {
            s.gpa.free(e.key_ptr.*);
            s.gpa.free(e.value_ptr.*);
        }
        s.pending.clearRetainingCapacity();
    }

    fn note(s: *Session, comptime fmt: []const u8, args: anytype) void {
        const whole = std.fmt.allocPrint(s.gpa, fmt, args) catch return;
        defer s.gpa.free(whole);
        const line = handles.cut(whole, 200);
        for (s.notes.items) |n| if (std.mem.eql(u8, n, line)) return;
        if (s.notes.items.len >= max_notes) return;
        const own = s.gpa.dupe(u8, line) catch return;
        for (own) |*ch| if (ch.* < 0x20) {
            ch.* = ' ';
        };
        s.notes.append(s.gpa, own) catch s.gpa.free(own);
    }

    /// The errors since the last time, in `a`.
    pub fn take(s: *Session, a: Allocator) ![]const []const u8 {
        const out = try a.alloc([]const u8, s.notes.items.len);
        for (out, s.notes.items) |*o, n| o.* = try a.dupe(u8, n);
        for (s.notes.items) |n| s.gpa.free(n);
        s.notes.clearRetainingCapacity();
        return out;
    }

    /// The first request that still waits for its answer.
    pub fn waiting(s: *const Session) ?[]const u8 {
        var it = s.pending.valueIterator();
        return if (it.next()) |v| v.* else null;
    }

    fn drop(s: *Session, id: []const u8) ?[]const u8 {
        const kv = s.pending.fetchRemove(id) orelse return null;
        s.gpa.free(kv.key);
        return kv.value;
    }

    /// What an event of the browser's means (also for a test's).
    pub fn handle(ctx: *anyopaque, method: []const u8, p: Obj) void {
        const s: *Session = @ptrCast(@alignCast(ctx));
        s.on(method, p) catch {};
    }

    fn on(s: *Session, method: []const u8, p: Obj) !void {
        const eql = std.mem.eql;
        var ar: std.heap.ArenaAllocator = .init(s.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        if (eql(u8, method, "Fetch.requestPaused")) {
            const url = if (obj(p, "request")) |r| text(r, "url") orelse "" else "";
            const id = try cdp.str(a, text(p, "requestId") orelse return);
            const why = policy.refused(a, s.io, s.rules, url) catch "it could not be judged";
            if (why) |w| {
                s.note("blocked: {s} ({s})", .{ handles.cut(url, 120), w });
                _ = try s.conn.post("Fetch.failRequest", try std.fmt.allocPrint(a, "{{\"requestId\":{s},\"errorReason\":\"BlockedByClient\"}}", .{id}), false);
            } else _ = try s.conn.post("Fetch.continueRequest", try std.fmt.allocPrint(a, "{{\"requestId\":{s}}}", .{id}), false);
        } else if (eql(u8, method, "Network.requestWillBeSent")) {
            const id = text(p, "requestId") orelse return;
            const url = if (obj(p, "request")) |r| text(r, "url") orelse "" else "";
            if (std.mem.startsWith(u8, url, "data:")) return;
            s.stirred = s.conn.now();
            if (s.drop(id)) |old| s.gpa.free(old);
            if (s.pending.count() >= 500) return;
            try s.pending.put(s.gpa, try s.gpa.dupe(u8, id), try s.gpa.dupe(u8, handles.cut(url, 150)));
        } else if (eql(u8, method, "Network.loadingFinished") or eql(u8, method, "Network.loadingFailed")) {
            s.stirred = s.conn.now();
            const url = s.drop(text(p, "requestId") orelse return) orelse return;
            defer s.gpa.free(url);
            const why = text(p, "errorText") orelse return;
            if (yes(p, "canceled") or std.mem.startsWith(u8, why, "net::ERR_BLOCKED_BY_CLIENT") or std.mem.endsWith(u8, url, "/favicon.ico")) return;
            s.note("request failed: {s} ({s})", .{ url, why });
        } else if (eql(u8, method, "Network.responseReceived")) {
            const r = obj(p, "response") orelse return;
            const status = number(r, "status") orelse return;
            const url = text(r, "url") orelse "";
            // an event stream never ends: its answer is the end of the wait
            if (std.mem.startsWith(u8, text(r, "mimeType") orelse "", "text/event-stream")) if (s.drop(text(p, "requestId") orelse "")) |u| s.gpa.free(u);
            if (status >= 400 and !std.mem.endsWith(u8, url, "/favicon.ico")) s.note("request failed: {d} {s}", .{ status, handles.cut(url, 150) });
        } else if (eql(u8, method, "Network.webSocketCreated")) {
            const url = text(p, "url") orelse return;
            if (try policy.refused(a, s.io, s.rules, url)) |w| s.note("blocked: {s} ({s})", .{ handles.cut(url, 120), w });
        } else if (eql(u8, method, "Runtime.consoleAPICalled")) {
            const kind = text(p, "type") orelse "";
            if (!eql(u8, kind, "error") and !eql(u8, kind, "assert")) return;
            var line: std.ArrayList(u8) = .empty;
            if (p.get("args")) |x| if (x == .array) for (x.array.items) |v| if (v == .object) {
                const said = text(v.object, "description") orelse if (v.object.get("value")) |y| (if (y == .string) y.string else try std.json.Stringify.valueAlloc(a, y, .{})) else text(v.object, "type") orelse "";
                try line.print(a, " {s}", .{handles.cut(said, 200)});
            };
            s.note("console error:{s}", .{line.items});
        } else if (eql(u8, method, "Runtime.exceptionThrown")) {
            const d = obj(p, "exceptionDetails") orelse return;
            const what = if (obj(d, "exception")) |x| text(x, "description") orelse text(x, "value") orelse "" else text(d, "text") orelse "";
            const url = text(d, "url") orelse "";
            const in = url[if (std.mem.lastIndexOfScalar(u8, url, '/')) |i| i + 1 else 0..];
            s.note("uncaught: {s} ({s} line {d})", .{ what[0 .. std.mem.indexOfScalar(u8, what, '\n') orelse what.len], if (in.len > 0) in else "page", (number(d, "lineNumber") orelse 0) + 1 });
        } else if (eql(u8, method, "Log.entryAdded")) {
            const e = obj(p, "entry") orelse return;
            const said = text(e, "text") orelse "";
            // (failed requests come by the network's events; a page from a file that asks another origin only here)
            if (eql(u8, text(e, "level") orelse "", "error") and (!eql(u8, text(e, "source") orelse "", "network"))) s.note("console error: {s}", .{said});
        } else if (eql(u8, method, "Page.javascriptDialogOpening")) {
            const kind = text(p, "type") orelse "";
            const accept = eql(u8, kind, "alert") or eql(u8, kind, "beforeunload");
            _ = try s.conn.post("Page.handleJavaScriptDialog", if (accept) "{\"accept\":true}" else "{\"accept\":false}", true);
            if (!eql(u8, kind, "beforeunload")) s.note("the page asked with {s}(\"{s}\"){s}", .{ kind, handles.cut(text(p, "message") orelse "", 120), if (accept) "" else ": answered Cancel" });
        } else if (eql(u8, method, "Page.frameNavigated")) {
            const f = obj(p, "frame") orelse return;
            if (f.get("parentId") != null) return;
            s.ctx = null;
            s.documents += 1;
            s.loaded = false;
            s.loading = true;
        } else if (eql(u8, method, "Page.loadEventFired")) {
            s.loaded = true;
            s.loading = false;
        } else if (eql(u8, method, "Runtime.executionContextsCleared")) {
            s.ctx = null;
        } else if (eql(u8, method, "Target.targetCreated")) {
            const t = obj(p, "targetInfo") orelse return;
            const id = text(t, "targetId") orelse return;
            if (!s.up or !eql(u8, text(t, "type") orelse "", "page") or eql(u8, id, s.page)) return;
            const url = text(t, "url") orelse "";
            if (!std.mem.startsWith(u8, url, "chrome:")) s.note("a new window was not opened{s}{s}", .{ if (url.len > 0) ": " else "", handles.cut(url, 150) });
            if (!std.mem.startsWith(u8, url, "chrome:")) _ = try s.conn.post("Target.closeTarget", try std.fmt.allocPrint(a, "{{\"targetId\":{s}}}", .{try cdp.str(a, id)}), false);
        } else if (eql(u8, method, "Browser.downloadWillBegin")) {
            s.note("download refused: {s}", .{handles.cut(text(p, "url") orelse "", 150)});
        }
    }

    /// Null: it is there. Else what the browser says (no server, blocked).
    pub fn open(s: *Session, a: Allocator, url: []const u8) !?[]const u8 {
        // the same address with another #part would load nothing, and a changed file has to show
        if (std.mem.indexOfScalar(u8, url, '#') != null) {
            s.loaded = false;
            _ = try s.conn.call(a, "Page.navigate", "{\"url\":\"about:blank\"}", true, load_ms);
            const blank = s.conn.now() + load_ms;
            while (!s.loaded and s.conn.now() < blank) try s.conn.pump(30);
        }
        s.forgetRequests();
        s.ctx = null;
        s.loaded = false;
        const r = try s.conn.call(a, "Page.navigate", try std.fmt.allocPrint(a, "{{\"url\":{s}}}", .{try cdp.str(a, url)}), true, load_ms);
        if (text(r, "errorText")) |e| if (e.len > 0) {
            try s.conn.pump(100);
            return try a.dupe(u8, e);
        };
        const until = s.conn.now() + load_ms;
        while (!s.loaded and s.conn.now() < until) try s.conn.pump(30);
        try s.settle();
        return null;
    }

    /// Waits, for 3 s at most, until what was started has its answer and the network rests.
    pub fn settle(s: *Session) !void {
        const began = s.conn.now();
        while (true) {
            try s.conn.pump(30);
            const now = s.conn.now();
            if (now - began >= settle_ms) {
                const until = began + load_ms;
                while (s.loading and s.conn.now() < until) try s.conn.pump(30);
                return;
            }
            if (now - began >= quiet_ms and s.pending.count() == 0 and !s.loading and now - s.stirred >= quiet_ms) return;
        }
    }

    /// An expression about the helper `z`; its value.
    pub fn eval(s: *Session, a: Allocator, expr: []const u8, timeout_ms: i64) !Value {
        var again = false;
        while (true) : (again = true) {
            const got = s.evalOnce(a, expr, timeout_ms) catch |e| if (e == error.BrowserSaidNo and !again) {
                s.ctx = null; // the document went away meanwhile
                try s.conn.pump(200);
                continue;
            } else return e;
            return got;
        }
    }

    fn evalOnce(s: *Session, a: Allocator, expr: []const u8, timeout_ms: i64) !Value {
        if (s.ctx == null) {
            const w = try s.conn.call(a, "Page.createIsolatedWorld", try std.fmt.allocPrint(a, "{{\"frameId\":{s},\"worldName\":\"zinc\"}}", .{try cdp.str(a, s.page)}), true, call_ms);
            s.ctx = number(w, "executionContextId") orelse return error.BrowserSaidNo;
            _ = try s.run(a, helper, call_ms);
        }
        return s.run(a, expr, timeout_ms);
    }

    fn run(s: *Session, a: Allocator, expr: []const u8, timeout_ms: i64) !Value {
        const r = try s.conn.call(a, "Runtime.evaluate", try std.fmt.allocPrint(a, "{{\"expression\":{s},\"contextId\":{d},\"returnByValue\":true,\"awaitPromise\":true}}", .{ try cdp.str(a, expr), s.ctx.? }), true, timeout_ms);
        if (obj(r, "exceptionDetails") != null) return error.BrowserSaidNo;
        return if (obj(r, "result")) |x| x.get("value") orelse .null else .null;
    }

    fn input(s: *Session, a: Allocator, method: []const u8, params: []const u8) !void {
        _ = try s.conn.call(a, method, params, true, call_ms);
    }

    /// A real click at a place in the window.
    pub fn click(s: *Session, a: Allocator, x: f64, y: f64) !void {
        for ([_][]const u8{ "mouseMoved", "mousePressed", "mouseReleased" }) |t| {
            try s.input(a, "Input.dispatchMouseEvent", try std.fmt.allocPrint(a, "{{\"type\":\"{s}\",\"x\":{d},\"y\":{d},\"button\":\"{s}\",\"clickCount\":1}}", .{ t, x, y, if (t[5] == 'M') "none" else "left" }));
        }
    }

    pub fn insert(s: *Session, a: Allocator, words: []const u8) !void {
        if (words.len == 0) return s.press(a, key("Delete").?);
        try s.input(a, "Input.insertText", try std.fmt.allocPrint(a, "{{\"text\":{s}}}", .{try cdp.str(a, words)}));
    }

    pub fn press(s: *Session, a: Allocator, k: Key) !void {
        const name = try cdp.str(a, k.key);
        const code = try cdp.str(a, k.code);
        try s.input(a, "Input.dispatchKeyEvent", try std.fmt.allocPrint(a, "{{\"type\":\"{s}\",\"key\":{s},\"code\":{s},\"windowsVirtualKeyCode\":{d},\"text\":{s}}}", .{ if (k.text.len > 0) "keyDown" else "rawKeyDown", name, code, k.vk, try cdp.str(a, k.text) }));
        try s.input(a, "Input.dispatchKeyEvent", try std.fmt.allocPrint(a, "{{\"type\":\"keyUp\",\"key\":{s},\"code\":{s},\"windowsVirtualKeyCode\":{d}}}", .{ name, code, k.vk }));
    }

    pub const Clip = struct { x: f64, y: f64, w: f64, h: f64, scale: f64 = 1 };

    /// A PNG of the window, or of `clip` of the whole page.
    pub fn shot(s: *Session, a: Allocator, clip: ?Clip) ![]const u8 {
        const p = if (clip) |c| try std.fmt.allocPrint(a, "{{\"format\":\"png\",\"captureBeyondViewport\":true,\"clip\":{{\"x\":{d},\"y\":{d},\"width\":{d},\"height\":{d},\"scale\":{d}}}}}", .{ c.x, c.y, c.w, c.h, c.scale }) else "{\"format\":\"png\"}";
        const r = try s.conn.call(a, "Page.captureScreenshot", p, true, load_ms);
        const b64 = text(r, "data") orelse return error.BrowserSaidNo;
        const dec = std.base64.standard.Decoder;
        const out = try a.alloc(u8, try dec.calcSizeForSlice(b64));
        try dec.decode(out, b64);
        return out;
    }
};

pub const Key = struct { key: []const u8, code: []const u8, vk: u32, text: []const u8 = "" };

/// A key by its name, or one character.
pub fn key(name: []const u8) ?Key {
    const named = [_]Key{
        .{ .key = "Enter", .code = "Enter", .vk = 13, .text = "\r" }, .{ .key = "Tab", .code = "Tab", .vk = 9 },
        .{ .key = "Escape", .code = "Escape", .vk = 27 },             .{ .key = "Backspace", .code = "Backspace", .vk = 8 },
        .{ .key = "Delete", .code = "Delete", .vk = 46 },             .{ .key = "ArrowLeft", .code = "ArrowLeft", .vk = 37 },
        .{ .key = "ArrowUp", .code = "ArrowUp", .vk = 38 },           .{ .key = "ArrowRight", .code = "ArrowRight", .vk = 39 },
        .{ .key = "ArrowDown", .code = "ArrowDown", .vk = 40 },       .{ .key = "PageUp", .code = "PageUp", .vk = 33 },
        .{ .key = "PageDown", .code = "PageDown", .vk = 34 },         .{ .key = "End", .code = "End", .vk = 35 },
        .{ .key = "Home", .code = "Home", .vk = 36 },                 .{ .key = " ", .code = "Space", .vk = 32, .text = " " },
    };
    if (std.ascii.eqlIgnoreCase(name, "space")) return named[named.len - 1];
    if (std.ascii.eqlIgnoreCase(name, "esc")) return named[2];
    for (named) |k| if (std.ascii.eqlIgnoreCase(name, k.key)) return k;
    if (name.len != 1 or name[0] < 0x21 or name[0] > 0x7e) return null;
    const c = name[0];
    const code: []const u8 = if (std.ascii.isAlphabetic(c)) letters[std.ascii.toUpper(c) - 'A'] else if (std.ascii.isDigit(c)) digits[c - '0'] else "";
    return .{ .key = name, .code = code, .vk = if (code.len > 0) std.ascii.toUpper(c) else 0, .text = name };
}

const letters = blk: {
    var out: [26][]const u8 = undefined;
    for (&out, 0..) |*o, i| o.* = "Key" ++ &[_]u8{'A' + i};
    break :blk out;
};
const digits = blk: {
    var out: [10][]const u8 = undefined;
    for (&out, 0..) |*o, i| o.* = "Digit" ++ &[_]u8{'0' + i};
    break :blk out;
};

pub fn text(o: Obj, k: []const u8) ?[]const u8 {
    const v = o.get(k) orelse return null;
    return if (v == .string) v.string else null;
}
pub fn obj(o: Obj, k: []const u8) ?Obj {
    const v = o.get(k) orelse return null;
    return if (v == .object) v.object else null;
}
pub fn number(o: Obj, k: []const u8) ?i64 {
    const v = o.get(k) orelse return null;
    return switch (v) {
        .integer => |n| n,
        .float => |f| if (std.math.isFinite(f) and @abs(f) < 1e15) @intFromFloat(f) else null,
        else => null,
    };
}
pub fn float(o: Obj, k: []const u8) ?f64 {
    const v = o.get(k) orelse return null;
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    };
}
pub fn yes(o: Obj, k: []const u8) bool {
    const v = o.get(k) orelse return false;
    return v == .bool and v.bool;
}

test "browser: keys by name" {
    try std.testing.expectEqualStrings("Enter", key("enter").?.key);
    try std.testing.expectEqualStrings("KeyA", key("a").?.code);
    try std.testing.expectEqualStrings("Digit7", key("7").?.code);
    try std.testing.expectEqual(32, key("Space").?.vk);
    try std.testing.expectEqual(null, key("F13"));
}
