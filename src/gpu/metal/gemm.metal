// A prompt's multiply on simdgroup matrices. Tile, barriers and the store after AirMind's k_gemm_f16_sgm
// (src/qwen4.metal, v0.5.3), changed to read Zinc's int8 rows and float tokens. MIT License,
// Copyright (c) 2026 Andy Sun; its text is in THIRD_PARTY.md.
//
// y [n][rows] = x [n][cols] times the int8 rows of w, both rounded to half, sums in float: not mm_q8's bits.
// A threadgroup is 64 tokens (grid.x) by 64 rows (grid.y), four simdgroups with a quarter each.
#define GH_W 36 // halves a row of a tile's 32 columns (padding: rows fall on different banks)

kernel void mm_q8h(device const uchar *w [[buffer(0)]], device const float *x [[buffer(1)]], device float *y [[buffer(2)]],
                   constant uint &rows [[buffer(3)]], constant uint &cols [[buffer(4)]], constant uint &n [[buffer(5)]], IDX) {
    threadgroup half sW[64 * GH_W];
    threadgroup half sX[64 * GH_W];
    threadgroup float part[32 * 64];
    uint t = tid.x, sg = t / 32;
    uint m0 = bid.x * 64, r0 = bid.y * 64;
    uint sm = (sg >> 1) * 32, sr = (sg & 1) * 32;
    simdgroup_float8x8 acc[4][4];
    for (uint i = 0; i < 4; i++)
        for (uint j = 0; j < 4; j++) acc[i][j] = make_filled_simdgroup_matrix<float, 8, 8>(0.f);

    // a thread brings 16 columns of one row and of one token
    uint at = t >> 1, side = (t & 1) * 16;
    bool rok = r0 + at < rows, mok = m0 + at < n;
    size_t rb = q8g_row_bytes(cols, 6);
    device const uchar *wr = w + (rok ? size_t(r0 + at) * rb : 0);
    device const ushort *sc = (device const ushort *)(wr + cols);
    device const float *xr = x + (mok ? size_t(m0 + at) * cols : 0);
    threadgroup half4 *dw = (threadgroup half4 *)(sW + at * GH_W + side);
    threadgroup half4 *dx = (threadgroup half4 *)(sX + at * GH_W + side);
    for (uint k0 = 0; k0 < cols; k0 += 32) {
        half4 b[4];
        float s = rok ? hf(sc[k0 >> 6]) : 0.f;
        mv_bytes(((device const uint4 *)(wr + k0 + side))[0], b);
        device const float4 *xx = (device const float4 *)(xr + k0 + side);
        half4 v[4];
        for (uint j = 0; j < 4; j++) v[j] = mok ? half4(xx[j]) : half4(half(0));
        threadgroup_barrier(mem_flags::mem_threadgroup); // (the tile before is used up)
        for (uint j = 0; j < 4; j++) {
            dw[j] = half4(float4(b[0][j], b[1][j], b[2][j], b[3][j]) * s);
            dx[j] = v[j];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint kk = 0; kk < 32; kk += 8) {
            simdgroup_half8x8 a[4], c[4];
            for (uint i = 0; i < 4; i++) {
                simdgroup_load(a[i], sX + (sm + 8 * i) * GH_W + kk, GH_W);
                simdgroup_load(c[i], sW + (sr + 8 * i) * GH_W + kk, GH_W, 0, true);
            }
            for (uint i = 0; i < 4; i++)
                for (uint j = 0; j < 4; j++) simdgroup_multiply_accumulate(acc[i][j], a[i], c[j], acc[i][j]);
        }
    }

    if (m0 + 64 <= n && r0 + 64 <= rows) {
        device float *o = y + size_t(m0 + sm) * rows + r0 + sr;
        for (uint i = 0; i < 4; i++)
            for (uint j = 0; j < 4; j++) simdgroup_store(acc[i][j], o + size_t(8 * i) * rows + 8 * j, rows);
        return;
    }
    // a tile over the edge: 32 tokens at a time through threadgroup memory
    for (uint h = 0; h < 2; h++) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if ((sg >> 1) == h)
            for (uint i = 0; i < 4; i++)
                for (uint j = 0; j < 4; j++) simdgroup_store(acc[i][j], part + (8 * i) * 64 + sr + 8 * j, 64);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint i = t; i < 32 * 64; i += bdim.x) {
            uint m = m0 + 32 * h + i / 64, r = r0 + i % 64;
            if (m < n && r < rows) y[size_t(m) * rows + r] = part[i];
        }
    }
}

