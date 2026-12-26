// The second step of the two-step vocabulary head (engine/head2.zig). y [n][V] holds the 4-bit head's scores; the words ids [n][K]
// (ds2_topk's, -1: none) get their int8 row's product with the float x [n][C] instead. rows: the int8 rows in page-locked RAM (rb
// bytes: C codes, then an f16 scale per 64). Grid K / 8 by n, 256 threads; C / 256 codes a thread, C a multiple of 2048.
extern "C" __global__ void __launch_bounds__(256) head2_fix(const float *x, const int *ids, const unsigned char *rows, unsigned rb, unsigned C,
                                                           unsigned V, unsigned K, float *y) {
    const unsigned r = blockIdx.y, t = threadIdx.x, N = C / 2048;
    x += (size_t)r * C;
    for (unsigned j = blockIdx.x * 8; j < min(K, blockIdx.x * 8 + 8); j++) {
        const int id = ids[(size_t)r * K + j];
        float s = 0.f;
        if (id >= 0) {
            const unsigned char *row = rows + (size_t)id * rb;
            const __half *sc = (const __half *)(row + C);
            for (unsigned k = 0; k < N; k++) {
                const unsigned at = (k * 256 + t) * 8;
                const uint2 w = *(const uint2 *)(row + at);
                float p = 0.f;
                for (unsigned i = 0; i < 4; i++)
                    p += x[at + i] * (float)((int)(w.x << (24 - 8 * i)) >> 24) + x[at + 4 + i] * (float)((int)(w.y << (24 - 8 * i)) >> 24);
                s += p * __half2float(sc[at / 64]);
            }
        }
        s = ds2Sum(s);
        if (t == 0 && id >= 0) y[(size_t)r * V + id] = s;
    }
}
