//! The C ABI (include/zinc.h): the exports, what they check at the border, and the one
//! engine a process may hold.
/// Read by testkit.zig: a library build exports no test hooks.
pub const zinc_library = true;

const std = @import("std");
const zinc = @import("zinc");
const types = @import("types.zig");
const log = @import("log.zig");
const err = @import("err.zig");
const run = @import("run.zig");
const engine_mod = @import("engine.zig");
const Engine = engine_mod.Engine;
const gpa = engine_mod.gpa;
const Status = types.Status;

/// std.debug.print goes to the caller's log, not to stderr.
pub const std_options_debug_io = log.debug_io;
pub const panic = std.debug.FullPanic(panicked);

fn panicked(msg: []const u8, _: ?usize) noreturn {
    log.write("zinc: panic: ");
    log.write(msg);
    log.write("\n");
    std.process.abort();
}

const Handle = *opaque {};
/// More calls than this at once are refused (request_cancel.zig's registry).
const max_calls = zinc.request_cancel.max_slots;

var mu: std.atomic.Mutex = .unlocked;
var state: enum { closed, opening, open, closing } = .closed;
var generation: usize = 0; // the open engine's handle: never an address, so a stale one is refused
var calls: usize = 0;
var ids: [max_calls]u64 = @splat(0); // the running chats and completions (0: free)
var next_id: u64 = 1;
threadlocal var inside: u32 = 0; // this thread is in a chat or completion (its callbacks)

fn lock() void {
    while (!mu.tryLock()) std.Thread.yield() catch {};
}

fn handle() Handle {
    return @ptrFromInt(generation * 16);
}

fn nap() void {
    std.Io.sleep(std.Io.Threaded.global_single_threaded.io(), .fromMilliseconds(2), .awake) catch {};
}

/// The engine behind `h`, held open until leave().
fn enter(h: ?Handle) ?*Engine {
    lock();
    defer mu.unlock();
    if (state != .open or h == null or h.? != handle()) return null;
    calls += 1;
    return engine_mod.current;
}

fn leave() void {
    lock();
    calls -= 1;
    mu.unlock();
}

fn notOpen() Status {
    return err.set(.argument, "not an open engine (NULL, closed or never opened)", .{});
}

fn cancelName(buf: []u8, id: u64) []const u8 {
    return std.fmt.bufPrint(buf, "capi-{d}", .{id}) catch unreachable;
}

/// Under `mu`.
fn cancelAll() void {
    var buf: [32]u8 = undefined;
    for (ids) |id| if (id != 0) {
        _ = zinc.request_cancel.cancel(.{}, cancelName(&buf, id));
    };
}

export fn zinc_abi_version() callconv(.c) u32 {
    return 0;
}

export fn zinc_version() callconv(.c) [*:0]const u8 {
    return zinc.build_info.version ++ "";
}

export fn zinc_last_error(_: ?Handle) callconv(.c) [*:0]const u8 {
    return err.get();
}

/// Write `value`'s first `size` bytes, and its size field as `size`.
fn init(comptime T: type, out: ?*T, size: usize) Status {
    err.clear();
    const p = out orelse return err.set(.argument, "the pointer is NULL", .{});
    if (size < @sizeOf(usize) or size > 4096) return err.set(.argument, "size is not the struct's size", .{});
    var v: T = .{ .size = size };
    const bytes: [*]u8 = @ptrCast(p);
    @memset(bytes[0..size], 0);
    @memcpy(bytes[0..@min(size, @sizeOf(T))], std.mem.asBytes(&v)[0..@min(size, @sizeOf(T))]);
    return .ok;
}

/// The caller's struct over the defaults: a shorter (older) one leaves the newer fields.
fn read(comptime T: type, in: ?*const T) ?T {
    var v: T = .{ .size = @sizeOf(T) };
    const p = in orelse return v;
    const size = p.size;
    if (size < @sizeOf(usize) or size > 4096) return null;
    const bytes: [*]const u8 = @ptrCast(p);
    const n = @min(size, @sizeOf(T));
    @memcpy(std.mem.asBytes(&v)[0..n], bytes[0..n]);
    return v;
}

export fn zinc_options_init(options: ?*types.Options, size: usize) callconv(.c) Status {
    return init(types.Options, options, size);
}

