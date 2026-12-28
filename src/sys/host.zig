//! Who we run in: `zn` (the process is ours) or a program that embeds us (src/capi), which
//! keeps its stderr, its priority and its signal handlers.
const std = @import("std");
const libc = @import("pc.zig").c;

/// Set by the C ABI before the first thread starts.
pub var embedded: bool = false;
/// Where a line for stderr goes when embedded (null: dropped).
pub var sink: ?*const fn ([]const u8) void = null;

/// One raw write to stderr, or the sink's.
pub fn writeErr(text: []const u8) void {
    if (!embedded) {
        _ = libc.write(2, text.ptr, text.len);
    } else if (sink) |f| f(text);
}
