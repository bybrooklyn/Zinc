#include "../quant/quant_tcqlo.h"
#include "../quant/quant_bp3.h"

/* The arithmetic of gemv_tcq3r_oracle.c: per-64 activation scales, halves summed apart. */
void zinc_gemv_tcqlo_oracle(const ZincTcqloMatrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y) {
    const size_t ng = m->n_groups, tb = zinc_tcqlo_tile_bytes(m->rate);
    for (size_t r = 0; r < m->rows; r++) {
        float acc[2] = {0.0f, 0.0f};
        for (size_t g = 0; g < ng; g++) {
            const size_t ti = (r / 8) * ng + g;
            const uint16_t sc = m->scales[ti * 8 + r % 8];
            const float ws = quarry_f16_to_f32(zinc_tcqlo_scale_f16(sc));
            uint8_t w[128];
            zinc_tcqlo_row(m->rate, m->tiles + ti * tb, sc, r % 8, w);
            for (size_t h = 0; h < 2; h++) {
                int32_t dot = 0;
                for (size_t k = 0; k < 64; k++) dot += (int32_t)w[h * 64 + k] * (int32_t)aq[g * 128 + h * 64 + k];
                acc[h] = acc[h] + (act_scale[2 * g + h] * ws) * ((float)dot - 127.5f * (float)sum_a[2 * g + h]);
            }
        }
        out_y[r] = acc[0] + acc[1];
    }
}

/* the header's inline functions, for Zig */
void zinc_tcqlo_row_codes(int rate, const uint8_t *tile, uint16_t scale, size_t rr, uint8_t *out) { zinc_tcqlo_row(rate, tile, scale, rr, out); }
void zinc_tcqlo_pack_row(int rate, const uint8_t *codes, size_t r, uint8_t *tile) { zinc_tcqlo_pack(rate, codes, r, tile); }
uint16_t zinc_tcqlo_scale_bits(uint16_t h, unsigned state) { return zinc_tcqlo_scale(h, state); }
