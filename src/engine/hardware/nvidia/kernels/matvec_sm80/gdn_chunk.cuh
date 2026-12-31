// Linear attention (GDN) over a chunk of the prompt.
// ---- TF32 Tensor Core chunkwise GDN (cc 8.0+): mma.sync.aligned.m16n8k8 ----
// Keeps full f32 exponent range across unbounded S/U/W states and ~21-22 bit mantissa via
// 2-term TF32 split, while reusing sD across W->K and swizzling sS to avoid bank conflicts.

__device__ __forceinline__ float gdnSigm(float x) { return 1.f / (1.f + expf(-x)); }
__device__ __forceinline__ float gdnSilu(float x) { return x / (1.f + expf(-x)); }

__device__ __forceinline__ unsigned toTf32(float x) {
    unsigned r;
    asm("cvt.rna.tf32.f32 %0, %1;" : "=r"(r) : "f"(x));
    return r;
}

__device__ __forceinline__ unsigned toTf32Lo(float x, unsigned hi) {
    float rem = x - __uint_as_float(hi);
    unsigned r;
    asm("cvt.rna.tf32.f32 %0, %1;" : "=r"(r) : "f"(rem));
    return r;
}

__device__ __forceinline__ void mma1688Tf32(float *d, unsigned a0, unsigned a1, unsigned a2, unsigned a3,
                                            unsigned b0, unsigned b1) {
    asm("mma.sync.aligned.m16n8k8.row.col.f32.tf32.tf32.f32 {%0,%1,%2,%3}, {%4,%5,%6,%7}, {%8,%9}, {%0,%1,%2,%3};"
        : "+f"(d[0]), "+f"(d[1]), "+f"(d[2]), "+f"(d[3])
        : "r"(a0), "r"(a1), "r"(a2), "r"(a3), "r"(b0), "r"(b1));
}

template <bool EXACT>
__device__ __forceinline__ void mma1688A(float *d, unsigned a0, unsigned a1, unsigned a2, unsigned a3,
                                         unsigned al0, unsigned al1, unsigned al2, unsigned al3,
                                         float bf0, float bf1) {
    unsigned b0 = toTf32(bf0), b1 = toTf32(bf1);
    mma1688Tf32(d, a0, a1, a2, a3, b0, b1);
    if (EXACT) {
        unsigned bl0 = toTf32Lo(bf0, b0), bl1 = toTf32Lo(bf1, b1);
        mma1688Tf32(d, a0, a1, a2, a3, bl0, bl1);
        mma1688Tf32(d, al0, al1, al2, al3, b0, b1);
    }
}

#define GC80 64

