// The Metal HAL's calls (metal_hal.c) on Linux, for `zig build -Dmetal-sim`: every kernel of
// metal/*.metal, compiled as C++ (gen.zig writes kernels.cpp), run on the CPU at the launch.
// A threadgroup's threads are fibers; one runs until it waits at a simdgroup function or a
// barrier. What the device leaves undefined fails here instead: threadgroup arrays start as
// 0xFF bytes and count against the 32 KiB, new buffers are 0xFF and end at a page that faults,
// a barrier must be reached by every thread. ZINC_SIM_ORDER=rev runs threads and groups
// backwards: a kernel that lacks a barrier gives another result.
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include "sim.h"

#if !defined(__x86_64__) || !defined(__linux__)
#error "the Metal simulator is for x86-64 Linux"
#endif

enum { MAX_THREADS = 1024, TG_LIMIT = 32768, STACK = 256 << 10 };
typedef uint64_t DevPtr;

// ---- fibers ----
extern "C" void zsim_switch(void **from, void *to);
asm(R"(
.text
.globl zsim_switch
.type zsim_switch, @function
zsim_switch:
    pushq %rbp
    pushq %rbx
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15
    movq %rsp, (%rdi)
    movq %rsi, %rsp
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %rbx
    popq %rbp
    ret
.size zsim_switch, . - zsim_switch
)");

enum State : unsigned char { RUN, SIMD, BARRIER, DONE };
struct Fiber {
    void *sp;
    State state;
    int site;
};
struct Group { // a simdgroup's last function: the values its lanes brought
    alignas(16) unsigned char in[32][16], out[32][16];
    unsigned mask;
};
static Fiber fib[MAX_THREADS];
static Group grp[MAX_THREADS / 32];
static char *stacks;
static void *main_sp;
static int cur;
static const SimKernel *kern;
static SimCall call;
static unsigned block[3];
static bool rev;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;

static void park(State s, int site) {
    int me = cur;
    fib[me].state = s, fib[me].site = site;
    zsim_switch(&fib[me].sp, main_sp);
}

extern "C" SimOp zsim_simd(const void *v, size_t n, int site) {
    unsigned lane = cur & 31;
    Group *g = &grp[cur >> 5];
    if (n) memcpy(g->in[lane], v, n);
    park(SIMD, site);
    return SimOp{ g->out[0], g->mask, lane };
}

extern "C" void zsim_barrier(int site) { park(BARRIER, site); }

static void body() {
    SimCall c = call;
    unsigned t = (unsigned)cur;
    c.idx[1][0] = t % block[0], c.idx[1][1] = t / block[0] % block[1], c.idx[1][2] = t / block[0] / block[1];
    kern->run(c);
    park(DONE, 0);
    abort();
}

static void resume(int i) {
    cur = i;
    zsim_switch(&main_sp, fib[i].sp);
}

static bool fail(const char *what) {
    fprintf(stderr, "metal sim: %s: %s\n", kern->name, what);
    return false;
}

// Simdgroup g until each of its lanes waits at a barrier or is done.
static void run_simd(int g, int n) {
    int lo = g * 32, hi = lo + 32 < n ? lo + 32 : n;
    for (;;) {
        for (int k = lo; k < hi; k++) {
            int i = rev ? hi - 1 - (k - lo) : k;
            if (fib[i].state == RUN) resume(i);
        }
        // lanes that parted ways: the line further up first, the others wait past the loop or branch
        int site = 0;
        for (int i = lo; i < hi; i++)
            if (fib[i].state == SIMD && (!site || fib[i].site < site)) site = fib[i].site;
        if (!site) return;
        unsigned m = 0;
        for (int i = lo; i < hi; i++)
            if (fib[i].state == SIMD && fib[i].site == site) m |= 1u << (i - lo), fib[i].state = RUN;
        memcpy(grp[g].out, grp[g].in, sizeof grp[g].out);
        grp[g].mask = m;
    }
}

static bool run_group(int n) {
    for (int i = 0; i < n; i++) {
        void **top = (void **)(stacks + (size_t)(i + 1) * STACK) - 1; // body starts as if called: rsp + 8 is a multiple of 16
        *--top = (void *)body;
        for (int r = 0; r < 6; r++) *--top = 0;
        fib[i].sp = top, fib[i].state = RUN;
    }
    int ng = (n + 31) / 32;
    for (;;) {
        for (int g = 0; g < ng; g++) run_simd(rev ? ng - 1 - g : g, n);
        int done = 0;
        for (int i = 0; i < n; i++) done += fib[i].state == DONE;
        if (done == n) return true;
        if (done) return fail("some threads end while others wait at a barrier");
        for (int i = 0; i < n; i++) {
            if (fib[i].site != fib[0].site) return fail("threads wait at different barriers");
            fib[i].state = RUN;
        }
    }
}

