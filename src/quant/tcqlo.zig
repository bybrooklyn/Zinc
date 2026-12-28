//! The low-rate row trellises (quant_tcqlo.h): 2, 1.5 and 2.5 bits a weight. Encoder, reference decoder, the AVX-512
//! kernel and the CUDA one (gpu/tcqlo.cu). No experts file has them yet.
pub const version = 1;
pub const Rate = enum(c_int) {
    b2 = 0,
    b15 = 1,
    b25 = 2,

    pub fn tileBytes(r: Rate) usize {
        return switch (r) {
            .b2 => 256,
            .b15 => 192,
            .b25 => 320,
        };
    }
};

pub const Matrix = extern struct {
    rows: usize,
    cols: usize,
    n_groups: usize,
    n_row_tiles: usize,
    tiles: [*]const u8,
    scales: [*]const u16,
    rate: Rate,
    version: u32 = version,
};

pub extern "c" fn zinc_tcqlo_encode(rate: Rate, tries: c_int, t: [*]const f32, w: [*]const f32, cm: ?[*]const f32, d: usize, v: [*]const f32, codes: [*]u8, scales: [*]u16, ss: usize, e: [*]f32) f32;
pub extern "c" fn zinc_tcqlo_pack_row(rate: Rate, codes: [*]const u8, r: usize, tile: [*]u8) void;
pub extern "c" fn zinc_tcqlo_row_codes(rate: Rate, tile: [*]const u8, scale: u16, rr: usize, out: [*]u8) void;
pub extern "c" fn zinc_tcqlo_scale_bits(h: u16, state: c_uint) u16;
pub extern "c" fn zinc_gemv_tcqlo_oracle(m: *const Matrix, aq: [*]const i8, sum_a: [*]const i32, act_scale: [*]const f32, out: [*]f32) void;
pub extern "c" fn zinc_gemv_tcqlo_avx512(m: *const Matrix, aq: [*]const i8, sum_a: [*]const i32, act_scale: [*]const f32, out: [*]f32) void;
extern "c" fn zinc_gemv_tcq3r_avx512(m: *const anyopaque, aq: [*]const i8, sum_a: [*]const i32, act_scale: [*]const f32, out: [*]f32) void;

test {
    _ = @import("tcqlo_test.zig");
}