template <bool EXACT>
__device__ __forceinline__ void gdnPrepTc(const float *qkv, unsigned cd, unsigned key_dim, const float *a,
                                          const float *b, const float *a_exp, const float *dt_bias,
                                          float *scr, unsigned rep, unsigned nv, unsigned n) {
    __shared__ __align__(16) float sk[GC80][68];
    __shared__ __align__(16) float sA[GC80][GC80];
    __shared__ float sL[GC80], sB[GC80];
    unsigned h = blockIdx.x, t0 = blockIdx.y * GC80, tid = threadIdx.x, np = gridDim.y * GC80;
    const float *kg = qkv + key_dim + (h / rep) * 128;
    float *W = scr + (size_t)h * np * 128, *U = scr + ((size_t)nv + h) * np * 128;
    if (tid < GC80) {
        unsigned t = t0 + tid;
        float lg = 0.f, bt = 0.f;
        if (t < n) {
            float ax = a[(size_t)t * nv + h] + dt_bias[h];
            lg = -a_exp[h] * (ax > 20.f ? ax : log1pf(__expf(ax)));
            bt = gdnSigm(b[(size_t)t * nv + h]);
        }
        sL[tid] = lg;
        sB[tid] = bt;
    }
    __syncthreads();
    if (tid == 0)
        for (int i = 1; i < GC80; i++) sL[i] += sL[i - 1];
    // Gram K K^T: 8 warps cover 64x64 as 4 row-warps x 2 col-warps (16x32 each, 4 m16n8 tiles)
    unsigned w = tid >> 5, lane = tid & 31, g = lane >> 2, c = lane & 3;
    unsigned wr = w >> 1, wc = w & 1;
    float acc[4][4] = {};
    for (unsigned hf = 0; hf < 2; hf++) {
        __syncthreads();
        for (unsigned e = tid; e < GC80 * 16; e += 256) {
            unsigned t = e >> 4, d = (e & 15) * 4;
            *(float4 *)&sk[t][d] = t0 + t < n ? *(const float4 *)(kg + (size_t)(t0 + t) * cd + hf * 64 + d) : make_float4(0.f, 0.f, 0.f, 0.f);
        }
        __syncthreads();
        if (wc * 32 < (wr + 1) * 16) {
            for (int k = 0; k < 64; k += 8) {
                float af0 = sk[wr * 16 + g][k + c], af1 = sk[wr * 16 + g + 8][k + c];
                float af2 = sk[wr * 16 + g][k + c + 4], af3 = sk[wr * 16 + g + 8][k + c + 4];
                unsigned a0 = toTf32(af0), a1 = toTf32(af1), a2 = toTf32(af2), a3 = toTf32(af3);
                unsigned al0 = EXACT ? toTf32Lo(af0, a0) : 0, al1 = EXACT ? toTf32Lo(af1, a1) : 0;
                unsigned al2 = EXACT ? toTf32Lo(af2, a2) : 0, al3 = EXACT ? toTf32Lo(af3, a3) : 0;
#pragma unroll
                for (int tn = 0; tn < 4; tn++) {
                    unsigned c0 = wc * 32 + tn * 8;
                    if (c0 < (wr + 1) * 16) {
                        mma1688A<EXACT>(acc[tn], a0, a1, a2, a3, al0, al1, al2, al3,
                                        sk[c0 + g][k + c], sk[c0 + g][k + c + 4]);
                    }
                }
            }
        }
    }
#pragma unroll
    for (int tn = 0; tn < 4; tn++) {
#pragma unroll
        for (int e = 0; e < 4; e++) {
            unsigned i = wr * 16 + g + 8 * (e >> 1);
            unsigned j = wc * 32 + tn * 8 + 2 * c + (e & 1);
            sA[i][j] = j < i ? sB[i] * expf(sL[i] - sL[j]) * acc[tn][e] : 0.f;
        }
    }
    __syncthreads();
    float x[GC80];
    const float *src = tid < 128 ? kg + tid : qkv + 2 * key_dim + h * 128 + (tid - 128);
#pragma unroll
    for (int i = 0; i < GC80; i++) x[i] = t0 + i < n ? src[(size_t)(t0 + i) * cd] * sB[i] : 0.f;
    if (tid < 128)
#pragma unroll
        for (int i = 0; i < GC80; i++) x[i] *= expf(sL[i]);
#pragma unroll
    for (int i = 1; i < GC80; i++) {
        float r0 = x[i], r1 = 0.f;
#pragma unroll
        for (int j = 0; j < i; j += 4) {
            float4 a4 = *(const float4 *)&sA[i][j];
            r0 -= a4.x * x[j];
            r1 -= a4.y * x[j + 1];
            r0 -= a4.z * x[j + 2];
            r1 -= a4.w * x[j + 3];
        }
        x[i] = r0 + r1;
    }
    float *dst = tid < 128 ? W + tid : U + (tid - 128);
#pragma unroll
    for (int i = 0; i < GC80; i++) dst[(size_t)(t0 + i) * 128] = x[i];
    if (tid < GC80) scr[(size_t)2 * nv * np * 128 + (size_t)h * np + t0 + tid] = sL[tid];
}

__device__ __forceinline__ void gdnLoad80(float4 *r, const float *src, size_t stride, int valid) {
#pragma unroll
    for (int k = 0; k < 4; k++) {
        unsigned e = threadIdx.x + 256 * k, t = e >> 5, d = (e & 31) * 4;
        r[k] = (int)t < valid ? *(const float4 *)(src + t * stride + d) : make_float4(0.f, 0.f, 0.f, 0.f);
    }
}

