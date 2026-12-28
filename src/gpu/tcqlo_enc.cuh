// GPTQ's rounding into the low-rate row trellises (src/quant/quant_tcqlo.h) on the card: quant_tcqlo.c's
// zinc_tcqlo_encode. One block takes one row's group of 128 columns, 256 threads for 256 states.
// The paths' targets for all 128 columns would not fit in shared memory, so a pass goes in chunks of 16 columns: at a
// chunk's start every state traces its path back and adds its errors to the chunk's targets as it meets them. That is
// the CPU's sum from the other end, so a target differs from the CPU's by rounding in its last bits, and a near tie
// between two paths may go the other way: the codes are not the CPU's everywhere, the error is (the test bounds both).
// Inside the chunk the pair of states (p, p + 128) leads to 2 p and 2 p + 1, which take over the pair's two target
// slots (the state turned right by the column's number mod 8, the chunk starting at 0).

#define XE_K 128
#define XE_S 256
#define XE_C 16

__constant__ const unsigned char xe_mag2[8] = {7, 12, 29, 36, 50, 68, 85, 126};
__constant__ const unsigned char xe_mag15[8] = {5, 19, 24, 38, 54, 71, 80, 126};
__constant__ const unsigned char xe_odd15[4] = {11, 33, 54, 105};
__constant__ const unsigned char xe_mag25[16] = {2, 8, 10, 18, 22, 29, 31, 39, 44, 53, 56, 68, 71, 88, 97, 126};
__constant__ const unsigned char xe_odd25[8] = {3, 15, 21, 35, 44, 59, 78, 110};

template <int RATE> __device__ __forceinline__ int xe_nu(int k) { return RATE == 0 ? 2 : (RATE == 1 ? 2 : 4) >> (k & 1); }
// v of column k for group g and pick u (quant_tcqlo.h's zinc_tcqlo_level)
template <int RATE> __device__ __forceinline__ float xe_level(int k, int g, int u) {
    const int nu = xe_nu<RATE>(k), i = g + 8 * u, half = 4 * nu, at = i >= half ? i - half : half - 1 - i;
    const unsigned char m = RATE == 0 ? xe_mag2[at] : RATE == 1 ? (nu == 2 ? xe_mag15[at] : xe_odd15[at]) : (nu == 4 ? xe_mag25[at] : xe_odd25[at]);
    const float v = (float)m + 0.5f;
    return i >= half ? v : -v;
}
template <int RATE> __device__ __forceinline__ int xe_group(unsigned W) {
    const unsigned t0 = RATE == 0 ? 0x1a4u : RATE == 1 ? 0x09cu : 0x07au;
    const unsigned t1 = RATE == 0 ? 0x02eu : RATE == 1 ? 0x0eau : 0x0f4u;
    const unsigned t2 = RATE == 0 ? 0x121u : RATE == 1 ? 0x1f1u : 0x125u;
    return (__popc(W & t0) & 1) | (__popc(W & t1) & 1) << 1 | (__popc(W & t2) & 1) << 2;
}

struct XE {
    float left[XE_C][XE_S]; // [column - chunk][slot]
    float cost[2][XE_S];
    float ck[XE_K - XE_C][XE_C]; // C's rows above the chunk, at its columns
    float lv[2][8][4];            // [column odd][group][pick]: the scale times the level
    float x[XE_K], w[XE_K], v[XE_K], q[XE_K], bq[XE_K]; // q: the pass's values, bq: the best try's
    unsigned char bt[XE_K][XE_S / 2]; // two states a byte: the pick, bit 2 the predecessor
    unsigned char code[XE_K], best[XE_K];
    float T, rms, emin, er;
    unsigned start;
    unsigned short h, hbest;
};

__device__ __forceinline__ unsigned xe_rot(unsigned s, unsigned r) { return ((s >> r) | (s << (8u - r))) & 255u; }

