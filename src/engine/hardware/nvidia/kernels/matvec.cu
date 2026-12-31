// y = W x for one token, or Y[t] = W X[t] for a batch. W row-major [rows, cols] in bf16, f16 or f32; x, y f32.
// Rebuild matvec.ptx with `zig build ptx`.
#ifdef ZINC_HIP // hipRTC (hip.zig): AMD, or the portable fallbacks under nvrtc
#include "zinc_hip_compat.h"
#else
#include <cuda_fp16.h>
#define zvsub4 __vsub4
#endif

#if defined(__clang__) && !defined(ZINC_HIP) // the sm_61 build: clang's libdevice lacks __dp4a's body (all uses are signed)
__device__ __forceinline__ int zdp4a(int a, int b, int c) {
    int d;
    asm("dp4a.s32.s32 %0, %1, %2, %3;" : "=r"(d) : "r"(a), "r"(b), "r"(c));
    return d;
}
#define __dp4a zdp4a
#endif
// clang (the sm_61 build) aligns *(int4 *)(sW + i) as sW's char, not as int4: a byte at a
// time unless AL says 16. A uint4 copied memory to memory goes as two 8-byte halves, a zu4
// as one 16-byte load. ZI inlines what clang would call and nvcc inlines (a call keeps the
// caller's arrays on the stack). nvcc vectorizes all of these (mv_spec_test checks sm_61's).
#if defined(__clang__) && !defined(ZINC_HIP)
#define AL(p, n) __builtin_assume_aligned((p), (n))
typedef unsigned zu4 __attribute__((ext_vector_type(4)));
typedef unsigned zu2 __attribute__((ext_vector_type(2)));
#define ZI __attribute__((always_inline))
#else
#define AL(p, n) (p)
typedef uint4 zu4;
typedef uint2 zu2;
#define ZI
#endif
#include "matvec/multiply.cuh"
#include "matvec/trunk_step.cuh"
#include "matvec/int8_multiply.cuh"
#include "mv_spec.cuh"
#include "mm_skinny.cuh"
#include "gdn_tree.cuh"

#include "matvec/gdn_chunk.cuh"
#include "matvec/expert_routing.cuh"
#include "matvec/joined_steps.cuh"
#include "matvec/hyper_connections.cuh"
#include "matvec/shared_expert.cuh"
#include "matvec/gdn_step.cuh"
#include "matvec/prompt_multiply.cuh"
#include "matvec/attention_step.cuh"
#include "matvec/attention_rounds.cuh"
#include "matvec/expert_inputs.cuh"
#include "xexact.cuh"

#include "matvec/streamed_experts.cuh"
#ifndef ZINC_HIP // tensor-core vision tower: NVIDIA only
#include "vision.cu"
#endif

#include "matvec/prompt_attention.cuh"
#include "matvec/dflash.cuh"
#include "dspine2.cuh"
#include "matvec/round_routing.cuh"
#include "matvec/gdn_keep.cuh"
