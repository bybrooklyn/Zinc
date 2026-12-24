// GPTQ's rounding in the 4-bit trellis file's format on the card: quant/quant_trellis.c's zinc_trellis4_real, bit for
// bit (fmaf where it has _mm512_fmadd_ps, mul then add elsewhere). One block takes one row's group of 128 columns: a
// tail-biting Viterbi over 64 states picks the scale and an end state, then each of the 64 paths carries its own
// targets for the columns still to come. Pair p of states (p, p + 32) leads to states 2p and 2p + 1, which take over
// the pair's two target rows, so state s's row before column k is s rotated right by k in 6 bits.

#define T4K 128
#define T4N 256 // threads a block
#define T4B 8 // columns between two updates of the columns after them

// quant_tcq4.h's table less 128
static constexpr float t4_c[32] = {-127, -104, -88, -76, -66, -58, -50, -44, -38, -33, -27, -22, -17, -12, -7, -2, 2, 7, 12, 17, 22, 27, 33, 38, 44, 50, 58, 66, 76, 88, 104, 127};
__constant__ const float t4_lv[32] = {-127, -104, -88, -76, -66, -58, -50, -44, -38, -33, -27, -22, -17, -12, -7, -2, 2, 7, 12, 17, 22, 27, 33, 38, 44, 50, 58, 66, 76, 88, 104, 127};

struct T4 {
    union {
        float left[T4K][64]; // the paths' targets, [column][t4_at(row)]
        struct { // the scale search, 4 scales at once
            float d[4][T4K][4], cost[4][2][64];
            unsigned char ix[4][T4K][4], bt[4][T4K][32], lv[4][T4K];
        } s;
    };
    float cost[2][64], c[T4B][T4K], err[T4B][64], x[T4K], w[T4K], v[T4K];
    unsigned char bt[T4K][32]; // two states a byte: the level in its subset, bit 3 the predecessor
    unsigned char code[2][T4K];
    float T, er[4];
    int end[4];
    unsigned char from[64];
    unsigned short h[4];
};

__device__ __forceinline__ int t4_sub(int s) { return (2 * (__popc(s & 0x16) & 1) + ((s >> 5) & 1)) & 3; }
__device__ __forceinline__ int t4_rotr(int s, int k) { return ((s >> k) | (s << (6 - k))) & 63; }
// Where row s lies: of two rows in one memory bank (32 of 4 bytes) each is the other's complement. A step's 32 rows
// share one bit, so they are never both read: no lane waits for another.
__device__ __forceinline__ int t4_at(int s) { return s < 32 ? s : 95 - s; }
// The nearest of subset a's 8 levels to z, in units of the scale: its index i, and the level. The values are immediates:
// a table's lanes would read it one after the other.
template <int a> __device__ __forceinline__ float t4_near(float z, int &i) {
    constexpr float l0 = t4_c[a], l1 = t4_c[a + 4], l2 = t4_c[a + 8], l3 = t4_c[a + 12], l4 = t4_c[a + 16], l5 = t4_c[a + 20], l6 = t4_c[a + 24], l7 = t4_c[a + 28];
    constexpr float m0 = 0.5f * (l0 + l1), m1 = 0.5f * (l1 + l2), m2 = 0.5f * (l2 + l3), m3 = 0.5f * (l3 + l4), m4 = 0.5f * (l4 + l5), m5 = 0.5f * (l5 + l6), m6 = 0.5f * (l6 + l7);
    const bool h = z > m3, q = z > (h ? m5 : m1), b = z > (h ? (q ? m6 : m4) : (q ? m2 : m0));
    i = h * 4 + q * 2 + b;
    return h ? (q ? (b ? l7 : l6) : (b ? l5 : l4)) : (q ? (b ? l3 : l2) : (b ? l1 : l0));
}

