// y = W x and Y[t] = W X[t]: float weights (bf16, f16, f32), int8 rows with f16 scales per
// 64 (q8) or per 2^gl (q8g), and int8 x int8 (q8q8). As matvec.cu.
enum { BF16, F16, F32 };

template <int E> static inline float elem(device const uchar *w, size_t i) {
    if (E == F32) return ((device const float *)w)[i];
    ushort b = ((device const ushort *)w)[i];
    return E == BF16 ? bf(b) : hf(b);
}

// Partial dot of a row: elements t, t+n, ... A row's sum must not depend on how many tokens are multiplied at
// once (engine/hardware/row_bits_gpu_test.zig), so one token (warp_rows) adds in the order of several (warp_rows_n):
// 32 lanes. block_rows splits a row further: another sum, no longer asked for by the engine.
template <int E> static inline float row_part(device const uchar *w, device const float *x, size_t row, uint cols, uint t, uint n) {
    float acc = 0.f;
    size_t base = row * cols;
    for (uint j = t; j < cols; j += n) acc += elem<E>(w, base + j) * x[j];
    return acc;
}

template <int E> static inline void warp_rows(device const uchar *w, device const float *x, device float *y, uint rows, uint cols, uint b, uint t, uint bd) {
    uint row = (b * bd + t) / 32, lane = t & 31;
    if (row >= rows) return;
    float s = simd_sum(row_part<E>(w, x, row, cols, lane, 32));
    if (lane == 0) y[row] = s;
}

template <int E> static inline void block_rows(device const uchar *w, device const float *x, device float *y, uint cols, uint b, uint t, uint bd, threadgroup float *part) {
    float s = block_sum(row_part<E>(w, x, b, cols, t, bd), part, t, bd);
    if (t == 0) y[b] = s;
}

#define NT 8
template <int E> static inline void warp_rows_n(device const uchar *w, device const float *x, device float *y, uint rows, uint cols, uint n, uint3 bid, uint t, uint bd) {
    uint row = (bid.x * bd + t) / 32, lane = t & 31, t0 = bid.y * NT;
    if (row >= rows || t0 >= n) return;
    uint nt = min(uint(NT), n - t0);
    float acc[NT];
    for (int k = 0; k < NT; k++) acc[k] = 0.f;
    size_t base = size_t(row) * cols;
    for (uint j = lane; j < cols; j += 32) {
        float wv = elem<E>(w, base + j);
        for (uint k = 0; k < nt; k++) acc[k] += wv * x[size_t(t0 + k) * cols + j];
    }
    for (uint k = 0; k < NT; k++) {
        float s = simd_sum(acc[k]);
        if (lane == 0 && k < nt) y[size_t(t0 + k) * rows + row] = s;
    }
}