__device__ __forceinline__ void gdnPut80(float (*dst)[132], const float4 *r) {
#pragma unroll
    for (int k = 0; k < 4; k++) {
        unsigned e = threadIdx.x + 256 * k;
        *(float4 *)&dst[e >> 5][(e & 31) * 4] = r[k];
    }
}

__device__ __forceinline__ unsigned gdnSsOff(unsigned r, unsigned j) {
    return (r << 5) + (j ^ ((r & 3u) << 3));
}

template <bool EXACT>
__device__ __forceinline__ void gdnStateTc(float *S_all, const float *qkv, unsigned cd, unsigned key_dim,
                                           float *scr, float *o_all, unsigned rep, unsigned nv, unsigned n) {
    __shared__ __align__(16) float sS[128 * 32];
    __shared__ __align__(16) float sX[32][132];
    __shared__ __align__(16) float sD[32][40];
    __shared__ float sL[GC80], sE[GC80];
    unsigned h = blockIdx.x, col = blockIdx.y * 32, tid = threadIdx.x;
    unsigned w = tid >> 5, lane = tid & 31, g = lane >> 2, c = lane & 3;
    unsigned wr = w >> 2, wc = w & 3; // 2x4 warps for 32x32 Q@S and W@S stages
    unsigned nch = (n + GC80 - 1) / GC80, np = nch * GC80;
    const float *W = scr + (size_t)h * np * 128, *Lg = scr + (size_t)2 * nv * np * 128 + (size_t)h * np;
    float *U = scr + ((size_t)nv + h) * np * 128, *S = S_all + (size_t)h * 128 * 128 + col;
    const float *qg = qkv + (h / rep) * 128, *kg = qg + key_dim;
    // Stage schedule per 64-token chunk: 0=Q[0..31], 1=Q[32..63], 2=W[0..31], 3=K[0..31], 4=W[32..63], 5=K[32..63]
    // Keeps U_new * sE in sD across W->K so U is never reloaded from global memory, and coalesces all U and o_all I/O.
    auto load = [&](float4 *r, unsigned st, unsigned t0) {
        unsigned tb = t0 + (st == 1 || st == 4 || st == 5 ? 32 : 0);
        if (st == 2 || st == 4) gdnLoad80(r, W + (size_t)tb * 128, 128, 32);
        else gdnLoad80(r, (st < 2 ? qg : kg) + (size_t)tb * cd, cd, (int)n - (int)tb);
    };
    unsigned dt = tid >> 3, dj4 = (tid & 7) * 4;
#pragma unroll
    for (unsigned r0 = 0; r0 < 128; r0 += 32) {
        unsigned r = r0 + dt;
        *(float4 *)&sS[gdnSsOff(r, dj4)] = *(const float4 *)(S + (size_t)r * 128 + dj4);
    }
    float4 pf[4];
    load(pf, 0, 0);
    float s[4][4];
    for (unsigned ch = 0; ch < nch; ch++) {
        unsigned t0 = ch * GC80;
        __syncthreads();
        if (tid < GC80) sL[tid] = Lg[t0 + tid];
        __syncthreads();
        if (tid < GC80) sE[tid] = expf(sL[GC80 - 1] - sL[tid]);
        for (unsigned st = 0; st < 6; st++) {
            __syncthreads();
            gdnPut80(sX, pf);
            if (st == 2 || st == 4) {
                unsigned tb = st == 4 ? 32u : 0u;
                *(float4 *)&sD[dt][dj4] = *(const float4 *)(U + (size_t)(t0 + tb + dt) * 128 + col + dj4);
            }
            __syncthreads();
            if (st < 5) load(pf, st + 1, t0);
            else if (ch + 1 < nch) load(pf, 0, t0 + GC80);
            if (st != 3 && st != 5) {
                float acc[4] = {};
                for (int k = 0; k < 128; k += 8) {
                    float af0 = sX[wr * 16 + g][k + c], af1 = sX[wr * 16 + g + 8][k + c];
                    float af2 = sX[wr * 16 + g][k + c + 4], af3 = sX[wr * 16 + g + 8][k + c + 4];
                    unsigned a0 = toTf32(af0), a1 = toTf32(af1), a2 = toTf32(af2), a3 = toTf32(af3);
                    unsigned al0 = EXACT ? toTf32Lo(af0, a0) : 0, al1 = EXACT ? toTf32Lo(af1, a1) : 0;
                    unsigned al2 = EXACT ? toTf32Lo(af2, a2) : 0, al3 = EXACT ? toTf32Lo(af3, a3) : 0;
                    mma1688A<EXACT>(acc, a0, a1, a2, a3, al0, al1, al2, al3,
                                    sS[gdnSsOff(k + c, wc * 8 + g)], sS[gdnSsOff(k + c + 4, wc * 8 + g)]);
                }
                unsigned tb = (st == 1 || st == 4) ? 32u : 0u;
                if (st < 2) {
#pragma unroll
                    for (int e = 0; e < 4; e++) {
                        unsigned lt = wr * 16 + g + 8 * (e >> 1);
                        unsigned j = wc * 8 + 2 * c + (e & 1);
                        sD[lt][j] = expf(sL[tb + lt]) * acc[e];
                    }
                    __syncthreads();
                    unsigned t = t0 + tb + dt;
                    if (t < n) *(float4 *)(o_all + (size_t)t * nv * 128 + h * 128 + col + dj4) = *(const float4 *)&sD[dt][dj4];
                } else {
#pragma unroll
                    for (int e = 0; e < 4; e++) {
                        unsigned lt = wr * 16 + g + 8 * (e >> 1);
                        unsigned j = wc * 8 + 2 * c + (e & 1);
                        sD[lt][j] -= acc[e];
                    }
                    __syncthreads();
                    float4 u4 = *(const float4 *)&sD[dt][dj4];
                    *(float4 *)(U + (size_t)(t0 + tb + dt) * 128 + col + dj4) = u4;
                    float se = sE[tb + dt];
                    *(float4 *)&sD[dt][dj4] = make_float4(u4.x * se, u4.y * se, u4.z * se, u4.w * se);
                }
            } else {
                if (st == 3) {
                    float ge = expf(sL[GC80 - 1]);
#pragma unroll
                    for (int tn = 0; tn < 4; tn++)
#pragma unroll
                        for (int e = 0; e < 4; e++) {
                            s[tn][e] = ge * sS[gdnSsOff(w * 16 + g + 8 * (e >> 1), tn * 8 + 2 * c + (e & 1))];
                        }
                }
                for (int k = 0; k < 32; k += 8) {
                    float af0 = sX[k + c][w * 16 + g], af1 = sX[k + c][w * 16 + g + 8];
                    float af2 = sX[k + c + 4][w * 16 + g], af3 = sX[k + c + 4][w * 16 + g + 8];
                    unsigned a0 = toTf32(af0), a1 = toTf32(af1), a2 = toTf32(af2), a3 = toTf32(af3);
                    unsigned al0 = EXACT ? toTf32Lo(af0, a0) : 0, al1 = EXACT ? toTf32Lo(af1, a1) : 0;
                    unsigned al2 = EXACT ? toTf32Lo(af2, a2) : 0, al3 = EXACT ? toTf32Lo(af3, a3) : 0;
#pragma unroll
                    for (int tn = 0; tn < 4; tn++) {
                        mma1688A<EXACT>(s[tn], a0, a1, a2, a3, al0, al1, al2, al3,
                                        sD[k + c][tn * 8 + g], sD[k + c + 4][tn * 8 + g]);
                    }
                }
            }
        }
        __syncthreads();
#pragma unroll
        for (int tn = 0; tn < 4; tn++)
#pragma unroll
            for (int e = 0; e < 4; e++) {
                sS[gdnSsOff(w * 16 + g + 8 * (e >> 1), tn * 8 + 2 * c + (e & 1))] = s[tn][e];
            }
    }
    __syncthreads();
#pragma unroll
    for (unsigned r0 = 0; r0 < 128; r0 += 32) {
        unsigned r = r0 + dt;
        *(float4 *)(S + (size_t)r * 128 + dj4) = *(const float4 *)&sS[gdnSsOff(r, dj4)];
    }
}

