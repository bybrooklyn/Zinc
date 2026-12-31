// The choice of experts for a round of words.

// PLE core for one token (ple.zig core()), one block per stream s (grid = hc), blockDim 1024.
// streams [hc*H]: residual streams, updated in place. key [hc*H]: the token's key, overwritten.
// value [H]: the token's value. key1p, query1p, conv1p [hc*H]: effective norm weights (1+w).
// convw [hc*H*K]: depthwise taps, channel ch's tap k at ch*K+k (tap K-1 is the current frame).
// scratch [hc*H]: working buffer. ring [frames*hc*H]: conv history, frame pos is written.
// pos: the ring frame this token writes (the caller's position before the token). frames: ring
// length in frames. H: hidden size. hc: streams. K: conv taps. dil: conv dilation. eps: rms eps.
// The ring position is not advanced here; the caller does that.
__device__ __forceinline__ void ple_core_impl(float *streams, float *key, const float *value, const float *key1p, const float *query1p, const float *conv1p, const float *convw, float *scratch, float *ring, unsigned pos, unsigned frames, unsigned H, unsigned hc, unsigned K, unsigned dil, float eps) {
    const unsigned s = blockIdx.x;
    const unsigned base = s * H;
    const unsigned H4 = H * hc;
    float ss = 0.f;
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) ss += key[base + i] * key[base + i];
    float inv = 1.0f / sqrtf(blockSum(ss) / (float)H + eps);
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) key[base + i] = key[base + i] * inv * key1p[base + i];

    ss = 0.f;
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) ss += streams[base + i] * streams[base + i];
    inv = 1.0f / sqrtf(blockSum(ss) / (float)H + eps);
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) scratch[base + i] = streams[base + i] * inv * query1p[base + i];

    float d = 0.f;
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) d += key[base + i] * scratch[base + i];
    float gate = blockSum(d) * (1.0f / sqrtf((float)H));
    float mag = sqrtf(fmaxf(fabsf(gate), 1e-6f));
    gate = gate > 0.f ? mag : (gate < 0.f ? -mag : 0.f);
    float sg = 1.0f / (1.0f + expf(-gate));
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) key[base + i] = sg * value[i];

    ss = 0.f;
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) ss += key[base + i] * key[base + i];
    inv = 1.0f / sqrtf(blockSum(ss) / (float)H + eps);
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) scratch[base + i] = key[base + i] * inv * conv1p[base + i];

    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) {
        const unsigned ch = base + i;
        float acc = convw[ch * K + K - 1] * scratch[ch];
        for (unsigned k = 0; k + 1 < K; k++) {
            const unsigned age = (K - 1 - k) * dil;
            const unsigned slot = (pos + frames - age) % frames;
            acc += convw[ch * K + k] * ring[(size_t)slot * H4 + ch];
        }
        const float sil = acc * (1.0f / (1.0f + expf(-acc)));
        streams[ch] += key[ch] + sil;
        ring[(size_t)pos * H4 + ch] = scratch[ch];
    }
}

extern "C" __global__ void __launch_bounds__(1024) k_ple_core(float *streams, float *key, const float *value, const float *key1p, const float *query1p, const float *conv1p, const float *convw, float *scratch, float *ring, unsigned pos, unsigned frames, unsigned H, unsigned hc, unsigned K, unsigned dil, float eps) {
    ple_core_impl(streams, key, value, key1p, query1p, conv1p, convw, scratch, ring, pos, frames, H, hc, K, dil, eps);
}

// Same as k_ple_core, reading ring position from device memory so CUDA graphs stay unbroken.
extern "C" __global__ void __launch_bounds__(1024) k_ple_core_p(float *streams, float *key, const float *value, const float *key1p, const float *query1p, const float *conv1p, const float *convw, float *scratch, float *ring, const unsigned *pos_ptr, unsigned frames, unsigned H, unsigned hc, unsigned K, unsigned dil, float eps) {
    ple_core_impl(streams, key, value, key1p, query1p, conv1p, convw, scratch, ring, pos_ptr[0], frames, H, hc, K, dil, eps);
}

