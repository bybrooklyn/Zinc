//! ZINC_DFLY_DUMP=DIR (zn gen, plain greedy decode, measurement only; default off): what the CPU
//! reference of the DFly2-QSA drafter needs (reports/dfly2/accept.py). Nothing here runs unless
//! the variable is set and the generation is not speculative.
//!   meta.json      shapes and counts
//!   tokens.u32     every token of the history: prompt, then each sampled token (n_tokens)
//!   streams.f32    [n_streams][hc*H] f32: the final HC streams of each fed position (after layer
//!                  39, before the output mixer), prompt and decode alike. n_streams = n_tokens - 1
//!                  when the last sampled token was not fed. The mixer (the lm_head input) and any
//!                  other collapse is applied in python from these.
//!   kv_L<li>.bf16  per QSA layer li in 23,27,31,35,39: K rows [kv_len][kv_heads*hd] then V rows
//!                  (u16 BF16 each; K normed and rotated, as attn.zig caches it), position order.
//! The drafter reads the target's top-2048 selected K/V of its anchor. While the context holds
//! at most idx_budget tokens the indexer selects everything (attn.zig coreBy), so the whole cache
//! once per layer is the smallest correct format: no per-position indices. Past idx_budget the
//! selection is not captured (meta "sel_complete": false) and accept.py must say so.
const std = @import("std");
const Config = @import("config.zig").Config;
const Rows = @import("../kv/pages.zig").Rows;

pub const layers = [_]usize{ 23, 27, 31, 35, 39 };

var dir_c: ?[*:0]const u8 = null;
var checked = false;

/// Test hook: forget the cached env probe.
pub fn resetForTest() void {
    checked = false;
}

pub fn enabled() bool {
    if (!checked) {
        checked = true;
        dir_c = std.c.getenv("ZINC_DFLY_DUMP");
    }
    return dir_c != null;
}

fn cpath(buf: []u8, dir: []const u8, name: []const u8) ![*:0]const u8 {
    const s = try std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}/{s}", .{ dir, name });
    buf[s.len] = 0;
    return @ptrCast(buf.ptr);
}

pub const Dump = struct {
    gpa: std.mem.Allocator,
    dir: []const u8,
    tokens: std.ArrayList(u32) = .empty,
    streams: std.ArrayList(f32) = .empty,
    row: usize, // hc * H floats a position
    n_rows: usize = 0,
    prompt_len: usize = 0,
    n_sampled: usize = 0,

    pub fn init(gpa: std.mem.Allocator, dir: []const u8, row: usize) Dump {
        return .{ .gpa = gpa, .dir = dir, .row = row };
    }

    pub fn deinit(d: *Dump) void {
        d.tokens.deinit(d.gpa);
        d.streams.deinit(d.gpa);
    }

    /// Prefill chunk: its tokens and their final streams ([n][row]).
    pub fn put(d: *Dump, tokens: []const u32, rows: []const f32) void {
        d.tokens.appendSlice(d.gpa, tokens) catch return;
        d.streams.appendSlice(d.gpa, rows[0 .. tokens.len * d.row]) catch return;
        d.n_rows += tokens.len;
    }

    /// Decode: the streams of the token just fed (its token came through `sampled`).
    pub fn fed(d: *Dump, streams: []const f32) void {
        d.streams.appendSlice(d.gpa, streams[0..d.row]) catch return;
        d.n_rows += 1;
    }

    pub fn sampled(d: *Dump, tok: u32) void {
        if (d.n_sampled == 0) d.prompt_len = d.tokens.items.len;
        d.n_sampled += 1;
        d.tokens.append(d.gpa, tok) catch return;
    }

    fn write(d: *Dump, name: []const u8, parts: []const []const u8) !void {
        var buf: [1100]u8 = undefined;
        const path = try cpath(&buf, d.dir, name);
        const f = std.c.fopen(path, "wb") orelse return error.CannotOpenDump;
        defer _ = std.c.fclose(f);
        for (parts) |p| if (p.len > 0 and std.c.fwrite(p.ptr, 1, p.len, f) != p.len) return error.ShortWrite;
    }

    /// Write every file. `kvRows(ctx, li)` gives the QSA layer li's BF16 K and V tables;
    /// null when the layer holds none in BF16.
    pub fn finish(d: *Dump, c: *const Config, kv_len: usize, ctx: anytype, comptime kvRows: fn (@TypeOf(ctx), usize) ?[2]*const Rows) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        std.Io.Dir.cwd().createDirPath(io, d.dir) catch {};
        try d.write("tokens.u32", &.{std.mem.sliceAsBytes(d.tokens.items)});
        try d.write("streams.f32", &.{std.mem.sliceAsBytes(d.streams.items[0 .. d.n_rows * d.row])});
        const kvd = c.num_kv_heads * c.head_dim;
        var lay: [64]u8 = undefined;
        var lw: std.Io.Writer = .fixed(&lay);
        var n_lay: usize = 0;
        for (layers) |li| {
            var name_buf: [32]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "kv_L{d}.bf16", .{li});
            const rows = kvRows(ctx, li) orelse continue; // no such layer, or not BF16
            lw.print("{s}{d}", .{ if (n_lay > 0) "," else "", li }) catch {};
            n_lay += 1;
            var path_buf: [1100]u8 = undefined;
            const path = try cpath(&path_buf, d.dir, name);
            const f = std.c.fopen(path, "wb") orelse return error.CannotOpenDump;
            defer _ = std.c.fclose(f);
            for (rows) |table| {
                var t: usize = 0;
                while (t < kv_len) : (t += 1) {
                    const r = table.row(t);
                    if (r.len != kvd * 2 or std.c.fwrite(r.ptr, 1, r.len, f) != r.len) return error.ShortWrite;
                }
            }
        }
        var js: [1024]u8 = undefined;
        const meta = try std.fmt.bufPrint(&js,
            \\{{"version":1,"hidden":{d},"hc":{d},"kv_heads":{d},"head_dim":{d},"layers":[{s}],"n_tokens":{d},"n_streams":{d},"prompt_len":{d},"kv_len":{d},"kv_codec":"bf16","idx_budget":{d},"idx_group":{d},"sel_complete":{s},"vocab":{d}}}
            \\
        , .{ c.hidden_size, c.hc_count, c.num_kv_heads, c.head_dim, lw.buffered(), d.tokens.items.len, d.n_rows, d.prompt_len, kv_len, c.idx_budget, c.idx_group, if (kv_len <= c.idx_budget) "true" else "false", c.vocab_size });
        try d.write("meta.json", &.{meta});
    }
};