// written out, not by macro: the HAL reads each signature from this text
kernel void mv_warp_bf16(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                           constant uint &r [[buffer(3)]], constant uint &c [[buffer(4)]], IDX) {
    warp_rows<BF16>(w, x, y, r, c, bid.x, tid.x, bdim.x);
}
kernel void mv_block_bf16(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                            constant uint &r [[buffer(3)]], constant uint &c [[buffer(4)]], IDX) {
    threadgroup float part[32];
    block_rows<BF16>(w, x, y, c, bid.x, tid.x, bdim.x, part);
}
kernel void mm_bf16(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                      constant uint &r [[buffer(3)]], constant uint &c [[buffer(4)]], constant uint &n [[buffer(5)]], IDX) {
    warp_rows_n<BF16>(w, x, y, r, c, n, bid, tid.x, bdim.x);
}
// mm_bf16 for exactly N tokens: their sums have a register each (an array that a loop counts through lies in memory)
template <int N> static inline void bf16_n(device const uchar *w, device const float *x, device float *y, uint rows, uint cols, uint b, uint t, uint bd) {
    uint row = (b * bd + t) / 32, lane = t & 31;
    if (row >= rows) return;
    float a0 = 0.f, a1 = 0.f, a2 = 0.f, a3 = 0.f;
    size_t base = size_t(row) * cols;
    device const float *x1 = x + cols, *x2 = x1 + cols, *x3 = x2 + cols;
    for (uint j = lane; j < cols; j += 32) {
        float wv = elem<BF16>(w, base + j);
        a0 += wv * x[j];
        a1 += wv * x1[j];
        if (N > 2) a2 += wv * x2[j];
        if (N > 3) a3 += wv * x3[j];
    }
    float s0 = simd_sum(a0), s1 = simd_sum(a1), s2 = N > 2 ? simd_sum(a2) : 0.f, s3 = N > 3 ? simd_sum(a3) : 0.f;
    if (lane) return;
    y[row] = s0;
    y[rows + row] = s1;
    if (N > 2) y[2 * rows + row] = s2;
    if (N > 3) y[3 * rows + row] = s3;
}
kernel void mm_bf16_2(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                      constant uint &r [[buffer(3)]], constant uint &c [[buffer(4)]], IDX) {
    bf16_n<2>(w, x, y, r, c, bid.x, tid.x, bdim.x);
}
kernel void mm_bf16_3(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                      constant uint &r [[buffer(3)]], constant uint &c [[buffer(4)]], IDX) {
    bf16_n<3>(w, x, y, r, c, bid.x, tid.x, bdim.x);
}
kernel void mm_bf16_4(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                      constant uint &r [[buffer(3)]], constant uint &c [[buffer(4)]], IDX) {
    bf16_n<4>(w, x, y, r, c, bid.x, tid.x, bdim.x);
}
// mm_bf16 for a matrix of a few long rows: a simdgroup a row and token, not one for a row of all tokens
kernel void mm_bf16_few(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                        constant uint &r [[buffer(3)]], constant uint &c [[buffer(4)]], constant uint &n [[buffer(5)]], IDX) {
    uint i = (bid.x * bdim.x + tid.x) / 32, k = i / r;
    if (k >= n) return;
    float s = simd_sum(row_part<BF16>(w, x + size_t(k) * c, i % r, c, tid.x & 31, 32));
    if ((tid.x & 31) == 0) y[i] = s;
}
kernel void mv_warp_f16(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                           constant uint &r [[buffer(3)]], constant uint &c [[buffer(4)]], IDX) {
    warp_rows<F16>(w, x, y, r, c, bid.x, tid.x, bdim.x);
}
kernel void mv_block_f16(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                            constant uint &r [[buffer(3)]], constant uint &c [[buffer(4)]], IDX) {
    threadgroup float part[32];
    block_rows<F16>(w, x, y, c, bid.x, tid.x, bdim.x, part);
}
kernel void mm_f16(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                      constant uint &r [[buffer(3)]], constant uint &c [[buffer(4)]], constant uint &n [[buffer(5)]], IDX) {
    warp_rows_n<F16>(w, x, y, r, c, n, bid, tid.x, bdim.x);
}
kernel void mv_warp_f32(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                           constant uint &r [[buffer(3)]], constant uint &c [[buffer(4)]], IDX) {
    warp_rows<F32>(w, x, y, r, c, bid.x, tid.x, bdim.x);
}
kernel void mv_block_f32(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                            constant uint &r [[buffer(3)]], constant uint &c [[buffer(4)]], IDX) {
    threadgroup float part[32];
    block_rows<F32>(w, x, y, c, bid.x, tid.x, bdim.x, part);
}
kernel void mm_f32(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                      constant uint &r [[buffer(3)]], constant uint &c [[buffer(4)]], constant uint &n [[buffer(5)]], IDX) {
    warp_rows_n<F32>(w, x, y, r, c, n, bid, tid.x, bdim.x);
}

// int8 rows: cols bytes then f16 scales (one per 2^gl), padded to 16 bytes
static inline size_t q8g_row_bytes(uint cols, uint gl) { return (size_t(cols) + (cols >> gl) * 2 + 15) & ~size_t(15); }

static inline float row_part_q8(device const uchar *w, device const float *x, size_t row, uint cols, uint gl, uint t, uint n) {
    device const char *r = (device const char *)(w + row * q8g_row_bytes(cols, gl));
    device const ushort *sc = (device const ushort *)(w + row * q8g_row_bytes(cols, gl) + cols);
    float acc = 0.f;
    for (uint j = t; j < cols / 16; j += n) {
        float part = 0.f;
        for (uint k = 0; k < 16; k++) part += float(r[16 * j + k]) * x[16 * j + k];
        acc += hf(sc[(j << 4) >> gl]) * part;
    }
    return acc;
}

