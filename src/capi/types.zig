//! include/zinc.h's types. The header is written by hand: a change goes to both
//! (test.c reads every default back through the header's layout).
const std = @import("std");

pub const Status = enum(c_int) { ok = 0, argument = 1, state = 2, model = 3, device = 4, memory = 5, context = 6, cancelled = 7, unsupported = 8, buffer = 9, busy = 10, internal = 11 };
pub const Finish = enum(c_int) { none = 0, stop = 1, length = 2, tool_calls = 3, callback = 4, cancelled = 5 };
pub const EventType = enum(c_int) { thinking = 1, text = 2, tool_call = 3, done = 4 };

pub const device_auto: i32 = -1;
pub const device_cpu: i32 = -2;

pub const LogFn = ?*const fn (?*anyopaque, [*:0]const u8) callconv(.c) void;
pub const ProgressFn = ?*const fn (?*anyopaque, [*:0]const u8, c_int, c_int) callconv(.c) c_int;
pub const EventFn = ?*const fn (?*anyopaque, *const Event) callconv(.c) c_int;

pub const Options = extern struct {
    size: usize,
    model_dir: ?[*:0]const u8 = null,
    experts_file: ?[*:0]const u8 = null,
    context_length: u64 = 0,
    device: i32 = device_auto,
    threads: u32 = 0,
    parallel: u32 = 1,
    drafting: i32 = 1,
    ram_limit_bytes: u64 = 0,
    vram_keep_bytes: u64 = 0,
    expert_cache_max_bytes: u64 = 0,
    log: LogFn = null,
    log_user: ?*anyopaque = null,
    progress: ProgressFn = null,
    progress_user: ?*anyopaque = null,
};

pub const Params = extern struct {
    size: usize,
    max_tokens: u32 = 0,
    temperature: f32 = -1,
    top_p: f32 = -1,
    top_k: i32 = -1,
    has_seed: i32 = 0,
    seed: u64 = 0,
};

pub const Event = extern struct {
    type: EventType,
    finish: Finish = .none,
    text: [*:0]const u8 = "",
    text_len: usize = 0,
    tool_name: [*:0]const u8 = "",
    tool_arguments: [*:0]const u8 = "",
};

pub const Result = extern struct {
    size: usize,
    finish: Finish = .none,
    prompt_tokens: u32 = 0,
    completion_tokens: u32 = 0,
    reasoning_tokens: u32 = 0,
    cached_tokens: u32 = 0,
};
