//! glibc's heap in a program that runs for days. Each thread gets a heap of its own (up to eight
//! a core), and what is freed in the middle of one stays with the process: a server that held
//! 0.6 GB in it kept 1.9 GB. So: few heaps, large blocks straight from the kernel (they go back
//! when they are freed), and what lies free is given back at quiet moments.
const std = @import("std");
const builtin = @import("builtin");
const glibc = builtin.os.tag == .linux and builtin.link_libc and builtin.abi.isGnu();

extern "c" fn mallopt(param: c_int, value: c_int) c_int;
extern "c" fn malloc_trim(pad: usize) c_int;
const mmap_threshold = -3;
const trim_threshold = -1;
const arena_max = -8;

/// Before the first thread. `heaps`: at most so many. `large`: blocks of this size and more are
/// not cut out of a heap. (glibc's own line for that moves up to 32 MB as such blocks are freed.)
pub fn start(heaps: c_int, large: c_int) void {
    if (!glibc) return;
    if (std.c.getenv("GLIBC_TUNABLES") != null or std.c.getenv("MALLOC_ARENA_MAX") != null) return; // somebody chose
    _ = mallopt(arena_max, heaps);
    _ = mallopt(mmap_threshold, large);
    _ = mallopt(trim_threshold, large);
}

/// Give the kernel what is free. It holds each heap's lock for a moment: for when nobody waits.
pub fn trim() void {
    if (glibc) _ = malloc_trim(0);
}

/// The program's thread-local data. Every thread has all of it, and the C library writes it when
/// the thread starts: a large buffer there costs its size for each thread, used or not.
fn ownData() usize {
    var n: usize = 0;
    std.posix.dl_iterate_phdr(&n, error{Seen}, struct {
        fn f(info: *std.posix.dl_phdr_info, _: usize, to: *usize) error{Seen}!void {
            for (info.phdr[0..info.phnum]) |h| if (h.type == .TLS) {
                to.* = @intCast(h.memsz);
            };
            return error.Seen; // the first is the program itself
        }
    }.f) catch {};
    return n;
}

test "heap: a thread's own data stays small" {
    if (!glibc) return error.SkipZigTest;
    const n = ownData() -| (std.options.signal_stack_size orelse 0);
    errdefer std.debug.print("{d} bytes for every thread\n", .{n});
    try std.testing.expect(n > 0 and n < 128 << 10); // (a release build has about 20 KB, one for tests 113)
}
