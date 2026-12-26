/* The GPU's clock follows its queue. Measured on an M4: with 1 ms of nothing between two launches the same work takes
 * four times as long; with something under way all the time it stays at the top, whatever the CPU does. A buffer that
 * only waits for an event does not count, nor does work with pauses of half a millisecond. A reply is full of such
 * gaps, so while one is written or a prompt read a thread keeps a small piece of work under way on a queue of its
 * own: one group of 32 threads that counts and touches no memory (about 1 W, and 1 to 5 % of what runs beside it).
 * Each piece ends by itself after some 3 ms and at most two are sent, so nothing outlives the process by more.
 * A step whose missing experts the CPU reads (xgpu.zig) tells more: while the GPU waits for the CPU one piece at a
 * time is sent, while it has work of ours none. In some runs our queue is held up now and then; with a piece of the
 * filler under way that took about 100 ms, without one some 25 (540 words of the real model by turns).
 * Without a beat for FILL_MS the thread sleeps. */
#include <pthread/qos.h>
#include <stdatomic.h>
enum { FILL_MS = 50 };
static const char *fill_src =
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "kernel void k_fill(device uint *out [[buffer(0)]], constant uint &n [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
    "    uint x = i + 1;\n    for (uint k = 0; k < n; k++) x = x * 1664525u + 1013904223u;\n    if (x == 0) out[0] = 1;\n}\n";
static struct {
    pthread_mutex_t mu; pthread_cond_t cv; pthread_t th;
    bool running, dead, off;      /* the thread is there; it failed; stop */
    _Atomic uint64_t beat;        /* CLOCK_MONOTONIC, ns; 0: rest */
    id q, pso, out;
} fill = { .mu = PTHREAD_MUTEX_INITIALIZER, .cv = PTHREAD_COND_INITIALIZER };

static bool fill_ready; /* its queue is there (mu, metal_hal.c) */
static _Atomic uint64_t fill_done; /* pieces that ended */
enum { FILL_TWO, FILL_ONE, FILL_NONE };
static _Atomic int fill_most; /* pieces that may be sent at a time */
uint64_t zinc_mtl_fill_done(void) { return fill_done; }
/* in a step: the GPU has work of ours from now on (true), or waits for the CPU */
void zinc_mtl_fill_hold(bool on) { fill_most = on ? FILL_NONE : FILL_ONE; }

static uint64_t fill_now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
}
static bool fill_encode(id cb, uint32_t n) {
    id e = M0(id, cb, "computeCommandEncoder");
    if (!e) return false;
    M1(void, e, "setComputePipelineState:", id, fill.pso);
    M3(void, e, "setBuffer:offset:atIndex:", id, fill.out, NSUInteger, 0, NSUInteger, 0);
    M3(void, e, "setBytes:length:atIndex:", const void *, &n, NSUInteger, sizeof n, NSUInteger, 1);
    MTLSize one = { 1, 1, 1 }, g = { 32, 1, 1 };
    M2(void, e, "dispatchThreadgroups:threadsPerThreadgroup:", MTLSize, one, MTLSize, g);
    M0(void, e, "endEncoding");
    return true;
}
static id fill_piece(void) { /* committed, retained */
    void *p = pool_push();
    id cb = M0(id, M0(id, fill.q, "commandBuffer"), "retain");
    if (cb && fill_encode(cb, 200000)) M0(void, cb, "commit");
    else if (cb) M0(void, cb, "release"), cb = 0;
    pool_pop(p);
    return cb;
}
static bool fill_make(void) {
    void *p = pool_push();
    id err = 0, lib = M3(id, dev, "newLibraryWithSource:options:error:", id, nsstr(fill_src), id, 0, id *, &err), f = lib ? M1(id, lib, "newFunctionWithName:", id, nsstr("k_fill")) : 0;
    if (f) fill.pso = M2(id, dev, "newComputePipelineStateWithFunction:error:", id, f, id *, &err);
    if (f) M0(void, f, "release");
    if (lib) M0(void, lib, "release");
    fill.q = M0(id, dev, "newCommandQueue"), fill.out = M2(id, dev, "newBufferWithLength:options:", NSUInteger, 16, NSUInteger, 0);
    if (!fill.pso) say_err("filler", err);
    bool ok = fill.pso && fill.q && fill.out;
    pthread_mutex_lock(&mu);
    fill_ready = ok;
    sets_on_fill();
    pthread_mutex_unlock(&mu);
    pool_pop(p);
    return ok;
}
static void *fill_main(void *x) {
    if (getenv("ZINC_DEV_QOS")) pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0); /* (to compare) */
    id a = 0, b = 0; /* the older one, the newer one */
    bool ok = fill_make();
    pthread_mutex_lock(&fill.mu);
    while (ok && !fill.off) {
        uint64_t beat = fill.beat; /* (read before the clock: a beat in between would look like one long ago) */
        if (fill_now() - beat > FILL_MS * 1000000ull) {
            pthread_cond_wait(&fill.cv, &fill.mu);
            continue;
        }
        pthread_mutex_unlock(&fill.mu);
        int most = fill_most;
        if (!a && most == FILL_NONE) {
            usleep(100);
            pthread_mutex_lock(&fill.mu);
            continue;
        }
        if (!a) a = fill_piece();
        if (!b && most == FILL_TWO) b = fill_piece();
        if (a) {
            M0(void, a, "waitUntilCompleted");
            ok = M0(NSUInteger, a, "status") == 4; /* completed */
            M0(void, a, "release");
            fill_done++;
        } else ok = false;
        a = b, b = 0;
        pthread_mutex_lock(&fill.mu);
    }
    fill.dead = !ok; /* (one that failed is not tried again: it only made things faster) */
    pthread_mutex_unlock(&fill.mu);
    if (a) M0(void, a, "waitUntilCompleted"), M0(void, a, "release");
    return x;
}
static void fill_stop(void);
/* work goes on: keep the clock up for FILL_MS more */
static void fill_beat(void) {
    uint64_t now = fill_now(), was = atomic_exchange(&fill.beat, now);
    if (!dev || fill.dead || (fill.running && now - was < FILL_MS * 500000ull)) return; /* (awake for sure) */
    pthread_mutex_lock(&fill.mu);
    if (!fill.running && !fill.off) {
        const char *v = getenv("ZINC_METAL_FILL");
        fill.running = !(v && *v == '0') && pthread_create(&fill.th, 0, fill_main, 0) == 0;
        fill.dead = !fill.running;
        if (fill.running) atexit(fill_stop);
    }
    pthread_cond_signal(&fill.cv);
    pthread_mutex_unlock(&fill.mu);
}
/* at the end of the process: joined, nothing under way */
static void fill_stop(void) {
    pthread_mutex_lock(&fill.mu);
    bool had = fill.running;
    fill.off = true, fill.running = false, fill.beat = 0;
    pthread_cond_signal(&fill.cv);
    pthread_mutex_unlock(&fill.mu);
    if (had) pthread_join(fill.th, 0);
}

static _Atomic bool fill_on;
/* a step or a prompt begins, or ends: between the two everything that is sent is a beat */
void zinc_mtl_fill(bool on) {
    fill_on = on, fill_most = FILL_TWO;
    if (on) fill_beat();
}
