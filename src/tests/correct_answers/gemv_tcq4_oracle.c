#include "../../model_files/quantization/formats/quant_tcq4.h"
#include "../../model_files/quantization/formats/quant_bp3.h"

/* The arithmetic of gemv_q4_oracle.c: per-64 activation scales, halves summed apart. */
void zinc_gemv_tcq4_oracle(const ZincTcq4Matrix *m, const int8_t *aq, const int32_t *sum_a, const float *act_scale, float *out_y) {
    const size_t ng = m->n_groups;
    for (size_t r = 0; r < m->rows; r++) {
        float acc[2] = {0.0f, 0.0f};
        for (size_t g = 0; g < ng; g++) {
            const size_t ti = (r / 8) * ng + g;
            const float ws = quarry_f16_to_f32(m->scales_f16[ti * 8 + r % 8]);
            uint8_t w[128];
            zinc_tcq4_row(m->tiles + ti * ZINC_TCQ4_TILE_BYTES, r % 8, w);
            for (size_t h = 0; h < 2; h++) {
                int32_t dot = 0;
                for (size_t k = 0; k < 64; k++) dot += (int32_t)w[h * 64 + k] * (int32_t)aq[g * 128 + h * 64 + k];
                acc[h] = acc[h] + (act_scale[2 * g + h] * ws) * ((float)dot - 128.0f * (float)sum_a[2 * g + h]);
            }
        }
        out_y[r] = acc[0] + acc[1];
    }
}

void zinc_tcq4_row_codes(const uint8_t *tile, size_t rr, uint8_t *out) { zinc_tcq4_row(tile, rr, out); }
