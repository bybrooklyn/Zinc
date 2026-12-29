#include "../../model_files/quantization/formats/quant_tcq3r.h"
#include "../../model_files/quantization/formats/quant_bp3.h"

/* The arithmetic of gemv_q4_oracle.c: per-64 activation scales, halves summed apart. */
void zinc_gemv_tcq3r_oracle(const ZincTcq3rMatrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y) {
    const size_t ng = m->n_groups;
    for (size_t r = 0; r < m->rows; r++) {
        float acc[2] = {0.0f, 0.0f};
        for (size_t g = 0; g < ng; g++) {
            const size_t ti = (r / 8) * ng + g;
            const uint16_t sc = m->scales_f16[ti * 8 + r % 8];
            const float ws = quarry_f16_to_f32(sc & 0x7FE0u);
            uint8_t w[128];
            zinc_tcq3r_row(m->tiles + ti * ZINC_TCQ3R_TILE_BYTES, sc, r % 8, w);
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
void zinc_tcq3r_row_codes(const uint8_t *tile, uint16_t scale, size_t rr, uint8_t *out) { zinc_tcq3r_row(tile, scale, rr, out); }
void zinc_tcq3r_pack_row(const uint8_t *codes, size_t r, uint8_t *tile) { zinc_tcq3r_pack(codes, r, tile); }
uint16_t zinc_tcq3r_scale_bits(uint16_t h, unsigned state) { return zinc_tcq3r_scale(h, state); }