// Batched PLE norms + gated value + conv-in norm for n tokens (prefill_dev.zig).
// Grid (n, hc), block 256: keeps H <= 2048 values in registers (8 floats/thread).
extern "C" __global__ void __launch_bounds__(256) k_ple_norms_n(const float *streams, float *key, const float *value,
                                                                const float *key1p, const float *query1p, const float *conv1p,
                                                                float *cin, unsigned H, unsigned hc, float eps) {
    const unsigned t = blockIdx.x, s = blockIdx.y;
    const size_t H4 = (size_t)H * hc;
    const size_t base = (size_t)t * H4 + (size_t)s * H;
    const size_t woff = (size_t)s * H;
    const size_t voff = (size_t)t * H;
    if (H <= 2048) {
        float kv[8], qv[8];
        float ssk = 0.f, ssq = 0.f;
#pragma unroll
        for (unsigned e = 0; e < 8; e++) {
            unsigned i = threadIdx.x + 256 * e;
            float k = i < H ? key[base + i] : 0.f;
            float q = i < H ? streams[base + i] : 0.f;
            kv[e] = k;
            qv[e] = q;
            ssk += k * k;
            ssq += q * q;
        }
        float inv_k = 1.f / sqrtf(blockSum(ssk) / (float)H + eps);
        float inv_q = 1.f / sqrtf(blockSum(ssq) / (float)H + eps);
        float d = 0.f;
#pragma unroll
        for (unsigned e = 0; e < 8; e++) {
            unsigned i = threadIdx.x + 256 * e;
            if (i < H) d += (kv[e] * inv_k * key1p[woff + i]) * (qv[e] * inv_q * query1p[woff + i]);
        }
        float gate = blockSum(d) * (1.f / sqrtf((float)H));
        float mag = sqrtf(fmaxf(fabsf(gate), 1e-6f));
        gate = gate > 0.f ? mag : (gate < 0.f ? -mag : 0.f);
        float sg = 1.f / (1.f + expf(-gate));
        float ssv = 0.f;
#pragma unroll
        for (unsigned e = 0; e < 8; e++) {
            unsigned i = threadIdx.x + 256 * e;
            float v = i < H ? sg * value[voff + i] : 0.f;
            kv[e] = v;
            if (i < H) key[base + i] = v;
            ssv += v * v;
        }
        float inv_c = 1.f / sqrtf(blockSum(ssv) / (float)H + eps);
#pragma unroll
        for (unsigned e = 0; e < 8; e++) {
            unsigned i = threadIdx.x + 256 * e;
            if (i < H) cin[base + i] = kv[e] * inv_c * conv1p[woff + i];
        }
        return;
    }
    float ssk = 0.f, ssq = 0.f;
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) {
        float k = key[base + i], q = streams[base + i];
        ssk += k * k;
        ssq += q * q;
    }
    float inv_k = 1.f / sqrtf(blockSum(ssk) / (float)H + eps);
    float inv_q = 1.f / sqrtf(blockSum(ssq) / (float)H + eps);
    float d = 0.f;
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x)
        d += (key[base + i] * inv_k * key1p[woff + i]) * (streams[base + i] * inv_q * query1p[woff + i]);
    float gate = blockSum(d) * (1.f / sqrtf((float)H));
    float mag = sqrtf(fmaxf(fabsf(gate), 1e-6f));
    gate = gate > 0.f ? mag : (gate < 0.f ? -mag : 0.f);
    float sg = 1.f / (1.f + expf(-gate));
    float ssv = 0.f;
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) {
        float v = sg * value[voff + i];
        key[base + i] = v;
        ssv += v * v;
    }
    float inv_c = 1.f / sqrtf(blockSum(ssv) / (float)H + eps);
    for (unsigned i = threadIdx.x; i < H; i += blockDim.x) cin[base + i] = key[base + i] * inv_c * conv1p[woff + i];
}

