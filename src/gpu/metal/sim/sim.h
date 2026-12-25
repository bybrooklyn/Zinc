// Between the generated kernels.cpp and metal_sim.cpp.
#pragma once
#include <stddef.h>
#include <stdint.h>

struct SimOp { const unsigned char *slots; unsigned mask, lane; }; // a simdgroup function's values, 16 bytes a lane
extern "C" SimOp zsim_simd(const void *v, size_t n, int site);
extern "C" void zsim_barrier(int site);

struct SimCall { void *const *params; void *smem; unsigned idx[4][3]; }; // idx: IDX's four
struct SimKernel {
    const char *name;
    void (*run)(const SimCall &);
    const unsigned char *sizes; // of its buffers and scalars, as the types have them
    const bool *is_ptr;
    int n_params;
    bool takes_smem, nulls; // nulls: a last scalar, bit i set when pointer parameter i is null (common.metal)
    char *tg_lo, *tg_hi; // its threadgroup arrays
};
extern const SimKernel sim_kernels[];
extern const int sim_n_kernels;