template <bool EXACT>
__device__ __forceinline__ void gdnOutTc(const float *qkv, unsigned cd, unsigned key_dim, const float *z,
                                         const float *normw, float *scr, float *o_all, unsigned rep,
                                         unsigned nv, float eps, unsigned gate_silu, unsigned n) {
    __shared__ __align__(16) union {
        struct {
            float sq[GC80][36];
            float sk[GC80][36];
            float sP[GC80][68];
        } p1;
        struct {
            float sD[GC80][72];
            float sP[GC80][68];
        } p2;
        float sO[GC80][132];
    } sm;
    __shared__ float sL[GC80];
    unsigned h = blockIdx.x, t0 = blockIdx.y * GC80, tid = threadIdx.x, np = gridDim.y * GC80;
    const float *U = scr + ((size_t)nv + h) * np * 128, *qg = qkv + (h / rep) * 128, *kg = qg + key_dim;
    if (tid < GC80) sL[tid] = scr[(size_t)2 * nv * np * 128 + (size_t)h * np + t0 + tid];
    unsigned w = tid >> 5, lane = tid & 31, g = lane >> 2, c = lane & 3;
    unsigned wr = w >> 1, wc = w & 1;
    // Phase 1: Q K^T ([64, 128] @ [128, 64]) -> causal decayed sP[64][68]
    float gacc[4][4] = {};
    for (unsigned qd = 0; qd < 4; qd++) {
        __syncthreads();
        for (unsigned e = tid; e < GC80 * 8; e += 256) {
            unsigned t = e >> 3, d = (e & 7) * 4;
            bool in = t0 + t < n;
            *(float4 *)&sm.p1.sq[t][d] = in ? *(const float4 *)(qg + (size_t)(t0 + t) * cd + qd * 32 + d) : make_float4(0.f, 0.f, 0.f, 0.f);
            *(float4 *)&sm.p1.sk[t][d] = in ? *(const float4 *)(kg + (size_t)(t0 + t) * cd + qd * 32 + d) : make_float4(0.f, 0.f, 0.f, 0.f);
        }
        __syncthreads();
        if (wc * 32 < (wr + 1) * 16) {
            for (int k = 0; k < 32; k += 8) {
                float af0 = sm.p1.sq[wr * 16 + g][k + c], af1 = sm.p1.sq[wr * 16 + g + 8][k + c];
                float af2 = sm.p1.sq[wr * 16 + g][k + c + 4], af3 = sm.p1.sq[wr * 16 + g + 8][k + c + 4];
                unsigned a0 = toTf32(af0), a1 = toTf32(af1), a2 = toTf32(af2), a3 = toTf32(af3);
                unsigned al0 = EXACT ? toTf32Lo(af0, a0) : 0, al1 = EXACT ? toTf32Lo(af1, a1) : 0;
                unsigned al2 = EXACT ? toTf32Lo(af2, a2) : 0, al3 = EXACT ? toTf32Lo(af3, a3) : 0;
#pragma unroll
                for (int tn = 0; tn < 4; tn++) {
                    unsigned c0 = wc * 32 + tn * 8;
                    if (c0 < (wr + 1) * 16) {
                        mma1688A<EXACT>(gacc[tn], a0, a1, a2, a3, al0, al1, al2, al3,
                                        sm.p1.sk[c0 + g][k + c], sm.p1.sk[c0 + g][k + c + 4]);
                    }
                }
            }
        }
    }
#pragma unroll
    for (int tn = 0; tn < 4; tn++) {
#pragma unroll
        for (int e = 0; e < 4; e++) {
            unsigned i = wr * 16 + g + 8 * (e >> 1);
            unsigned j = wc * 32 + tn * 8 + 2 * c + (e & 1);
            sm.p1.sP[i][j] = j <= i ? expf(sL[i] - sL[j]) * gacc[tn][e] : 0.f;
        }
    }
    // Phase 2: P Delta ([64, 64] @ [64, 128]) in two 64-column halves
    float oacc[2][4][4] = {};
    unsigned kend = (wr + 1) * 16;
    for (unsigned hf = 0; hf < 2; hf++) {
        __syncthreads();
        for (unsigned e = tid; e < GC80 * 16; e += 256) {
            unsigned j = e >> 4, d = (e & 15) * 4;
            *(float4 *)&sm.p2.sD[j][d] = *(const float4 *)(U + (size_t)(t0 + j) * 128 + hf * 64 + d);
        }
        __syncthreads();
        for (unsigned k = 0; k < kend; k += 8) {
            float af0 = sm.p2.sP[wr * 16 + g][k + c], af1 = sm.p2.sP[wr * 16 + g + 8][k + c];
            float af2 = sm.p2.sP[wr * 16 + g][k + c + 4], af3 = sm.p2.sP[wr * 16 + g + 8][k + c + 4];
            unsigned a0 = toTf32(af0), a1 = toTf32(af1), a2 = toTf32(af2), a3 = toTf32(af3);
            unsigned al0 = EXACT ? toTf32Lo(af0, a0) : 0, al1 = EXACT ? toTf32Lo(af1, a1) : 0;
            unsigned al2 = EXACT ? toTf32Lo(af2, a2) : 0, al3 = EXACT ? toTf32Lo(af3, a3) : 0;
#pragma unroll
            for (int tn = 0; tn < 4; tn++) {
                unsigned c0 = wc * 32 + tn * 8;
                mma1688A<EXACT>(oacc[hf][tn], a0, a1, a2, a3, al0, al1, al2, al3,
                                sm.p2.sD[k + c][c0 + g], sm.p2.sD[k + c + 4][c0 + g]);
            }
        }
    }
    __syncthreads();
#pragma unroll
    for (int hf = 0; hf < 2; hf++)
#pragma unroll
        for (int tn = 0; tn < 4; tn++)
#pragma unroll
            for (int e = 0; e < 4; e++) {
                unsigned row = wr * 16 + g + 8 * (e >> 1);
                unsigned col = hf * 64 + wc * 32 + tn * 8 + 2 * c + (e & 1);
                sm.sO[row][col] = oacc[hf][tn][e];
            }
    __syncthreads();
#pragma unroll
    for (int r = 0; r < 8; r++) {
        unsigned t = t0 + w * 8 + r;
        if (t >= n) break;
        float *orow = o_all + (size_t)t * nv * 128 + h * 128;
        const float *zr = z + (size_t)t * nv * 128 + h * 128;
        float ov[4], ss = 0.f;
#pragma unroll
        for (int m = 0; m < 4; m++) {
            unsigned col = lane + 32 * m;
            ov[m] = sm.sO[w * 8 + r][col] + orow[col];
            ss += ov[m] * ov[m];
        }
        for (int k = 16; k > 0; k >>= 1) ss += __shfl_xor_sync(0xffffffffu, ss, k);
        float inv = rsqrtf(ss / 128.f + eps);
#pragma unroll
        for (int m = 0; m < 4; m++) {
            unsigned col = lane + 32 * m;
            float gate = gate_silu ? gdnSilu(zr[col]) : gdnSigm(zr[col]);
            orow[col] = normw[col] * (ov[m] * inv) * gate;
        }
    }
}