// Batched PLE causal depthwise conv + residual add into streams for n tokens (8 tokens/CTA caches convw in registers).
extern "C" __global__ void __launch_bounds__(256) k_ple_conv_n(float *streams, const float *key, const float *cin,
                                                               const float *convw, const float *ring, unsigned next0,
                                                               unsigned frames, unsigned H4, unsigned K, unsigned dil, unsigned n) {
    const unsigned ch = blockIdx.x * blockDim.x + threadIdx.x;
    if (ch >= H4) return;
    const unsigned t0 = blockIdx.y * 8;
    const unsigned t1 = t0 + 8 < n ? t0 + 8 : n;
    float w[16];
    const float *cw = convw + (size_t)ch * K;
    for (unsigned k = 0; k < K; k++) w[k] = cw[k];
    for (unsigned t = t0; t < t1; t++) {
        const size_t idx = (size_t)t * H4 + ch;
        float acc = w[K - 1] * cin[idx];
        for (unsigned k = 0; k + 1 < K; k++) {
            const unsigned age = (K - 1 - k) * dil;
            const float v = age <= t
                ? cin[(size_t)(t - age) * H4 + ch]
                : ring[(size_t)(((next0 + t) % frames + frames - age) % frames) * H4 + ch];
            acc += w[k] * v;
        }
        streams[idx] += key[idx] + acc * (1.f / (1.f + expf(-acc)));
    }
}

// Advance resident VRAM PLE ring with the last min(n, frames) rows of cin.
// grid = ((H4 + 255) / 256, min(n, frames), 1), block = (256, 1, 1).
extern "C" __global__ void __launch_bounds__(256) k_ple_ring_n(const float *cin, float *ring, unsigned next0,
                                                               unsigned frames, unsigned H4, unsigned n) {
    const unsigned ch = blockIdx.x * blockDim.x + threadIdx.x;
    if (ch >= H4) return;
    const unsigned keep = n < frames ? n : frames;
    const unsigned t = (n - keep) + blockIdx.y;
    const unsigned slot = (next0 + t) % frames;
    ring[(size_t)slot * H4 + ch] = cin[(size_t)t * H4 + ch];
}

// Expand compact BF16 embeddings [n][H] to F32 hc streams [n][hc][H] in VRAM.
extern "C" __global__ void __launch_bounds__(256) k_embed_bf16_expand(const unsigned short *src, float *streams,
                                                                      unsigned H, unsigned hc, unsigned n) {
    const unsigned j = blockIdx.x * blockDim.x + threadIdx.x;
    const unsigned t = blockIdx.y;
    if (j >= H || t >= n) return;
    unsigned u = (unsigned)src[(size_t)t * H + j] << 16;
    float v = __uint_as_float(u);
    float *dst = streams + (size_t)t * hc * H + j;
    for (unsigned s = 0; s < hc; s++) dst[(size_t)s * H] = v;
}

// Expand compact F32 embeddings [n][H] to hc streams [n][hc][H] in VRAM.
extern "C" __global__ void __launch_bounds__(256) k_embed_f32_expand(const float *src, float *streams,
                                                                     unsigned H, unsigned hc, unsigned n) {
    const unsigned j = blockIdx.x * blockDim.x + threadIdx.x;
    const unsigned t = blockIdx.y;
    if (j >= H || t >= n) return;
    float v = src[(size_t)t * H + j];
    float *dst = streams + (size_t)t * hc * H + j;
    for (unsigned s = 0; s < hc; s++) dst[(size_t)s * H] = v;
}