static inline void q8_rows_n(device const uchar *w, device const float *x, device float *y, uint rows, uint cols, uint n, uint gl, uint3 bid, uint t, uint bd) {
    uint row = (bid.x * bd + t) / 32, lane = t & 31, t0 = bid.y * NT;
    if (row >= rows || t0 >= n) return;
    uint nt = min(uint(NT), n - t0);
    device const char *r = (device const char *)(w + row * q8g_row_bytes(cols, gl));
    device const ushort *sc = (device const ushort *)(w + row * q8g_row_bytes(cols, gl) + cols);
    float acc[NT];
    for (int k = 0; k < NT; k++) acc[k] = 0.f;
    for (uint j = lane; j < cols / 16; j += 32) {
        float s = hf(sc[(j << 4) >> gl]);
        for (uint k = 0; k < nt; k++) {
            device const float *xx = x + size_t(t0 + k) * cols + 16 * j;
            float part = 0.f;
            for (uint i = 0; i < 16; i++) part += float(r[16 * j + i]) * xx[i];
            acc[k] += s * part;
        }
    }
    for (uint k = 0; k < NT; k++) {
        float s = simd_sum(acc[k]);
        if (lane == 0 && k < nt) y[size_t(t0 + k) * rows + row] = s;
    }
}

kernel void mv_warp_q8(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                       constant uint &rows [[buffer(3)]], constant uint &cols [[buffer(4)]], IDX) {
    uint row = (bid.x * bdim.x + tid.x) / 32, lane = tid.x & 31;
    if (row >= rows) return;
    float s = simd_sum(row_part_q8(w, x, row, cols, 6, lane, 32));
    if (lane == 0) y[row] = s;
}
kernel void mv_block_q8(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                        constant uint &rows [[buffer(3)]], constant uint &cols [[buffer(4)]], IDX) {
    threadgroup float part[32];
    float s = block_sum(row_part_q8(w, x, bid.x, cols, 6, tid.x, bdim.x), part, tid.x, bdim.x);
    if (tid.x == 0) y[bid.x] = s;
}
kernel void mm_q8(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                  constant uint &rows [[buffer(3)]], constant uint &cols [[buffer(4)]], constant uint &n [[buffer(5)]], IDX) {
    q8_rows_n(w, x, y, rows, cols, n, 6, bid, tid.x, bdim.x);
}
kernel void mv_warp_q8g(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                        constant uint &rows [[buffer(3)]], constant uint &cols [[buffer(4)]], constant uint &gl [[buffer(5)]], IDX) {
    uint row = (bid.x * bdim.x + tid.x) / 32, lane = tid.x & 31;
    if (row >= rows) return;
    float s = simd_sum(row_part_q8(w, x, row, cols, gl, lane, 32));
    if (lane == 0) y[row] = s;
}
kernel void mv_block_q8g(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                         constant uint &rows [[buffer(3)]], constant uint &cols [[buffer(4)]], constant uint &gl [[buffer(5)]], IDX) {
    threadgroup float part[32];
    float s = block_sum(row_part_q8(w, x, bid.x, cols, gl, tid.x, bdim.x), part, tid.x, bdim.x);
    if (tid.x == 0) y[bid.x] = s;
}
kernel void mm_q8g(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                   constant uint &rows [[buffer(3)]], constant uint &cols [[buffer(4)]], constant uint &n [[buffer(5)]],
                   constant uint &gl [[buffer(6)]], IDX) {
    q8_rows_n(w, x, y, rows, cols, n, gl, bid, tid.x, bdim.x);
}

