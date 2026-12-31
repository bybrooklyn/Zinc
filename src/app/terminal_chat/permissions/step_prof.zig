//! ZINC_TTFT_PROF=1, the chat's side of a step: from the end of one reply to the next request on the
//! wire (the tools, what is stored, the request's bytes), and from there to the reply's first words.
//! The server prints its own parts (engine/ttft.zig).
const std = @import("std");
const now = @import("../../../engine/hardware/gpu.zig").Gpu.now;

var ended: u64 = 0;
var sent_at: u64 = 0;

fn on() bool {
    return @import("debug_env").ttftProf();
}

pub fn sent() void {
    if (!on()) return;
    sent_at = now();
    if (ended != 0) std.debug.print("step: {d:.1} ms from the reply's end to the next request sent\n", .{ms(sent_at - ended)});
    ended = 0;
}

pub fn words() void {
    if (!on() or sent_at == 0) return;
    std.debug.print("step: {d:.1} ms from the request sent to its first words\n", .{ms(now() - sent_at)});
    sent_at = 0;
}

pub fn over() void {
    if (on()) ended = now();
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}
