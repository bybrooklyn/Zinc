// GPTQ's rounding in the 3-bit row trellis format (quant/quant_tcq3r.h) on the card: quant_tcq3r.c's
// zinc_tcq3r_encode, bit for bit (fmaf where it has _mm512_fmadd_ps, mul then add elsewhere). One block takes one
// row's group of 128 columns: four passes without feedback pick the scale, then `tries` scales around it run the 64
// paths that each carry GPTQ's feedback. Start and end states are free. Pair p of states (p, p + 32) leads to states 2p
// and 2p + 1, which take over the pair's two target rows (t4_at, t4_rotr of gptq_tcq4.cuh).

#define T3K 128
#define T3N 256 // threads a block
#define T3B 8 // columns between two updates of the columns after them

// quant_tcq3r.h's levels: -(mag[15 - i] + 0.5), then mag[i - 16] + 0.5
__constant__ const float t3_lv[32] = {-121.5f, -94.5f, -78.5f, -67.5f, -59.5f, -51.5f, -45.5f, -39.5f, -34.5f, -29.5f, -24.5f, -19.5f, -15.5f, -10.5f, -6.5f, -1.5f,
    1.5f, 6.5f, 10.5f, 15.5f, 19.5f, 24.5f, 29.5f, 34.5f, 39.5f, 45.5f, 51.5f, 59.5f, 67.5f, 78.5f, 94.5f, 121.5f};

struct T3 {
    union {
        float left[T3K][64]; // the paths' targets, [column][t4_at(row)]
        struct { // the scale search, 4 scales at once
            float d[4][T3K][8], cost[4][2][64]; // d [column][group]: the squared distance to its nearest level
        } s;
    };
    float cost[2][64], c[T3B][T3K], err[T3B][64], x[T3K], w[T3K], v[T3K];
    unsigned char bt[T3K][32]; // two states a byte: the pick u, bit 2 the predecessor
    unsigned char code[T3K], best[T3K], from[64];
    float T, rms, bsf, er, emin, er4[4];
    unsigned start;
    unsigned short h, hbest;
};

// the group of the branch from state p (the six path bits before the column) with path bit 0; bit 1 flips bit 2
__device__ __forceinline__ int t3_group(int p) { return ((p >> 2) & 1) | (__popc(p & 0x17) & 1) << 1 | (__popc(p & 0x24) & 1) << 2; }

// a group's four levels and the midpoints between them; the nearest to z (in units of the scale) and its number
struct T3Q {
    float l0, l1, l2, l3, m0, m1, m2;
    __device__ __forceinline__ void set(int g) {
        l0 = t3_lv[g], l1 = t3_lv[g + 8], l2 = t3_lv[g + 16], l3 = t3_lv[g + 24];
        m0 = 0.5f * (l0 + l1), m1 = 0.5f * (l1 + l2), m2 = 0.5f * (l2 + l3);
    }
    __device__ __forceinline__ float near(float z, int &u) const {
        const bool a = z > m0, b = z > m1, c = z > m2;
        u = c ? 3 : b ? 2 : a ? 1 : 0;
        return c ? l3 : b ? l2 : a ? l1 : l0;
    }
};

// the f16 with five mantissa bits nearest to s, and the scale it stands for (never 0)
__device__ __forceinline__ unsigned short t3_f16m5(float s) {
    const __half hh = __float2half_rn(s);
    return (unsigned short)((*(const unsigned short *)&hh + 16) & 0x7FE0);
}
__device__ __forceinline__ float t3_scale(unsigned short h) {
    const float T = __half2float(*(const __half *)&h);
    return T == 0 ? 1e-12f : T;
}

// The four passes without feedback: S.er4[g] the least weighted error at scale g. 64 threads a scale.
__device__ void t3_scales(T3 &S, unsigned tid) {
    const float sf[4] = {0.94f, 0.98f, 1.02f, 1.06f};
    const int g = tid >> 6, t = tid & 63;
    const float T = t3_scale(t3_f16m5(S.rms * sf[g])), inv = 1.f / T;
    for (int i = t; i < T3K * 8; i += 64) {
        const int k = i >> 3, a = i & 7;
        T3Q Q;
        Q.set(a);
        int u;
        const float d = S.x[k] - T * Q.near(S.x[k] * inv, u);
        S.s.d[g][k][a] = d * d;
    }
    S.s.cost[g][0][t] = 0.f;
    __syncthreads();
    const int a = t3_group(t & 31);
    for (int k = 0; k < T3K; k++) {
        if (t < 32) {
            const float cp = S.s.cost[g][k & 1][t], cq = S.s.cost[g][k & 1][t + 32], d0 = S.s.d[g][k][a], d1 = S.s.d[g][k][a ^ 4], W = S.v[k];
            const float a0 = fmaf(d0, W, cp), b0 = fmaf(d1, W, cq), a1 = fmaf(d1, W, cp), b1 = fmaf(d0, W, cq);
            S.s.cost[g][~k & 1][2 * t] = b0 < a0 ? b0 : a0;
            S.s.cost[g][~k & 1][2 * t + 1] = b1 < a1 ? b1 : a1;
        }
        __syncthreads();
    }
    if (t == 0) {
        float e = S.s.cost[g][0][0];
        for (int i = 1; i < 64; i++) if (S.s.cost[g][0][i] < e) e = S.s.cost[g][0][i];
        S.er4[g] = e;
    }
    __syncthreads();
}