// One pass with scale S.T. c null: no feedback. Thread 0 leaves u << 1 | P in code, the levels in q, the error in S.er
// and the state before column 0 in S.start.
template <int RATE>
__device__ void xe_pass(XE &S, const float *__restrict__ c, unsigned d, unsigned tid) {
    if (tid < XE_S) S.cost[0][tid] = 0.f;
    if (tid < 64) { // T is the pass's
        const int par = tid >> 5, g = (tid >> 2) & 7, u = tid & 3;
        S.lv[par][g][u] = u < xe_nu<RATE>(par) ? __fmul_rn(S.T, xe_level<RATE>(par, g, u)) : 0.f;
    }
    const unsigned p = tid & 127u, half = tid >> 7;
    int ga[2], gb[2];
#pragma unroll
    for (int o = 0; o < 2; o++) ga[o] = xe_group<RATE>(o | p << 1), gb[o] = xe_group<RATE>(o | (p + 128) << 1);
    for (int k0 = 0; k0 < XE_K; k0 += XE_C) {
        __syncthreads();
        if (c) {
            for (int i = tid; i < k0 * XE_C; i += XE_S) S.ck[i / XE_C][i % XE_C] = c[(size_t)(i / XE_C) * d + k0 + i % XE_C];
            __syncthreads();
        }
        { // this thread's state: its targets for the chunk
            float t[XE_C];
#pragma unroll
            for (int j = 0; j < XE_C; j++) t[j] = S.x[k0 + j];
            if (c) {
                unsigned s = tid;
#pragma unroll 1
                for (int k = k0 - 1; k >= 0; k--) {
                    const unsigned b = (S.bt[k][s >> 1] >> (4 * (s & 1))) & 15u;
                    const unsigned from = (s >> 1) + (b & 4u ? 128u : 0u);
                    const float e = __fsub_rn(S.w[k], S.lv[k & 1][xe_group<RATE>((s & 1u) | from << 1)][b & 3u]);
#pragma unroll
                    for (int j = 0; j < XE_C; j++) t[j] = fmaf(e, S.ck[k][j], t[j]);
                    s = from;
                }
            }
#pragma unroll
            for (int j = 0; j < XE_C; j++) S.left[j][tid] = t[j];
        }
        float cc[XE_C][XE_C / 2]; // this thread's columns of the chunk's C: j of parity half
        if (c)
#pragma unroll 1
            for (int i = 0; i < XE_C; i++)
                for (int n = 0; n < XE_C / 2; n++) cc[i][n] = c[(size_t)(k0 + i) * d + k0 + 2 * n + half];
        __syncthreads();
        for (int i = 0; i < XE_C; i++) {
            const int k = k0 + i, nu = xe_nu<RATE>(k);
            const unsigned A = xe_rot(p, k & 7), B = xe_rot(p + 128, k & 7);
            const float xa = c ? S.left[i][A] : S.x[k], xb = c ? S.left[i][B] : S.x[k];
            const float cp = S.cost[k & 1][p], cq = S.cost[k & 1][p + 128], W = S.v[k], wk = S.w[k];
            float e2[2], nc[2];
            bool m[2];
            unsigned bt = 0;
#pragma unroll
            for (int o = 0; o < 2; o++) {
                float qa = S.lv[k & 1][ga[o]][0], qb = S.lv[k & 1][gb[o]][0];
                float da = __fsub_rn(xa, qa), db = __fsub_rn(xb, qb);
                da = __fmul_rn(da, da), db = __fmul_rn(db, db);
                unsigned ua = 0, ub = 0;
                for (int u = 1; u < nu; u++) {
                    const float la = S.lv[k & 1][ga[o]][u], lb = S.lv[k & 1][gb[o]][u];
                    float za = __fsub_rn(xa, la), zb = __fsub_rn(xb, lb);
                    za = __fmul_rn(za, za), zb = __fmul_rn(zb, zb);
                    if (za < da) da = za, qa = la, ua = u;
                    if (zb < db) db = zb, qb = lb, ub = u;
                }
                const float ca = fmaf(da, W, cp), cb = fmaf(db, W, cq);
                m[o] = cb < ca;
                nc[o] = m[o] ? cb : ca;
                e2[o] = __fsub_rn(wk, m[o] ? qb : qa);
                bt |= (m[o] ? ub | 4u : ua) << (4 * o);
            }
            if (half == 0) {
                S.cost[~k & 1][2 * p] = nc[0];
                S.cost[~k & 1][2 * p + 1] = nc[1];
                S.bt[k][p] = bt;
            }
            if (c)
                for (int j = i + 1 + (((i + 1) ^ half) & 1); j < XE_C; j += 2) {
                    const float cj = cc[i][j >> 1], a = S.left[j][A], b = S.left[j][B];
                    S.left[j][A] = fmaf(e2[0], cj, m[0] ? b : a);
                    S.left[j][B] = fmaf(e2[1], cj, m[1] ? b : a);
                }
            __syncthreads();
        }
    }
    if (tid == 0) {
        unsigned s = 0;
        for (unsigned i = 1; i < XE_S; i++)
            if (S.cost[0][i] < S.cost[0][s]) s = i;
        S.er = S.cost[0][s];
        for (int k = XE_K - 1; k >= 0; k--) {
            const unsigned b = (S.bt[k][s >> 1] >> (4 * (s & 1))) & 15u;
            const unsigned from = (s >> 1) + (b & 4u ? 128u : 0u);
            S.code[k] = (unsigned char)((b & 3u) << 1 | (s & 1u));
            S.q[k] = S.lv[k & 1][xe_group<RATE>((s & 1u) | from << 1)][b & 3u];
            s = from;
        }
        S.start = s;
    }
    __syncthreads();
}