extern "C" __global__ void __launch_bounds__(256, 2) k_gdn_prep_tc80(const float *qkv, unsigned cd, unsigned key_dim, const float *a,
                                                                     const float *b, const float *a_exp, const float *dt_bias,
                                                                     float *scr, unsigned rep, unsigned nv, unsigned n) {
    gdnPrepTc<true>(qkv, cd, key_dim, a, b, a_exp, dt_bias, scr, rep, nv, n);
}

extern "C" __global__ void __launch_bounds__(256, 2) k_gdn_state_tc80(float *S_all, const float *qkv, unsigned cd, unsigned key_dim,
                                                                      float *scr, float *o_all, unsigned rep, unsigned nv, unsigned n) {
    gdnStateTc<true>(S_all, qkv, cd, key_dim, scr, o_all, rep, nv, n);
}

extern "C" __global__ void __launch_bounds__(256, 2) k_gdn_out_tc80(const float *qkv, unsigned cd, unsigned key_dim, const float *z,
                                                                    const float *normw, float *scr, float *o_all, unsigned rep,
                                                                    unsigned nv, float eps, unsigned gate_silu, unsigned n) {
    gdnOutTc<true>(qkv, cd, key_dim, z, normw, scr, o_all, rep, nv, eps, gate_silu, n);
}
