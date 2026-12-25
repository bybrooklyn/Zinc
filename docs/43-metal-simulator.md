# 43 — Metal without a Mac: the kernels on the CPU (2026-12-25)

`zig build -Dmetal-sim` on x86-64 Linux builds Zinc with the Metal backend (`hal.metal` is true) and answers
its calls (`zinc_mtl_*`, metal_hal.c on a Mac) from `src/gpu/metal/sim`: every kernel of `src/gpu/metal/*.metal`
compiled as C++ and run on the CPU at its launch. The engine above it is the same code as on a Mac.

    zig build -Dmetal-sim -Dui=off -p zig-out-sim && zig-out-sim/bin/zn metal-check
    ZINC_METAL=1 zig build test-gpu -Dmetal-sim          # the GPU tier on the tiny model
    ZINC_SIM_ORDER=rev ...                               # the same, threads and threadgroups backwards

It is for being right, not for speed: a launch of the real shapes takes milliseconds.

## What it catches

- What the Metal compiler would refuse in types: address spaces are real types (clang's `address_space`), so
  a `device` pointer given to a `threadgroup` parameter, or a plain write to an `atomic_uint`, does not compile.
- Threadgroup arrays start as 0xFF bytes and count against the 32 KiB; new buffers are 0xFF (NaN) and end at a
  page that faults, so a read past one stops the run.
- A barrier that some threads never reach, or two different ones reached at once, is an error.
- A missing barrier: one thread order hides it, the other gives another result. Run both.

How: a thread is a fiber that runs until it waits. A simdgroup function (`simd_sum`, `simd_shuffle`, ...) waits for
the lanes of its 32 that reach the same source line and works on those, as Metal does on the active ones.
`gen.zig` makes the `threadgroup` arrays of a kernel static (one section a kernel) and writes the table of kernels.

## What it cannot say

- Whether Apple's compiler takes the source: it is C++14 with its own library, clang here takes a little more.
- Rounding. The kernels add and multiply in the CPU's order, and division and square root round as IEEE says here.
  On the M4 that held for every kernel checked in December; `zn metal-check` there is the proof.
  `exp` and `log` differ in the last bits (the checks allow for it), and Metal may flush denormals.
- The largest threadgroup a pipeline takes (1024 here; a Mac lowers it for a kernel with many registers).
- Speed, memory pressure, wiring, and two command buffers at once: a launch has ended when the call returns.

## Rules for the .metal files

A `threadgroup` array inside a kernel stands on a line of its own and ends with `;`. Kernels are written
`kernel void NAME(`, end at a `}` in the first column, and take their indices through `IDX`. A function of Metal's
library that is not there yet goes into `sim/metal_stdlib`.
