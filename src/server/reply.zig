//! One chat reply, whoever it is for: the request's settings on its session (Setup), and its
//! tokens turned into thinking, text and tool calls (Decode). Used by the /v1 stream
//! (http.zig) and the C ABI (capi/).
const std = @import("std");
const engine = @import("../engine/models/qwen4/model.zig");
const http = @import("api/http.zig");
const stops = @import("../engine/text_generation/choosing_words/stops.zig");
const turn_mode = @import("api/agent/turn_mode.zig");
const think_req = @import("api/formats/think_req.zig");
const chat = @import("../engine/tokenizer/chat.zig");
const bpe = @import("../engine/tokenizer/bpe.zig");
const grammar_req = @import("../engine/text_generation/answer_format/grammar_req.zig");
const stream_decoder = @import("../engine/tokenizer/stream_decoder.zig");
const repeat_guard = @import("../engine/text_generation/choosing_words/repeat_guard.zig");

pub const Setup = struct {
    lm: *engine.Session = undefined,
    alloc: std.mem.Allocator = undefined,
    active: ?*grammar_req.Active = null,
    think: ?@import("../engine/text_generation/thinking/think_budget.zig").Budget = null,

    /// Seed, stop strings, grammar, thinking budget and guards. `arena` outlives the reply.
    pub fn begin(s: *Setup, alloc: std.mem.Allocator, arena: std.mem.Allocator, cfg: http.ServerConfig, lm: *engine.Session, tok: *const bpe.Tokenizer, api: chat.Api, root: ?std.json.ObjectMap, thinking: bool, turn: turn_mode.Turn, gp: http.ReqGenParams) !void {
        s.* = .{ .lm = lm, .alloc = alloc };
        errdefer s.end();
        http.reseed(cfg, lm, gp.seed);
        lm.stops = .{ .tok = tok, .list = gp.stops };
        s.active = try http.constrain(alloc, cfg, lm, tok, api, root, thinking);
        s.think = try think_req.budgetFor(arena, tok, root, thinking, turn, http.thinkClock());
        lm.think = if (s.think) |*b| b else null;
        lm.once = gp.once;
        lm.background = gp.background;
        lm.chat = gp.chat;
        lm.guard_repeat = turn_mode.features(turn).repeat_guard; // a looping reply ends with finish length
        lm.guard_skip = repeat_guard.toolSpan(tok); // a tool call's body is never cut
    }

    pub fn end(s: *Setup) void {
        s.lm.guard_repeat = false;
        s.lm.background = false;
        s.lm.once = false;
        s.lm.think = null;
        http.unconstrain(s.alloc, s.lm, s.active);
        s.active = null;
        s.lm.stops = .{};
    }
};

/// A reply's tokens as events. The sink has
///   piece(kind: stream_decoder.EventKind, data) !void   (.thinking or .text)
///   call(index, raw) !void                              (the body of a <tool_call>)
pub const Decode = struct {
    alloc: std.mem.Allocator,
    tok: *const bpe.Tokenizer,
    dec: stream_decoder.StreamDecoder,
    filt: stops.StopFilter,
    safe: std.ArrayList(u8) = .empty,
    pol: grammar_req.ToolPolicy,
    tool_idx: usize = 0,
    ended: bool = false, // single_call: a second call arrived; end there
    end_think: ?u32, // null: not thinking (any more)
    reasoning: usize = 0,
    raw: bool = false, // zinc_complete: the tokens' own text, no tags

    pub fn init(alloc: std.mem.Allocator, tok: *const bpe.Tokenizer, thinking: bool, list: []const []const u8, pol: grammar_req.ToolPolicy) Decode {
        return .{ .alloc = alloc, .tok = tok, .dec = stream_decoder.StreamDecoder.initWithThinking(alloc, thinking), .filt = .{ .stops = list }, .pol = pol, .end_think = if (thinking) tok.special_to_id.get("</think>") else null };
    }

    pub fn deinit(d: *Decode) void {
        d.filt.deinit(d.alloc);
        d.safe.deinit(d.alloc);
        d.dec.deinit();
    }

    pub fn count(d: *Decode, id: u32) void {
        if (d.end_think) |e| {
            if (id == e) d.end_think = null else d.reasoning += 1;
        }
    }

    /// error.StopSequence: a stop string matched, or there is nothing more to take.
    pub fn push(d: *Decode, sink: anytype, id: u32) !void {
        var tmp: std.ArrayList(u8) = .empty;
        defer tmp.deinit(d.alloc);
        if (d.raw) try d.tok.appendDecodedToken(d.alloc, &tmp, id) else try d.tok.appendDecodedTokenMarked(d.alloc, &tmp, id);
        try d.filt.push(d.alloc, tmp.items, &d.safe);
        try d.feed(sink, d.safe.items);
        if (d.filt.hit != null or d.ended) return error.StopSequence;
    }

    /// After the last token: what was held back.
    pub fn finish(d: *Decode, sink: anytype) !void {
        try d.feed(sink, d.filt.rest());
        const On = Events(@TypeOf(sink));
        try d.dec.flush(On{ .d = d, .sink = sink }, On.on);
    }

    fn feed(d: *Decode, sink: anytype, bytes: []const u8) !void {
        const On = Events(@TypeOf(sink));
        try d.dec.feed(bytes, On{ .d = d, .sink = sink }, On.on);
    }

    fn Events(comptime Sink: type) type {
        return struct {
            d: *Decode,
            sink: Sink,

            fn on(self: @This(), ev: stream_decoder.Event) !void {
                switch (ev.kind) {
                    .thinking, .text => try self.sink.piece(ev.kind, ev.data),
                    .tool_call => {
                        if (self.d.pol.no_tools) return;
                        if (self.d.pol.single_call and self.d.tool_idx > 0) {
                            self.d.ended = true;
                            return;
                        }
                        try self.sink.call(self.d.tool_idx, ev.data);
                        self.d.tool_idx += 1;
                    },
                    .stop => {},
                }
            }
        };
    }
};