// A round's cached layer routed on the GPU (xround.zig). From k_route_rows' table and weights
// (n rows, table [r (1 + k)], w [r k]) and the layer's cache map (expert -> slot, ~0u: none),
// round_x.tables' bytes: T [r 9] the hit count, then each hit's slot; O [r 9] the routed count
// (weight 0 is skipped), then per routed pair its hit index or 0x80000000 | the CPU's index
// (over all rows, in order); W [r 8] the routed weights; *nm the CPU's count. To mapped host
// memory: plog [n k] expert | routed << 16 | hit << 17, then the n k weights; x ([n][H]) into
// hx if anything missed; last *flag = 1 (all hit) or 2. One block (n <= 32, n k <= 256).
extern "C" __global__ void k_xroute_tab(const unsigned *table, const float *wts, unsigned n, unsigned k, const unsigned *map,
                                        unsigned *T, unsigned *O, float *W, unsigned *nm, unsigned *plog,
                                        const float *x, float *hx, unsigned H, volatile unsigned *flag) {
    __shared__ unsigned fl[256], sl[256], rm[32], rb[33];
    unsigned t = threadIdx.x, P = n * k;
    for (unsigned p = t; p < P; p += blockDim.x) {
        unsigned e = table[(p / k) * (1 + k) + 1 + p % k];
        float w = wts[p];
        unsigned routed = w != 0.f, s = routed ? map[e] : 0xffffffffu;
        unsigned hit = routed && s != 0xffffffffu;
        fl[p] = routed | hit << 1, sl[p] = s;
        plog[p] = e | routed << 16 | hit << 17;
        plog[P + p] = __float_as_uint(w);
    }
    __syncthreads();
    if (t < n) {
        unsigned m = 0;
        for (unsigned j = 0; j < k; j++) m += fl[t * k + j] == 1;
        rm[t] = m;
    }
    __syncthreads();
    if (t == 0) {
        unsigned b = 0;
        for (unsigned r = 0; r < n; r++) rb[r] = b, b += rm[r];
        *nm = rb[32] = b;
    }
    __syncthreads();
    if (t < n) {
        unsigned *Tr = T + t * 9, *Or = O + t * 9;
        float *Wr = W + t * 8;
        for (unsigned i = 0; i < 9; i++) Tr[i] = 0, Or[i] = 0;
        for (unsigned i = 0; i < 8; i++) Wr[i] = 0.f;
        unsigned h = 0, o = 0, m = 0;
        for (unsigned j = 0; j < k; j++) {
            unsigned p = t * k + j, f = fl[p];
            if (!(f & 1)) continue;
            Wr[o] = wts[p];
            if (f & 2) {
                Tr[1 + h] = sl[p];
                Or[1 + o] = h++;
            } else Or[1 + o] = 0x80000000u | (rb[t] + m++);
            o++;
        }
        Tr[0] = h;
        Or[0] = o;
    }
    unsigned miss = rb[32];
    if (miss)
        for (unsigned i = t; i < n * H; i += blockDim.x) hx[i] = x[i];
    __threadfence_system();
    __syncthreads();
    if (t == 0) *flag = miss ? 2 : 1;
}

// Before the sum that reads the CPU's rows (one thread): with misses (*nm) wait for the host's
// *go, at most ns nanoseconds. *late = 1 when the host did not come: what follows is then
// wrong, and the host, which reads late before it uses the round, runs the round again.
extern "C" __global__ void k_xroute_gate(const unsigned *nm, const volatile unsigned *go, volatile unsigned *late, unsigned long long ns) {
    if (!*nm) return;
#if defined(ZINC_HIP) && !defined(__CUDACC_RTC__)
    unsigned long long t0 = wall_clock64() * 10;
#else
    unsigned long long t0, t;
    asm volatile("mov.u64 %0, %%globaltimer;" : "=l"(t0));
#endif
    while (*go == 0) {
#if defined(ZINC_HIP) && !defined(__CUDACC_RTC__)
        unsigned long long t = wall_clock64() * 10;
#else
#if __CUDA_ARCH__ >= 700
        __nanosleep(256);
#endif
        asm volatile("mov.u64 %0, %%globaltimer;" : "=l"(t));
#endif
        if (t - t0 > ns) {
            *late = 1;
            break;
        }
    }
    __threadfence_system();
}

// n_rows int8 head rows (hd codes, then hd/32 f32 scales) to BF16, as int8kv.toBf16Row rounds them.
extern "C" __global__ void __launch_bounds__(256) k_i8_to_bf16(const unsigned char *src, unsigned short *dst,
                                                               unsigned long long n_rows, unsigned hd) {
    unsigned long long idx = (unsigned long long)blockIdx.x * blockDim.x + threadIdx.x;
    unsigned half_hd = hd >> 1;
    if (idx >= n_rows * half_hd) return;
    unsigned long long r = idx / half_hd;
    unsigned j = (unsigned)(idx - r * half_hd) * 2u;
    const unsigned char *row = src + r * (hd + (hd >> 5) * 4);
    const unsigned char *gp = row + hd + (j >> 5) * 4;
    float sc = __uint_as_float((unsigned)gp[0] | ((unsigned)gp[1] << 8) | ((unsigned)gp[2] << 16) | ((unsigned)gp[3] << 24));
    float v0 = (float)(signed char)row[j] * sc;
    float v1 = (float)(signed char)row[j + 1] * sc;
    *(unsigned *)(dst + r * hd + j) = (unsigned)ad_bf16(v0) | ((unsigned)ad_bf16(v1) << 16);
}
