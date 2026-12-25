// Launch arguments to a kernel's C++ parameters: buffers by index, then the threadgroup
// memory if it takes any, then IDX's four (the generated file includes this after the kernels).
#pragma once
template <class A> struct SimArg;
template <class T> struct SimArg<device T *> {
    static constexpr int size = 8, smem = 0, ptr = 1;
    static device T *get(const SimCall &c, int i, int) { return (device T *)*(const uintptr_t *)c.params[i]; }
};
template <class T> struct SimArg<constant T &> {
    static constexpr int size = sizeof(T), smem = 0, ptr = 0;
    static constant T &get(const SimCall &c, int i, int) { return *(constant T *)(uintptr_t)c.params[i]; }
};
template <class T> struct SimArg<threadgroup T *> {
    static constexpr int size = 0, smem = 1, ptr = 0;
    static threadgroup T *get(const SimCall &c, int, int) { return (threadgroup T *)(uintptr_t)c.smem; }
};
template <> struct SimArg<uint3> {
    static constexpr int size = 0, smem = 0, ptr = 0;
    static uint3 get(const SimCall &c, int i, int n) {
        const uint *v = c.idx[i - (n - 4)];
        return uint3{ v[0], v[1], v[2] };
    }
};

template <class F, F f> struct SimThunk;
template <class... A, void (*f)(A...)> struct SimThunk<void (*)(A...), f> {
    static constexpr int n = sizeof...(A), smem = (0 + ... + SimArg<A>::smem), params = (0 + ... + (SimArg<A>::size ? 1 : 0));
    static constexpr unsigned char sizes[n] = { SimArg<A>::size... };
    static constexpr bool ptrs[n] = { SimArg<A>::ptr != 0 ... };
    template <class T, T... I> struct Seq { static void go(const SimCall &c) { f(SimArg<A>::get(c, int(I), n)...); } };
    static void run(const SimCall &c) { __make_integer_seq<Seq, int, n>::go(c); }
};
template <class F, F f> constexpr SimKernel sim_kernel(const char *name, bool nulls, char *lo, char *hi) {
    using T = SimThunk<F, f>;
    return { name, T::run, T::sizes, T::ptrs, T::params - (nulls ? 1 : 0), T::smem != 0, nulls, lo, hi };
}
#define SIM_KERNEL(k, nulls) sim_kernel<decltype(&k), &k>(#k, nulls, __start_tg_##k, __stop_tg_##k)
#define SIM_TG(k) extern "C" __attribute__((weak)) char __start_tg_##k[], __stop_tg_##k[];