// Row r = block: t [rows][128] targets, w [rows, stride d] weights and c [128, stride d] GPTQ's C, both from this group
// on, v [128]. Writes e = w - q and u << 1 | P (stride d), and the u16 scales with the start state (stride ng).
template <int RATE>
__device__ void xe_row(const float *__restrict__ t, const float *__restrict__ w, const float *__restrict__ c, const float *__restrict__ v,
                       float *__restrict__ e, unsigned char *__restrict__ codes, unsigned short *__restrict__ scales, unsigned d, unsigned ng, unsigned tries) {
    __shared__ XE S;
    const unsigned r = blockIdx.x, tid = threadIdx.x;
    if (tid < XE_K) {
        S.x[tid] = t[(size_t)r * XE_K + tid];
        S.w[tid] = w[(size_t)r * d + tid];
        S.v[tid] = v[tid];
    }
    __syncthreads();
    if (tid == 0) {
        float a = 0, b = 1e-30f;
        for (int k = 0; k < XE_K; k++) a = __fadd_rn(a, __fmul_rn(__fmul_rn(S.v[k], S.x[k]), S.x[k])), b = __fadd_rn(b, S.v[k]);
        S.rms = __fdiv_rn(__fsqrt_rn(__fdiv_rn(a, b)), RATE == 1 ? 60.19f : RATE == 2 ? 44.13f : 55.78f);
        S.emin = __int_as_float(0x7f800000);
        S.hbest = 0;
    }
    const float sf[3][5] = {{0.9f, 1.0f, 0.85f, 0.92f, 1.08f}, {0.9f, 1.0f, 0.85f, 0.92f, 1.08f}, {0.85f, 0.95f, 1.0f, 0.9f, 0.8f}}; // quant_tcqlo.c's
    for (unsigned f = 0; f < tries; f++) {
        __syncthreads();
        if (tid == 0) { // the f16 with three mantissa bits nearest to the scale
            const __half hh = __float2half_rn(__fmul_rn(S.rms, sf[RATE][f]));
            S.h = (unsigned short)((*(const unsigned short *)&hh + 64) & 0x7F80);
            S.T = __half2float(*(const __half *)&S.h);
        }
        __syncthreads();
        xe_pass<RATE>(S, c, d, tid);
        if (tid == 0 && S.er < S.emin) {
            S.emin = S.er;
            S.hbest = (unsigned short)((S.h >> 7 & 0xFFu) | S.start << 8);
            for (int k = 0; k < XE_K; k++) S.best[k] = S.code[k], S.bq[k] = S.q[k];
        }
    }
    __syncthreads();
    if (tid == 0) scales[(size_t)r * ng] = S.hbest;
    if (tid < XE_K) {
        e[(size_t)r * d + tid] = __fsub_rn(S.w[tid], S.bq[tid]);
        codes[(size_t)r * d + tid] = S.best[tid];
    }
}
