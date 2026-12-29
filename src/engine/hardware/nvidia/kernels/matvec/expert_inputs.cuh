// The experts' inputs, rotated.
// ---- rotated expert inputs (src/qwen4/rot.zig): signs, Walsh-Hadamard, int8 per 64 ----

__device__ __forceinline__ unsigned rotMix(unsigned x) {
    x ^= x >> 16;
    x *= 0x7feb352du;
    x ^= x >> 15;
    x *= 0x846ca68bu;
    x ^= x >> 16;
    return x;
}
__device__ __forceinline__ float rotSign(unsigned seed, unsigned i) { return (rotMix(seed + i * 0x9E3779B9u) & 1u) ? -1.f : 1.f; }

#define ROT_MAX 2048

// s <- H s in shared memory (n a power of two), then int8 per 64 with the scales times k.
__device__ void rotQuant(float *s, unsigned n, signed char *q, float *qs, float k) {
    for (unsigned h = 1; h < n; h <<= 1) {
        __syncthreads();
        for (unsigned j = threadIdx.x; j < n / 2; j += blockDim.x) {
            unsigned i = (j / h) * 2 * h + (j % h);
            float a = s[i], b = s[i + h];
            s[i] = a + b;
            s[i + h] = a - b;
        }
    }
    __syncthreads();
    unsigned lane = threadIdx.x & 31;
    for (unsigned g = threadIdx.x / 32; g < n / 64; g += blockDim.x / 32) {
        float a = s[g * 64 + lane], b = s[g * 64 + 32 + lane];
        float m = fmaxf(fabsf(a), fabsf(b));
        for (int o = 16; o > 0; o >>= 1) m = fmaxf(m, __shfl_xor_sync(0xffffffffu, m, o));
        float inv = m > 0.f ? 127.f / m : 0.f;
        q[g * 64 + lane] = (signed char)__float2int_rn(a * inv);
        q[g * 64 + 32 + lane] = (signed char)__float2int_rn(b * inv);
        if (lane == 0) qs[g] = m / 127.f * k;
    }
}

// k_xc_act with h rotated: one block per hit (grid.x = max hits), I <= ROT_MAX.
extern "C" __global__ void __launch_bounds__(1024) k_xc_act_rot(const float *gu, const unsigned *count, signed char *aq, float *as, unsigned I, unsigned seed) {
    __shared__ float s[ROT_MAX];
    unsigned i = blockIdx.x;
    if (i >= count[0]) return;
    const float *row = gu + (size_t)i * 2 * I;
    for (unsigned j = threadIdx.x; j < I; j += blockDim.x) s[j] = siluf(row[j]) * row[I + j] * rotSign(seed, j);
    rotQuant(s, I, aq + (size_t)i * I, as + (size_t)i * (I / 64), rsqrtf((float)I));
}

// R x as int8 per 64 for n vectors of `cols` (one block each).
extern "C" __global__ void __launch_bounds__(1024) k_rot_quant_xn(const float *x, signed char *xq, float *xs, unsigned cols, unsigned seed) {
    __shared__ float s[ROT_MAX];
    size_t b = blockIdx.x;
    for (unsigned i = threadIdx.x; i < cols; i += blockDim.x) s[i] = x[b * cols + i] * rotSign(seed, i);
    rotQuant(s, cols, xq + b * cols, xs + b * (cols / 64), rsqrtf((float)cols));
}