test "dump accumulates tokens and streams" {
    const gpa = std.testing.allocator;
    var d = Dump.init(gpa, "/nonexistent-dfly-dump", 4);
    defer d.deinit();
    d.put(&.{ 1, 2 }, &.{ 0, 1, 2, 3, 4, 5, 6, 7 });
    d.sampled(9);
    d.fed(&.{ 8, 9, 10, 11 });
    try std.testing.expectEqual(@as(usize, 3), d.n_rows);
    try std.testing.expectEqual(@as(usize, 3), d.tokens.items.len);
    try std.testing.expectEqual(@as(usize, 12), d.streams.items.len);
    try std.testing.expectEqual(@as(f32, 11), d.streams.items[11]);
}

const TestKv = struct {
    k: Rows,
    v: Rows,
    fn rows(s: *TestKv, li: usize) ?[2]*const Rows {
        _ = li;
        return .{ &s.k, &s.v };
    }
};

test "finish: file sizes and meta for 3 positions" {
    const gpa = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var cfg: Config = undefined;
    cfg.hidden_size = 4;
    cfg.hc_count = 2;
    cfg.num_kv_heads = 2;
    cfg.head_dim = 4;
    cfg.idx_budget = 2048;
    cfg.idx_group = 4;
    cfg.vocab_size = 16;
    var kv: TestKv = .{ .k = .init(16), .v = .init(16) };
    defer kv.k.deinit(gpa);
    defer kv.v.deinit(gpa);
    for (0..3) |t| {
        @memset(try kv.k.put(gpa, t), 1);
        @memset(try kv.v.put(gpa, t), 2);
    }
    const dir = ".zig-cache/dfly_dump_test";
    var d = Dump.init(gpa, dir, 8);
    defer d.deinit();
    d.put(&.{ 5, 6 }, &(@as([16]f32, @splat(0.5))));
    d.sampled(7);
    d.fed(&(@as([8]f32, @splat(1.5))));
    try d.finish(&cfg, 3, &kv, TestKv.rows);
    const st = std.Io.Dir.cwd();
    const k = try st.statFile(io, dir ++ "/kv_L39.bf16", .{});
    try std.testing.expectEqual(@as(u64, 2 * 3 * 16), k.size); // K then V, 3 rows of 16 bytes
    const s = try st.statFile(io, dir ++ "/streams.f32", .{});
    try std.testing.expectEqual(@as(u64, 3 * 8 * 4), s.size);
    const t = try st.statFile(io, dir ++ "/tokens.u32", .{});
    try std.testing.expectEqual(@as(u64, 3 * 4), t.size);
    const meta = try st.readFileAlloc(io, dir ++ "/meta.json", gpa, .limited(4096));
    defer gpa.free(meta);
    try std.testing.expect(std.mem.indexOf(u8, meta, "\"n_tokens\":3,\"n_streams\":3,\"prompt_len\":2,\"kv_len\":3") != null);
}