export fn zinc_params_init(params: ?*types.Params, size: usize) callconv(.c) Status {
    return init(types.Params, params, size);
}

export fn zinc_open(options: ?*const types.Options, out: ?*?Handle) callconv(.c) Status {
    err.clear();
    const slot = out orelse return err.set(.argument, "the engine pointer is NULL", .{});
    slot.* = null;
    const o = read(types.Options, options) orelse return err.set(.argument, "options->size is not the struct's size (zinc_options_init sets it)", .{});
    {
        lock();
        defer mu.unlock();
        if (state != .closed) return err.set(.state, "an engine is already open in this process (one at a time: close it first)", .{});
        state = .opening;
    }
    zinc.host.embedded = true;
    zinc.host.sink = log.write;
    log.install();
    log.set(o.log, o.log_user);
    const status = engine_mod.open(&o);
    lock();
    defer mu.unlock();
    if (status != .ok) {
        log.set(null, null);
        state = .closed;
        return status;
    }
    generation += 1;
    state = .open;
    slot.* = handle();
    return .ok;
}

export fn zinc_close(h: ?Handle) callconv(.c) Status {
    err.clear();
    if (h == null) return .ok;
    if (inside > 0) return err.set(.state, "zinc_close cannot be called from a callback", .{});
    {
        lock();
        defer mu.unlock();
        if (state != .open or h.? != handle()) return notOpen();
        state = .closing;
        cancelAll();
    }
    while (true) {
        lock();
        const n = calls;
        if (n > 0) cancelAll();
        mu.unlock();
        if (n == 0) break;
        nap();
    }
    engine_mod.current.?.destroy();
    engine_mod.current = null;
    log.set(null, null);
    lock();
    state = .closed;
    mu.unlock();
    return .ok;
}

export fn zinc_cancel(h: ?Handle) callconv(.c) Status {
    err.clear();
    _ = enter(h) orelse return notOpen();
    defer leave();
    lock();
    cancelAll();
    mu.unlock();
    return .ok;
}

const Kind = enum { chat, complete };

fn generate(kind: Kind, h: ?Handle, input: []const u8, params: ?*const types.Params, on_event: types.EventFn, user: ?*anyopaque, result: ?*types.Result) Status {
    if (inside > 0) return err.set(.state, "a callback cannot start another reply", .{});
    const p = read(types.Params, params) orelse return err.set(.argument, "params->size is not the struct's size (zinc_params_init sets it)", .{});
    if (result) |r| if (r.size < @sizeOf(usize) or r.size > 4096) return err.set(.argument, "result->size must be set to sizeof(zinc_result)", .{});
    const e = enter(h) orelse return notOpen();
    defer leave();
    var id: u64 = 0;
    lock();
    const at: ?usize = std.mem.indexOfScalar(u64, &ids, 0);
    if (at) |i| {
        id = next_id;
        next_id += 1;
        ids[i] = id;
    }
    mu.unlock();
    if (at == null) return err.set(.busy, "too many calls at once", .{});
    defer {
        lock();
        ids[at.?] = 0;
        mu.unlock();
    }
    var buf: [32]u8 = undefined;
    const guard = zinc.request_cancel.begin(.{}, cancelName(&buf, id)) catch return err.set(.busy, "too many calls at once", .{});
    defer guard.end();
    inside += 1;
    defer inside -= 1;
    var call: run.Call = .{ .on_event = on_event, .user = user };
    const status = switch (kind) {
        .chat => run.chat(e, input, p, &call),
        .complete => run.complete(e, input, p, &call),
    };
    if (result) |r| {
        const size = r.size;
        call.result.size = size;
        const n = @min(size, @sizeOf(types.Result));
        const bytes: [*]u8 = @ptrCast(r);
        @memcpy(bytes[0..n], std.mem.asBytes(&call.result)[0..n]);
    }
    return status;
}

export fn zinc_chat(h: ?Handle, messages_json: ?[*:0]const u8, params: ?*const types.Params, on_event: types.EventFn, user: ?*anyopaque, result: ?*types.Result) callconv(.c) Status {
    err.clear();
    const json = messages_json orelse return err.set(.argument, "messages_json is NULL", .{});
    return generate(.chat, h, std.mem.span(json), params, on_event, user, result);
}