// End states and errors of the scale search's four passes (quant_tcq4.c's zinc_tcq4_encode without feedback).
__device__ void t4_scales(T4 &S, float rms, unsigned tid) {
    const float sf[4] = {0.94f, 0.98f, 1.02f, 1.06f};
    const int g = tid >> 6, t = tid & 63;
    const __half hh = __float2half_rn(rms * sf[g]);
    const unsigned short h = *(const unsigned short *)&hh;
    const float T = __half2float(hh);
    if (t == 0) S.h[g] = h;
    for (int i = t; i < T4K * 4; i += 64) {
        const int k = i >> 2, a = i & 3;
        float e = 1e30f;
        int b = 0;
        for (int j = 0; j < 8; j++) {
            float z = S.x[k] - T * t4_lv[j * 4 + a];
            z = z * z;
            if (z < e) b = j, e = z;
        }
        S.s.d[g][k][a] = e * S.v[k];
        S.s.ix[g][k][a] = b;
    }
    int end = -1;
    for (int run = 0; run < 2; run++) {
        S.s.cost[g][0][t] = run && t != end ? 1e30f : 0.f;
        __syncthreads();
        for (int k = 0; k < T4K; k++) {
            if (t < 32) {
                const int a = t4_sub(t), b = t4_sub(t + 32);
                const float cp = S.s.cost[g][k & 1][t], cq = S.s.cost[g][k & 1][t + 32];
                int bt = 0;
                for (int o = 0; o < 2; o++) {
                    const float c0 = cp + S.s.d[g][k][(a + 2 * o) & 3], c1 = cq + S.s.d[g][k][(b + 2 * o) & 3];
                    S.s.cost[g][~k & 1][2 * t + o] = c1 < c0 ? c1 : c0;
                    bt |= (c1 < c0) << o;
                }
                S.s.bt[g][k][t] = bt;
            }
            __syncthreads();
        }
        if (run == 0) {
            if (t == 0) {
                int s = 0;
                for (int i = 1; i < 64; i++) if (S.s.cost[g][0][i] < S.s.cost[g][0][s]) s = i;
                S.end[g] = s;
            }
            __syncthreads();
            end = S.end[g];
        }
    }
    if (t == 0) {
        for (int k = T4K - 1, s = end; k >= 0; k--) {
            const int p = (s >> 1) + ((S.s.bt[g][k][s >> 1] >> (s & 1) & 1) ? 32 : 0), a = (t4_sub(p) + (s & 1) * 2) & 3;
            S.s.lv[g][k] = a + 4 * S.s.ix[g][k][a];
            s = p;
        }
        float err = 0;
        for (int k = 0; k < T4K; k++) {
            const float D = S.x[k] - T * t4_lv[S.s.lv[g][k]];
            err = fmaf(D * D, S.v[k], err);
        }
        S.er[g] = err;
    }
    __syncthreads();
}