// x as int8 with one f32 scale per 64 (a simdgroup a group, 2 values a lane)
kernel void k_quant_x(device const float *x [[buffer(0)]], device char *xq [[buffer(1)]], device float *xs [[buffer(2)]],
                      constant uint &cols [[buffer(3)]], IDX) {
    uint g = bid.x * (bdim.x / 32) + tid.x / 32, lane = tid.x & 31;
    if (g * 64 >= cols) return;
    float a = x[g * 64 + lane], b = x[g * 64 + 32 + lane];
    float m = simd_max(max(fabs(a), fabs(b)));
    float inv = m > 0.f ? 127.f / m : 0.f;
    xq[g * 64 + lane] = act_round(a * inv);
    xq[g * 64 + 32 + lane] = act_round(b * inv);
    if (lane == 0) xs[g] = m / 127.f;
}

// the 16 signed bytes of v as halves, byte k of each word in b[k]. No integer conversions or
// multiplies, which run at a fraction of the float rate: b ^ 0x80 in the low bits of the half
// 1024.0 is 1152 + b
static inline void mv_bytes(uint4 v, thread half4 *b) {
    uint4 u = v ^ 0x80808080u, e = (u & 0x00FF00FFu) | 0x64006400u, o = ((u >> 8) & 0x00FF00FFu) | 0x64006400u;
    b[0] = as_type<half4>(ushort4(e)) - half(1152);
    b[1] = as_type<half4>(ushort4(o)) - half(1152);
    b[2] = as_type<half4>(ushort4(e >> 16)) - half(1152);
    b[3] = as_type<half4>(ushort4(o >> 16)) - half(1152);
}