// One pass with feedback at scale S.T. Thread 0 leaves u << 1 | P in code, the error in S.er and the state before column
// 0 in S.start. Within T3B columns every step updates the block's later columns, and each path takes its errors and its
// row at the block's start along; the columns after the block then get the T3B errors in one go, added in the same order.
__device__ void t3_pass(T3 &S, const float *__restrict__ c, unsigned d, unsigned tid) {
    const float T = S.T, inv = 1.f / T;
    for (int i = tid; i < 64 * T3K; i += T3N) S.left[i >> 6][i & 63] = S.x[i >> 6];
    if (tid < 64) S.cost[0][tid] = 0.f;
    const int p = tid & 31, lane = tid >> 5;
    T3Q Qa, Qb; // state p's groups with path bits 0 and 1; p + 32 has them the other way round
    Qa.set(t3_group(p));
    Qb.set(t3_group(p) ^ 4);
    float cr[T3B * T3K / T3N];
#pragma unroll
    for (int n = 0; n < T3B * T3K / T3N; n++) cr[n] = c[(size_t)(n * 2 + (tid >> 7)) * d + (tid & 127)];
    for (int k0 = 0, rot = 0; k0 < T3K; k0 += T3B) {
        __syncthreads();
#pragma unroll
        for (int n = 0; n < T3B * T3K / T3N; n++) S.c[n * 2 + (tid >> 7)][tid & 127] = cr[n];
        if (tid < 64) S.from[tid] = tid;
        __syncthreads();
        for (int i = 0; i < T3B; i++, rot = rot == 5 ? 0 : rot + 1) {
            const int k = k0 + i, A = t4_at(t4_rotr(p, rot)), B = t4_at(t4_rotr(p + 32, rot));
            const float xa = S.left[k][A], xb = S.left[k][B], cp = S.cost[k & 1][p], cq = S.cost[k & 1][p + 32], W = S.v[k], wk = S.w[k];
            float e[2], nc[2];
            bool m[2];
            int bt = 0, ua[2], ub[2];
            const float la[2] = {Qa.near(xa * inv, ua[0]), Qb.near(xa * inv, ua[1])};
            const float lb[2] = {Qb.near(xb * inv, ub[0]), Qa.near(xb * inv, ub[1])};
#pragma unroll
            for (int o = 0; o < 2; o++) {
                const float qa = T * la[o], qb = T * lb[o], da = xa - qa, db = xb - qb;
                const float ca = fmaf(da * da, W, cp), cb = fmaf(db * db, W, cq);
                m[o] = cb < ca;
                nc[o] = m[o] ? cb : ca;
                e[o] = wk - (m[o] ? qb : qa);
                bt |= (m[o] ? ub[o] | 4 : ua[o]) << (4 * o);
            }
            if (lane == 0) {
                S.cost[~k & 1][2 * p] = nc[0];
                S.cost[~k & 1][2 * p + 1] = nc[1];
                S.bt[k][p] = bt;
            }
            if (lane > i) {
                const float cj = S.c[i][k0 + lane], a = S.left[k0 + lane][A], b = S.left[k0 + lane][B];
                S.left[k0 + lane][A] = fmaf(e[0], cj, m[0] ? b : a);
                S.left[k0 + lane][B] = fmaf(e[1], cj, m[1] ? b : a);
            } else if (lane < i) {
                const float a = S.err[lane][A], b = S.err[lane][B];
                S.err[lane][A] = m[0] ? b : a;
                S.err[lane][B] = m[1] ? b : a;
            } else {
                S.err[i][A] = e[0];
                S.err[i][B] = e[1];
                const unsigned char a = S.from[A], b = S.from[B];
                S.from[A] = m[0] ? b : a;
                S.from[B] = m[1] ? b : a;
            }
            __syncthreads();
        }
        if (k0 + T3B == T3K) break;
        float e0[T3B], e1[T3B];
        const int f0 = S.from[p], f1 = S.from[p + 32];
#pragma unroll
        for (int i = 0; i < T3B; i++) e0[i] = S.err[i][p], e1[i] = S.err[i][p + 32];
#pragma unroll
        for (int n = 0; n < T3B * T3K / T3N; n++) cr[n] = c[(size_t)(k0 + T3B + n * 2 + (tid >> 7)) * d + (tid & 127)];
        for (int j = k0 + T3B + lane; j < T3K; j += T3N / 32) {
            float a = S.left[j][f0], b = S.left[j][f1];
#pragma unroll
            for (int i = 0; i < T3B; i++) {
                const float cj = S.c[i][j];
                a = fmaf(e0[i], cj, a);
                b = fmaf(e1[i], cj, b);
            }
            __syncwarp(); // the whole column is read
            S.left[j][p] = a;
            S.left[j][p + 32] = b;
        }
    }
    if (tid == 0) {
        int s = 0;
        for (int i = 1; i < 64; i++) if (S.cost[0][i] < S.cost[0][s]) s = i;
        S.er = S.cost[0][s];
        for (int k = T3K - 1; k >= 0; k--) {
            const int bt = S.bt[k][s >> 1] >> (4 * (s & 1));
            S.code[k] = (unsigned char)((bt & 3) << 1 | (s & 1));
            s = (s >> 1) + (bt & 4 ? 32 : 0);
        }
        S.start = s;
    }
    __syncthreads();
}