// mm_q8q8 on simdgroup matrices: int8 rows and int8 tokens held as halves (exact), a block of 64 columns
// summed in float (exact: below 2^24), then times its row's and its token's scale. y [t * wide + row].
// The same tiles as mm_q8h, 32 columns a stage.
kernel void mm_q8q8m(device const uchar *w [[buffer(0)]], device const char *xq [[buffer(1)]], device const float *xs [[buffer(2)]],
                     device float *y [[buffer(3)]], constant uint &rows [[buffer(4)]], constant uint &cols [[buffer(5)]],
                     constant uint &n [[buffer(6)]], constant uint &wide [[buffer(7)]], IDX) {
    threadgroup half sW[64 * GH_W];
    threadgroup half sX[64 * GH_W];
    threadgroup float part[4 * 32 * 32]; // each simdgroup's block of 32 tokens by 32 rows
    uint t = tid.x, sg = t / 32, lane = t & 31;
    uint m0 = bid.x * 64, r0 = bid.y * 64;
    uint sm = (sg >> 1) * 32, sr = (sg & 1) * 32;
    threadgroup float *mine = part + sg * 32 * 32;

    uint at = t >> 1, side = (t & 1) * 16;
    bool rok = r0 + at < rows, mok = m0 + at < n;
    size_t rb = q8g_row_bytes(cols, 6);
    device const uchar *wr = w + (rok ? size_t(r0 + at) * rb : 0);
    device const char *xr = xq + (mok ? size_t(m0 + at) * cols : 0);
    threadgroup half4 *dw = (threadgroup half4 *)(sW + at * GH_W + side);
    threadgroup half4 *dx = (threadgroup half4 *)(sX + at * GH_W + side);

    // this thread sums one row (sr + lane) for the simdgroup's 32 tokens
    bool own = r0 + sr + lane < rows;
    device const ushort *sc = (device const ushort *)(w + (own ? size_t(r0 + sr + lane) * rb : 0) + cols);
    float total[32];
    for (uint q = 0; q < 32; q++) total[q] = 0.f;
    for (uint g = 0; g < cols / 64; g++) {
        simdgroup_float8x8 acc[4][4];
        for (uint i = 0; i < 4; i++)
            for (uint j = 0; j < 4; j++) acc[i][j] = make_filled_simdgroup_matrix<float, 8, 8>(0.f);
        for (uint k0 = g * 64; k0 < g * 64 + 64; k0 += 32) {
            half4 b[4], v[4];
            mv_bytes(((device const uint4 *)(wr + k0 + side))[0], b);
            mv_bytes(((device const uint4 *)(xr + k0 + side))[0], v);
            threadgroup_barrier(mem_flags::mem_threadgroup); // (the tile before is used up)
            for (uint j = 0; j < 4; j++) {
                dw[j] = rok ? half4(b[0][j], b[1][j], b[2][j], b[3][j]) : half4(half(0));
                dx[j] = mok ? half4(v[0][j], v[1][j], v[2][j], v[3][j]) : half4(half(0));
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            for (uint kk = 0; kk < 32; kk += 8) {
                simdgroup_half8x8 a[4], c[4];
                for (uint i = 0; i < 4; i++) {
                    simdgroup_load(a[i], sX + (sm + 8 * i) * GH_W + kk, GH_W);
                    simdgroup_load(c[i], sW + (sr + 8 * i) * GH_W + kk, GH_W, 0, true);
                }
                for (uint i = 0; i < 4; i++)
                    for (uint j = 0; j < 4; j++) simdgroup_multiply_accumulate(acc[i][j], a[i], c[j], acc[i][j]);
            }
        }
        for (uint i = 0; i < 4; i++)
            for (uint j = 0; j < 4; j++) simdgroup_store(acc[i][j], mine + (8 * i) * 32 + 8 * j, 32);
        simdgroup_barrier(mem_flags::mem_threadgroup);
        float s = own ? hf(sc[g]) : 0.f;
        for (uint q = 0; q < 32; q++) {
            uint m = min(m0 + sm + q, n - 1);
            total[q] += s * xs[size_t(m) * (cols / 64) + g] * mine[q * 32 + lane];
        }
    }
    for (uint q = 0; q < 32; q++)
        if (own && m0 + sm + q < n) y[size_t(m0 + sm + q) * wide + r0 + sr + lane] = total[q];
}
