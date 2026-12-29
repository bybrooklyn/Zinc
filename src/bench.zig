//! Starts one of the speed programs in tests/speed (`zig build bench-NAME`): a program may only import what lies
//! beside or below its first file, and they need the engine.
const std = @import("std");
const name = @import("program").name;

fn is(comptime n: []const u8) bool {
    return std.mem.eql(u8, name, "bench-" ++ n);
}

pub const main = if (is("conv")) @import("tests/speed/bench_conv.zig").main else if (is("gptq")) @import("tests/speed/bench_gptq.zig").main else if (is("grammar")) @import("tests/speed/bench_grammar.zig").main else if (is("indexer")) @import("tests/speed/bench_indexer.zig").main else if (is("kv-pages")) @import("tests/speed/bench_kv_pages.zig").main else if (is("lm-head")) @import("tests/speed/bench_lm_head.zig").main else if (is("lowram")) @import("tests/speed/bench_lowram.zig").main else if (is("ple")) @import("tests/speed/bench_ple.zig").main else if (is("ple-stream")) @import("tests/speed/bench_ple_stream.zig").main else if (is("sampler")) @import("tests/speed/bench_sampler.zig").main else if (is("vision")) @import("tests/speed/bench_vision.zig").main else if (is("weight-error")) @import("tests/speed/bench_weight_error.zig").main else if (is("xq")) @import("tests/speed/bench_xq.zig").main else @compileError("no program " ++ name);