// Row r = block: t [rows][128] targets, w [rows, stride d] weights and c [128, stride d] GPTQ's C, both from this group
// on, v [128]. Writes e = w - q and u << 1 | P (stride d), and the u16 scales with the start state (stride ng).
extern "C" __global__ void __launch_bounds__(T3N) gq_trellis3r(const float *__restrict__ t, const float *__restrict__ w, const float *__restrict__ c, const float *__restrict__ v,
        float *__restrict__ e, unsigned char *__restrict__ codes, unsigned short *__restrict__ scales, unsigned d, unsigned ng, unsigned tries) {
    __shared__ T3 S;
    const unsigned r = blockIdx.x, tid = threadIdx.x;
    if (tid < T3K) {
        S.x[tid] = t[(size_t)r * T3K + tid];
        S.w[tid] = w[(size_t)r * d + tid];
        S.v[tid] = v[tid];
        S.best[tid] = 0;
    }
    __syncthreads();
    if (tid == 0) {
        float a = 0, b = 1e-30f;
        for (int k = 0; k < T3K; k++) a += S.v[k] * S.x[k] * S.x[k], b += S.v[k];
        S.rms = sqrtf(a / b) / 45.24f; // ZINC_TCQ3R_UNIT
    }
    __syncthreads();
    t3_scales(S, tid);
    if (tid == 0) {
        const float sf[4] = {0.94f, 0.98f, 1.02f, 1.06f};
        float best = __int_as_float(0x7f800000), bsf = 1.f;
        for (int i = 0; i < 4; i++) if (S.er4[i] < best) best = S.er4[i], bsf = sf[i];
        S.bsf = bsf;
        S.emin = __int_as_float(0x7f800000);
        S.hbest = 0;
    }
    for (int f = 0; f < (int)tries; f++) {
        __syncthreads();
        if (tid == 0) {
            S.h = t3_f16m5(S.rms * (S.bsf * (1.f + 0.04f * (float)(f - (int)tries / 2))));
            S.T = t3_scale(S.h);
        }
        __syncthreads();
        t3_pass(S, c, d, tid);
        if (tid == 0 && S.er < S.emin) {
            S.emin = S.er;
            // zinc_tcq3r_scale: the start state's bits 0 .. 4 in bits 4 .. 0, bit 5 in bit 15
            unsigned lo = 0;
            for (int j = 0; j < 5; j++) lo |= ((S.start >> j) & 1u) << (4 - j);
            S.hbest = (unsigned short)((S.h & 0x7FE0u) | lo | ((S.start >> 5) & 1u) << 15);
            for (int k = 0; k < T3K; k++) S.best[k] = S.code[k];
        }
    }
    __syncthreads();
    const unsigned short h = S.hbest;
    if (tid == 0) scales[(size_t)r * ng] = h;
    if (tid < T3K) {
        // the level: its group follows from the path bits; those before column 0 are in the scale's u16
        const unsigned short hs = h & 0x7FE0;
        const float T = __half2float(*(const __half *)&hs); // as the file holds it: 0 for a zero row
        const unsigned s0 = h >> 15 | (h & 31u) << 1; // bit j = P[j - 6]
        unsigned p = 0; // bit j = P[tid - 1 - j]
        for (int j = 0; j < 6; j++) {
            const int k = (int)tid - 1 - j;
            p |= (k >= 0 ? S.best[k] & 1u : (s0 >> (6 + k)) & 1u) << j;
        }
        const unsigned cd = S.best[tid];
        const float q = T * t3_lv[(t3_group(p) ^ ((cd & 1u) << 2)) + 8 * (cd >> 1)];
        e[(size_t)r * d + tid] = S.w[tid] - q;
        codes[(size_t)r * d + tid] = (unsigned char)cd;
    }
}