// One pass with feedback, from and to state st (-1: any). Thread 0 leaves the levels in code, the error in S.er[0] and
// the end state in S.end[0]. Within T4B columns every step updates the block's later columns, and each path takes its
// errors and its row at the block's start along; the columns after the block then get the T4B errors in one go, added
// in the same order.
__device__ void t4_pass(T4 &S, const float *__restrict__ c, unsigned d, int st, unsigned char *code, unsigned tid) {
    const float T = S.T, inv = 1.f / T;
    for (int i = tid; i < 64 * T4K; i += T4N) S.left[i >> 6][i & 63] = S.x[i >> 6];
    if (tid < 64) S.cost[0][tid] = st >= 0 && st != (int)tid ? 1e30f : 0.f;
    const int p = tid & 31, lane = tid >> 5, odd = t4_sub(p) >> 1; // state p's subsets are 0 and 2, p + 32's 1 and 3
    float cr[T4B * T4K / T4N];
#pragma unroll
    for (int n = 0; n < T4B * T4K / T4N; n++) cr[n] = c[(size_t)(n * 2 + (tid >> 7)) * d + (tid & 127)];
    for (int k0 = 0, rot = 0; k0 < T4K; k0 += T4B) {
        __syncthreads();
#pragma unroll
        for (int n = 0; n < T4B * T4K / T4N; n++) S.c[n * 2 + (tid >> 7)][tid & 127] = cr[n];
        if (tid < 64) S.from[tid] = tid;
        __syncthreads();
        for (int i = 0; i < T4B; i++, rot = rot == 5 ? 0 : rot + 1) {
            const int k = k0 + i, A = t4_at(t4_rotr(p, rot)), B = t4_at(t4_rotr(p + 32, rot));
            const float xa = S.left[k][A], xb = S.left[k][B], cp = S.cost[k & 1][p], cq = S.cost[k & 1][p + 32], W = S.v[k], wk = S.w[k];
            float e[2], nc[2];
            bool m[2];
            int bt = 0, ix[4];
            const float l[4] = {t4_near<0>(xa * inv, ix[0]), t4_near<2>(xa * inv, ix[1]), t4_near<1>(xb * inv, ix[2]), t4_near<3>(xb * inv, ix[3])};
#pragma unroll
            for (int o = 0; o < 2; o++) {
                const int u = o ^ odd;
                const float qa = T * (u ? l[1] : l[0]), qb = T * (u ? l[3] : l[2]), da = xa - qa, db = xb - qb;
                const float ca = fmaf(da * da, W, cp), cb = fmaf(db * db, W, cq);
                m[o] = cb < ca;
                nc[o] = m[o] ? cb : ca;
                e[o] = wk - (m[o] ? qb : qa);
                bt |= (m[o] ? (u ? ix[3] : ix[2]) | 8 : (u ? ix[1] : ix[0])) << (4 * o);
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
        if (k0 + T4B == T4K) break;
        float e0[T4B], e1[T4B];
        const int f0 = S.from[p], f1 = S.from[p + 32];
#pragma unroll
        for (int i = 0; i < T4B; i++) e0[i] = S.err[i][p], e1[i] = S.err[i][p + 32];
#pragma unroll
        for (int n = 0; n < T4B * T4K / T4N; n++) cr[n] = c[(size_t)(k0 + T4B + n * 2 + (tid >> 7)) * d + (tid & 127)];
        for (int j = k0 + T4B + lane; j < T4K; j += T4N / 32) {
            float a = S.left[j][f0], b = S.left[j][f1];
#pragma unroll
            for (int i = 0; i < T4B; i++) {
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
        if (st >= 0) s = st;
        S.end[0] = s;
        S.er[0] = S.cost[0][s];
        for (int k = T4K - 1; k >= 0; k--) {
            const int bt = S.bt[k][s >> 1] >> (4 * (s & 1)), q = (s >> 1) + (bt & 8 ? 32 : 0);
            code[k] = ((t4_sub(q) + (s & 1) * 2) & 3) + 4 * (bt & 7);
            s = q;
        }
    }
    __syncthreads();
}

// Row r = block: t [rows][128] targets, w [rows, stride d] weights and c [128, stride d] GPTQ's C, both from this group
// on, v [128]. Writes e = w - q and the table entries (stride d), and the f16 scales (stride ng).
extern "C" __global__ void __launch_bounds__(T4N) gq_trellis4(const float *__restrict__ t, const float *__restrict__ w, const float *__restrict__ c, const float *__restrict__ v,
        float *__restrict__ e, unsigned char *__restrict__ codes, unsigned short *__restrict__ scales, unsigned d, unsigned ng, unsigned tries) {
    __shared__ T4 S;
    const unsigned r = blockIdx.x, tid = threadIdx.x;
    if (tid < T4K) {
        S.x[tid] = t[(size_t)r * T4K + tid];
        S.w[tid] = w[(size_t)r * d + tid];
        S.v[tid] = v[tid];
    }
    __syncthreads();
    if (tid == 0) {
        float a = 0, b = 1e-30f;
        for (int k = 0; k < T4K; k++) a += S.v[k] * S.x[k] * S.x[k], b += S.v[k];
        S.T = sqrtf(a / b) / 41.757f;
    }
    __syncthreads();
    t4_scales(S, S.T, tid);
    if (tid == 0) {
        int g = 0;
        float best = 1e38f;
        unsigned short h = 0;
        for (int i = 0; i < 4; i++) if (S.er[i] < best) best = S.er[i], g = i, h = S.h[i];
        S.T = __half2float(*(const __half *)&h);
        if (S.T == 0) S.T = 1e-12f;
        scales[(size_t)r * ng] = h;
        S.end[1] = S.end[g];
    }
    __syncthreads();
    int st[2] = {S.end[1], -1};
    if (tries > 1) {
        t4_pass(S, c, d, -1, S.code[0], tid);
        st[1] = S.end[0];
    }
    t4_pass(S, c, d, st[0], S.code[0], tid);
    int best = 0;
    if (tries > 1 && st[1] != st[0]) {
        const float er = S.er[0];
        __syncthreads();
        t4_pass(S, c, d, st[1], S.code[1], tid);
        best = S.er[0] < er;
    }
    if (tid < T4K) {
        const float q = t4_lv[S.code[best][tid]];
        e[(size_t)r * d + tid] = S.w[tid] - S.T * q;
        codes[(size_t)r * d + tid] = (unsigned char)(q + 128.f);
    }
}