export fn zinc_complete(h: ?Handle, prompt: ?[*]const u8, prompt_len: usize, params: ?*const types.Params, on_event: types.EventFn, user: ?*anyopaque, result: ?*types.Result) callconv(.c) Status {
    err.clear();
    const p = prompt orelse return err.set(.argument, "prompt is NULL", .{});
    if (prompt_len == 0 or prompt_len > 64 << 20) return err.set(.argument, "prompt_len is 0 or over 64 MiB", .{});
    return generate(.complete, h, p[0..prompt_len], params, on_event, user, result);
}

export fn zinc_tokenize(h: ?Handle, text: ?[*]const u8, text_len: usize, tokens: ?[*]u32, capacity: usize, count: ?*usize) callconv(.c) Status {
    err.clear();
    const t = text orelse return err.set(.argument, "text is NULL", .{});
    const n_out = count orelse return err.set(.argument, "count is NULL", .{});
    n_out.* = 0;
    if (text_len > 64 << 20) return err.set(.argument, "text_len is over 64 MiB", .{});
    if (tokens == null and capacity != 0) return err.set(.argument, "tokens is NULL but capacity is not 0", .{});
    if (!std.unicode.utf8ValidateSlice(t[0..text_len])) return err.set(.argument, "the text is not valid UTF-8", .{});
    const e = enter(h) orelse return notOpen();
    defer leave();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const found = e.tok.encode(arena.allocator(), t[0..text_len]) catch return err.set(.memory, "not enough memory", .{});
    n_out.* = found.len;
    if (found.len > capacity) return err.set(.buffer, "{d} tokens do not fit", .{found.len});
    if (tokens) |out| @memcpy(out[0..found.len], found);
    return .ok;
}

/// `s` and a NUL into the caller's buffer, or the size it needs.
fn give(s: []const u8, buffer: ?[*]u8, capacity: usize, length: *usize) Status {
    length.* = s.len;
    if (s.len >= capacity) return err.set(.buffer, "{d} bytes and a NUL do not fit", .{s.len});
    const out = buffer orelse return err.set(.argument, "buffer is NULL but capacity is not 0", .{});
    @memcpy(out[0..s.len], s);
    out[s.len] = 0;
    return .ok;
}

export fn zinc_detokenize(h: ?Handle, tokens: ?[*]const u32, count: usize, buffer: ?[*]u8, capacity: usize, length: ?*usize) callconv(.c) Status {
    err.clear();
    const len = length orelse return err.set(.argument, "length is NULL", .{});
    len.* = 0;
    if (tokens == null and count != 0) return err.set(.argument, "tokens is NULL", .{});
    if (count > 1 << 24) return err.set(.argument, "count is too large", .{});
    const e = enter(h) orelse return notOpen();
    defer leave();
    const list: []const u32 = if (tokens) |t| t[0..count] else &.{};
    for (list) |id| if (id >= e.tok.id_to_bytes.len) return err.set(.argument, "{d} is not a token of this model", .{id});
    const s = e.tok.decode(gpa, list) catch return err.set(.memory, "not enough memory", .{});
    defer gpa.free(s);
    return give(s, buffer, capacity, len);
}

export fn zinc_trim(h: ?Handle) callconv(.c) Status {
    err.clear();
    if (inside > 0) return err.set(.state, "zinc_trim cannot be called from a callback", .{});
    const e = enter(h) orelse return notOpen();
    defer leave();
    lock();
    const busy = for (ids) |id| {
        if (id != 0) break true;
    } else false;
    mu.unlock();
    if (busy) return err.set(.busy, "replies are running: trim when idle", .{});
    e.trim();
    return .ok;
}

export fn zinc_stats_json(h: ?Handle, buffer: ?[*]u8, capacity: usize, length: ?*usize) callconv(.c) Status {
    err.clear();
    const len = length orelse return err.set(.argument, "length is NULL", .{});
    len.* = 0;
    const e = enter(h) orelse return notOpen();
    defer leave();
    const s = zinc.http.statsJson(gpa, e.cfg) catch return err.set(.memory, "not enough memory", .{});
    defer gpa.free(s);
    return give(s, buffer, capacity, len);
}