// rows and xq at multiples of 16 bytes, cols a multiple of 64; each dot is below 2^24, so exact
static inline float row_part_q8q8(device const uchar *w, device const char *xq, device const float *xs, size_t row, uint cols, uint t, uint n) {
    device const uint4 *r = (device const uint4 *)(w + row * q8g_row_bytes(cols, 6)), *x = (device const uint4 *)xq;
    device const ushort *sc = (device const ushort *)(w + row * q8g_row_bytes(cols, 6) + cols);
    float acc = 0.f;
    for (uint j = t; j < cols / 16; j += n) {
        half4 a[4], b[4];
        mv_bytes(r[j], a);
        mv_bytes(x[j], b);
        float4 d = float4(a[0]) * float4(b[0]);
        for (uint k = 1; k < 4; k++) d = fma(float4(a[k]), float4(b[k]), d);
        acc += hf(sc[j / 4]) * xs[j / 4] * (d.x + d.y + d.z + d.w);
    }
    return acc;
}
kernel void mv_warp_q8q8(device const uchar *w [[buffer(0)]], device const char *xq [[buffer(1)]], device const float *xs [[buffer(2)]],
                         device float *y [[buffer(3)]], constant uint &rows [[buffer(4)]], constant uint &cols [[buffer(5)]], IDX) {
    uint row = (bid.x * bdim.x + tid.x) / 32, lane = tid.x & 31;
    if (row >= rows) return;
    float s = simd_sum(row_part_q8q8(w, xq, xs, row, cols, lane, 32));
    if (lane == 0) y[row] = s;
}
kernel void mv_block_q8q8(device const uchar *w [[buffer(0)]], device const char *xq [[buffer(1)]], device const float *xs [[buffer(2)]],
                          device float *y [[buffer(3)]], constant uint &rows [[buffer(4)]], constant uint &cols [[buffer(5)]], IDX) {
    threadgroup float part[32];
    float s = block_sum(row_part_q8q8(w, xq, xs, bid.x, cols, tid.x, bdim.x), part, tid.x, bdim.x);
    if (tid.x == 0) y[bid.x] = s;
}
// mv_warp_q8q8 for n tokens, a simdgroup a row and 8 tokens: the weights are read once for them. Token t's
// outputs begin at t * wide (other matrices' lie between)
kernel void mm_q8q8(device const uchar *w [[buffer(0)]], device const char *xq [[buffer(1)]], device const float *xs [[buffer(2)]],
                    device float *y [[buffer(3)]], constant uint &rows [[buffer(4)]], constant uint &cols [[buffer(5)]],
                    constant uint &n [[buffer(6)]], constant uint &wide [[buffer(7)]], IDX) {
    uint row = (bid.x * bdim.x + tid.x) / 32, lane = tid.x & 31, t0 = bid.y * NT;
    if (row >= rows || t0 >= n) return;
    uint nt = min(uint(NT), n - t0);
    device const uchar *p = w + row * q8g_row_bytes(cols, 6);
    device const uint4 *r = (device const uint4 *)p;
    device const ushort *sc = (device const ushort *)(p + cols);
    float acc[NT];
    for (int k = 0; k < NT; k++) acc[k] = 0.f;
    for (uint j = lane; j < cols / 16; j += 32) {
        half4 a[4], b[4];
        mv_bytes(r[j], a);
        for (uint k = 0; k < nt; k++) {
            size_t at = size_t(t0 + k) * cols;
            mv_bytes(((device const uint4 *)(xq + at))[j], b);
            float4 d = float4(a[0]) * float4(b[0]);
            for (uint i = 1; i < 4; i++) d = fma(float4(a[i]), float4(b[i]), d);
            acc[k] += hf(sc[j / 4]) * xs[at / 64 + j / 4] * (d.x + d.y + d.z + d.w);
        }
    }
    for (uint k = 0; k < NT; k++) {
        float s = simd_sum(acc[k]);
        if (lane == 0 && k < nt) y[size_t(t0 + k) * wide + row] = s;
    }
}
// mm_q8q8 with the number of tokens known when it is compiled: the same sums in the same order, a third faster
template <uint N> static inline void rows_n_q8q8(device const uchar *w, device const char *xq, device const float *xs, device float *y,
                                                 uint rows, uint cols, uint wide, uint row, uint lane) {
    if (row >= rows) return;
    device const uchar *p = w + row * q8g_row_bytes(cols, 6);
    device const uint4 *r = (device const uint4 *)p;
    device const ushort *sc = (device const ushort *)(p + cols);
    float acc[N];
    for (uint k = 0; k < N; k++) acc[k] = 0.f;
    for (uint j = lane; j < cols / 16; j += 32) {
        half4 a[4], b[4];
        mv_bytes(r[j], a);
        float s = hf(sc[j / 4]);
        for (uint k = 0; k < N; k++) {
            size_t at = size_t(k) * cols;
            mv_bytes(((device const uint4 *)(xq + at))[j], b);
            float4 d = float4(a[0]) * float4(b[0]);
            for (uint i = 1; i < 4; i++) d = fma(float4(a[i]), float4(b[i]), d);
            acc[k] += s * xs[at / 64 + j / 4] * (d.x + d.y + d.z + d.w);
        }
    }
    for (uint k = 0; k < N; k++) {
        float v = simd_sum(acc[k]);
        if (lane == 0) y[size_t(k) * wide + row] = v;
    }
}
kernel void mm_q8q8_2(device const uchar *w [[buffer(0)]], device const char *xq [[buffer(1)]], device const float *xs [[buffer(2)]],
                      device float *y [[buffer(3)]], constant uint &rows [[buffer(4)]], constant uint &cols [[buffer(5)]],
                      constant uint &wide [[buffer(6)]], IDX) {
    rows_n_q8q8<2>(w, xq, xs, y, rows, cols, wide, (bid.x * bdim.x + tid.x) / 32, tid.x & 31);
}
kernel void mm_q8q8_3(device const uchar *w [[buffer(0)]], device const char *xq [[buffer(1)]], device const float *xs [[buffer(2)]],
                      device float *y [[buffer(3)]], constant uint &rows [[buffer(4)]], constant uint &cols [[buffer(5)]],
                      constant uint &wide [[buffer(6)]], IDX) {
    rows_n_q8q8<3>(w, xq, xs, y, rows, cols, wide, (bid.x * bdim.x + tid.x) / 32, tid.x & 31);
}
kernel void mm_q8q8_4(device const uchar *w [[buffer(0)]], device const char *xq [[buffer(1)]], device const float *xs [[buffer(2)]],
                      device float *y [[buffer(3)]], constant uint &rows [[buffer(4)]], constant uint &cols [[buffer(5)]],
                      constant uint &wide [[buffer(6)]], IDX) {
    rows_n_q8q8<4>(w, xq, xs, y, rows, cols, wide, (bid.x * bdim.x + tid.x) / 32, tid.x & 31);
}