// ---- buffers: page-aligned at the end, so a read past one faults ----
struct Buf { uintptr_t base; size_t len; void *map; size_t mapped; };
static Buf *bufs;
static size_t nbufs, capbufs, used;
static bool up;

static bool add_buf(Buf b) {
    if (nbufs == capbufs) {
        capbufs = capbufs ? 2 * capbufs : 256;
        bufs = (Buf *)realloc(bufs, capbufs * sizeof *bufs);
        if (!bufs) abort();
    }
    size_t i = nbufs++;
    while (i > 0 && bufs[i - 1].base > b.base) bufs[i] = bufs[i - 1], i--;
    bufs[i] = b;
    return true;
}
static Buf *find(uintptr_t p) {
    size_t lo = 0, hi = nbufs;
    while (lo < hi) {
        size_t m = (lo + hi) / 2;
        if (bufs[m].base <= p) lo = m + 1;
        else hi = m;
    }
    for (size_t i = lo; i-- > 0;)
        if (p < bufs[i].base + bufs[i].len) return &bufs[i];
    return 0;
}

#include "queue.h"

extern "C" {

bool zinc_mtl_init(int ordinal) {
    if (ordinal != 0) return false;
    pthread_mutex_lock(&mu);
    if (!up) {
        stacks = (char *)mmap(0, (size_t)MAX_THREADS * STACK, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
        const char *o = getenv("ZINC_SIM_ORDER");
        rev = o && !strcmp(o, "rev");
        up = stacks != MAP_FAILED;
    }
    pthread_mutex_unlock(&mu);
    return up;
}
int zinc_mtl_device_count(void) { return zinc_mtl_init(0) ? 1 : 0; }
bool zinc_mtl_set_device(int ordinal) { return up && ordinal == 0; }
void zinc_mtl_shutdown(void) {}

struct DevInfo { // hal.DevInfo
    char name[128];
    uint64_t vram_total, vram_free;
    int cc_major, cc_minor, sm_count, warp_size;
    bool has_int8_dot, has_fp16_mma;
    uint32_t mem_clock_khz, mem_bus_bits;
};
bool zinc_mtl_mem_info(uint64_t *free_, uint64_t *total) {
    *total = (uint64_t)12 << 30;
    *free_ = *total > used ? *total - used : 0;
    return up;
}
bool zinc_mtl_dev_info(DevInfo *o) {
    if (!up) return false;
    memset(o, 0, sizeof *o);
    snprintf(o->name, sizeof o->name, "Metal simulator");
    zinc_mtl_mem_info(&o->vram_free, &o->vram_total);
    o->cc_major = 9, o->warp_size = 32, o->has_int8_dot = o->has_fp16_mma = true;
    return true;
}
void zinc_mtl_limits(uint64_t *max_buffer, bool *unified) {
    *max_buffer = up ? (uint64_t)8 << 30 : 0;
    *unified = up;
}

DevPtr zinc_mtl_buf_alloc(size_t bytes) {
    if (!up || !bytes) return 0;
    size_t pg = 4096, room = (bytes + 15) & ~(size_t)15, n = ((room + pg - 1) & ~(pg - 1)) + pg;
    char *m = (char *)mmap(0, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (m == MAP_FAILED) return 0;
    mprotect(m + n - pg, pg, PROT_NONE);
    uintptr_t p = (uintptr_t)(m + n - pg - room);
    if (bytes <= (size_t)64 << 20) memset((void *)p, 0xFF, room);
    pthread_mutex_lock(&mu);
    add_buf({ p, bytes, m, n });
    used += bytes;
    pthread_mutex_unlock(&mu);
    return p;
}
static void drop(uintptr_t p, bool owned) {
    pthread_mutex_lock(&mu);
    Stream *all[64];
    int ns = 0;
    for (Stream *s = streams; s && ns < 64; s = s->next) all[ns++] = s;
    pthread_mutex_unlock(&mu);
    for (int i = 0; i < ns; i++) send(all[i]), until(all[i], all[i]->queued); // (Metal keeps a buffer while a launch uses it)
    pthread_mutex_lock(&mu);
    size_t j = 0;
    for (size_t i = 0; i < nbufs; i++) {
        if (bufs[i].base == p && (bufs[i].map != 0) == owned) {
            if (owned) munmap(bufs[i].map, bufs[i].mapped), used -= bufs[i].len;
        } else bufs[j++] = bufs[i];
    }
    nbufs = j;
    pthread_mutex_unlock(&mu);
}
void zinc_mtl_buf_free(DevPtr p) {
    if (p) drop(p, true);
}
bool zinc_mtl_buf_upload(DevPtr dst, const void *src, size_t n, void *s) { return sync(st(s)) && (memcpy((void *)dst, src, n), true); }
bool zinc_mtl_buf_download(void *dst, DevPtr src, size_t n, void *s) { return sync(st(s)) && (memcpy(dst, (const void *)src, n), true); }
bool zinc_mtl_buf_copy(DevPtr dst, DevPtr src, size_t n, void *s) {
    pthread_mutex_lock(&mu);
    bool ok = find(dst) && find(src);
    pthread_mutex_unlock(&mu);
    if (ok && async_on) {
        Op *o = op(Op::COPY);
        o->dst = dst, o->src = src, o->n = n, put(st(s), o);
    } else if (ok) memmove((void *)dst, (const void *)src, n);
    return ok;
}
bool zinc_mtl_host_register(void *p, size_t n) {
    if (!up || !n) return false;
    pthread_mutex_lock(&mu);
    add_buf({ (uintptr_t)p, n, 0, 0 });
    pthread_mutex_unlock(&mu);
    return true;
}
void zinc_mtl_host_unregister(void *p) { drop((uintptr_t)p, false); }

size_t zinc_mtl_span(DevPtr p, size_t *before) {
    pthread_mutex_lock(&mu);
    Buf *b = p ? find(p) : 0;
    size_t left = b ? b->len - (*before = p - b->base) : 0;
    pthread_mutex_unlock(&mu);
    return left;
}

struct Ring { void *host_ptr; DevPtr dev_ptr; size_t bytes; };
bool zinc_mtl_host_ring_alloc(size_t bytes, Ring *r) {
    DevPtr p = zinc_mtl_buf_alloc(bytes);
    if (p) *r = { (void *)p, p, bytes };
    return p != 0;
}
void zinc_mtl_host_ring_free(Ring *r) {
    zinc_mtl_buf_free(r->dev_ptr);
    memset(r, 0, sizeof *r);
}

// ---- streams, events and gates: a launch has run when it returns, or as queue.h says ----
void *zinc_mtl_stream_create(void) {
    if (!up) return 0;
    Stream *s = (Stream *)calloc(1, sizeof *s);
    pthread_mutex_lock(&mu);
    s->next = streams, streams = s;
    pthread_mutex_unlock(&mu);
    return s;
}
void zinc_mtl_stream_destroy(void *p) { // (its thread, if it has one, sleeps on: the memory stays)
    if (!p) return;
    Stream *s = (Stream *)p;
    sync(s);
    pthread_mutex_lock(&mu);
    for (Stream **q = &streams; *q; q = &(*q)->next)
        if (*q == s) {
            *q = s->next;
            break;
        }
    pthread_mutex_unlock(&mu);
    if (!s->started) free(s);
}
bool zinc_mtl_stream_sync(void *s) { return up && sync(st(s)); }
void *zinc_mtl_event_create(void) { return calloc(1, sizeof(Event)); }
void zinc_mtl_event_destroy(void *e) { free(e); }
bool zinc_mtl_event_record(void *p, void *sp) {
    if (!p) return false;
    Stream *s = st(sp);
    send(s);
    *(Event *)p = { s, s->sent };
    return true;
}
bool zinc_mtl_event_sync(void *p) {
    Event *e = (Event *)p;
    if (e && e->s) until(e->s, e->at);
    return e && !(e->s && e->s->failed);
}
bool zinc_mtl_stream_wait_event(void *, void *e) { return zinc_mtl_event_sync(e); }
bool zinc_mtl_event_elapsed(void *, void *, float *ms) { return *ms = 0.f, true; }

// what is wired, for the tests; a set at rest is out of the GPU's reach
static int64_t wired[2];
static bool resting;
void *zinc_mtl_wire(void *p, size_t, int set, void *, uint64_t *at) { return __atomic_add_fetch(&wired[set], 1, __ATOMIC_RELAXED), *at = (uint64_t)(uintptr_t)p, p; }
void zinc_mtl_unwire(void *, int set) { __atomic_sub_fetch(&wired[set], 1, __ATOMIC_RELAXED); }
void zinc_mtl_wire_commit(void) {}
void zinc_mtl_wire_facts(uint64_t *o) { memset(o, 0, 10 * sizeof *o); }
void zinc_mtl_prof_most(double *o) { o[0] = o[1] = o[2] = o[3] = 0; }
uint64_t zinc_mtl_wire_named(bool, bool *more, void *) { return *more = false, 0; }
void zinc_mtl_wire_rest(bool rest, void *) { __atomic_store_n(&resting, rest, __ATOMIC_RELEASE); }
int64_t zinc_sim_wired(void) { return __atomic_load_n(&resting, __ATOMIC_ACQUIRE) ? 0 : __atomic_load_n(&wired[1], __ATOMIC_ACQUIRE); }
void zinc_mtl_stream_forget(void *) {}
bool zinc_mtl_eager(void) { return !async_on; }
void *zinc_mtl_gate_create(void) { return calloc(1, sizeof(Gate)); }
void zinc_mtl_gate_destroy(void *g) { free(g); }
void zinc_mtl_gate_signal(void *g, uint64_t v, void *s) {
    if (!async_on) return (void)(((Gate *)g)->v = v);
    Op *o = op(Op::SIGNAL);
    o->gate = (Gate *)g, o->v = v, put(st(s), o);
}
void zinc_mtl_gate_wait(void *g, uint64_t v, void *s) {
    if (!async_on) {
        if (((Gate *)g)->v < v) fprintf(stderr, "metal sim: a gate that nobody opened\n"), abort();
        return;
    }
    Op *o = op(Op::WAIT);
    o->gate = (Gate *)g, o->v = v, put(st(s), o);
}
bool zinc_mtl_gate_sleep(void *g, uint64_t v, uint64_t ms) {
    for (uint64_t t = 0; __atomic_load_n(&((Gate *)g)->v, __ATOMIC_ACQUIRE) < v; t++) {
        if (t >= ms * 50) return false;
        usleep(20);
    }
    return true;
}
uint64_t zinc_mtl_gate_value(void *g) { return __atomic_load_n(&((Gate *)g)->v, __ATOMIC_ACQUIRE); }
void zinc_mtl_gate_set(void *g, uint64_t v) { __atomic_store_n(&((Gate *)g)->v, v, __ATOMIC_RELEASE); }
void zinc_mtl_stream_flush(void *s) { send(st(s)); }
bool zinc_mtl_stream_broken(void *p) {
    Stream *s = st(p);
    pthread_mutex_lock(&s->m);
    bool bad = s->failed;
    pthread_mutex_unlock(&s->m);
    return bad;
}

void zinc_mtl_fill(bool) {}
uint64_t zinc_mtl_fill_done(void) { return 0; }
void zinc_mtl_sync_time(double *o) { memset(o, 0, 9 * sizeof *o); }
void zinc_mtl_fill_hold(bool) {}
void zinc_mtl_prof_set(int) {}
int zinc_mtl_thermal(void) { return 0; }
void zinc_mtl_prof_get(double *out) { memset(out, 0, 9 * sizeof *out); }
bool zinc_mtl_prof_kernel(int, const char **, double *, uint64_t *) { return false; }

// Tests. Every stream is synced before a change of mode.
void zinc_sim_async(bool on) { async_on = on; }
uint64_t zinc_sim_together(void) { return __atomic_load_n(&together, __ATOMIC_ACQUIRE); }
void zinc_mtl_no_barrier(void *s) { st(s)->loose = true; }
// after so many launches; true: the last one asked for has not come yet
bool zinc_sim_fail(int64_t launches, bool rest) { return fail_rest = rest, __atomic_exchange_n(&fail_in, launches, __ATOMIC_ACQ_REL) >= 0; }
bool zinc_sim_refuse(int64_t launches) {
    bool open = refuse_in >= 0;
    return refuse_in = launches, open;
}
// what was put in and did not run yet
uint64_t zinc_sim_open(void) {
    uint64_t n = 0;
    pthread_mutex_lock(&mu);
    for (Stream *s = streams; s; s = s->next) pthread_mutex_lock(&s->m), n += s->queued - s->done, pthread_mutex_unlock(&s->m);
    pthread_mutex_unlock(&mu);
    return n;
}

// ---- kernels ----
void *zinc_mtl_load_source(const char *) { return up ? malloc(1) : 0; }
void zinc_mtl_unload_module(void *m) { free(m); }
void *zinc_mtl_get_func(void *m, const char *name) {
    if (m)
        for (int i = 0; i < sim_n_kernels; i++)
            if (!strcmp(sim_kernels[i].name, name)) return (void *)&sim_kernels[i];
    return 0;
}
int zinc_mtl_param_sizes(void *f, unsigned char *sizes) {
    const SimKernel *k = (const SimKernel *)f;
    if (!k) return -1;
    memcpy(sizes, k->sizes, (size_t)k->n_params);
    return k->n_params;
}

static bool launch(const SimKernel *k, const unsigned *g, const unsigned *b, unsigned smem, void **params) {
    kern = k;
    size_t n = (size_t)b[0] * b[1] * b[2], tg = (size_t)(k->tg_hi - k->tg_lo) + smem;
    static char msg[160];
    if (n == 0 || n > MAX_THREADS) return fail("a threadgroup has 1 to 1024 threads");
    if (tg > TG_LIMIT) return snprintf(msg, sizeof msg, "%zu bytes of threadgroup memory, the device has %d", tg, TG_LIMIT), fail(msg);
    if (k->takes_smem != (smem != 0)) return fail("threadgroup memory at the launch, but not in the kernel, or the other way round");
    alignas(16) static char zeros[4096]; // what a null pointer reads as
    static DevPtr none;
    unsigned nulls = 0;
    void *ps[32];
    memset(zeros, 0, sizeof zeros), none = (DevPtr)zeros;
    for (int i = 0; i < k->n_params; i++) {
        ps[i] = params[i];
        if (!k->is_ptr[i]) continue;
        uintptr_t v = (uintptr_t) * (const DevPtr *)params[i];
        if (!v) nulls |= 1u << i, ps[i] = &none;
        else if (!find(v)) return snprintf(msg, sizeof msg, "parameter %d (%#lx) is not in a GPU buffer", i, (unsigned long)v), fail(msg);
    }
    if (k->nulls) ps[k->n_params] = &nulls;
    alignas(16) static char sh[TG_LIMIT];
    call.params = ps, call.smem = sh;
    for (int i = 0; i < 3; i++) block[i] = call.idx[2][i] = b[i], call.idx[3][i] = g[i];
    size_t total = (size_t)g[0] * g[1] * g[2];
    for (size_t at = 0; at < total; at++) {
        size_t j = rev ? total - 1 - at : at;
        call.idx[0][0] = (unsigned)(j % g[0]), call.idx[0][1] = (unsigned)(j / g[0] % g[1]), call.idx[0][2] = (unsigned)(j / g[0] / g[1]);
        memset(sh, 0xFF, smem);
        if (k->tg_lo) memset(k->tg_lo, 0xFF, (size_t)(k->tg_hi - k->tg_lo));
        if (!run_group((int)n)) return false;
    }
    return true;
}

bool zinc_mtl_launch(void *f, unsigned gx, unsigned gy, unsigned gz, unsigned bx, unsigned by, unsigned bz, unsigned smem, void *sp, void **params) {
    if (!up || !f) return false;
    if (refuse_in >= 0 && --refuse_in == -1) return false;
    const unsigned g[3] = { gx, gy, gz }, b[3] = { bx, by, bz };
    if (async_on) {
        const SimKernel *k = (const SimKernel *)f;
        Stream *s = st(sp);
        Op *o = op(Op::LAUNCH);
        o->k = k, o->smem = smem, o->loose = s->loose, s->loose = false;
        memcpy(o->g, g, sizeof g), memcpy(o->b, b, sizeof b);
        for (int i = 0; i < k->n_params; i++) {
            if (k->sizes[i] > sizeof o->val[i]) abort();
            memcpy(o->val[i], params[i], k->sizes[i]);
        }
        put(s, o);
        if (++s->n >= (s->n_sent ? 128 : 24)) send(s);
        return true;
    }
    pthread_mutex_lock(&mu);
    bool ok = launch((const SimKernel *)f, g, b, smem, params);
    pthread_mutex_unlock(&mu);
    return ok;
}

} // extern "C"
