/* The GPU's clock follows its queue. Measured on an M4: with 1 ms of nothing between two launches the same work takes
 * four times as long; with something under way all the time it stays at the top, whatever the CPU does. A buffer that
 * only waits for an event does not count, nor does work with pauses of half a millisecond. A reply is full of such
 * gaps, so while one is written or a prompt read a thread keeps a small piece of work under way on a queue of its
 * own: one group of 32 threads that counts and touches no memory (about 1 W, and 1 to 5 % of what runs beside it).
 * Each piece ends by itself after some 3 ms and at most two are sent, so nothing outlives the process by more.
 * Without a beat for FILL_MS the thread sleeps. */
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

static _Atomic uint64_t fill_done; /* pieces that ended */
static _Atomic int fill_how;       /* to measure: 1 one sent at a time; 2 also none while `held`; 3 no queue of its own (fill_behind) */
static _Atomic bool fill_held, fill_made;
uint64_t zinc_mtl_fill_done(void) { return fill_done; }
void zinc_mtl_fill_how(int how) { fill_how = how; }
void zinc_mtl_fill_hold(bool on) { fill_held = on; } /* our own queue has work */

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
/* a short piece as the last pass of a command buffer of ours: after its signals, so only the next buffer and the
 * end of the step wait for it, and no second queue has work (a buffer more each time could fill the queue, which
 * then waits for one that waits for the CPU) */
static void fill_behind(id cb) {
    if (fill_how != 3 || !fill_made) return;
    void *p = pool_push();
    fill_encode(cb, 8000); /* some 0.25 ms */
    pool_pop(p);
}
static bool fill_make(void) {
    void *p = pool_push();
    id err = 0, lib = M3(id, dev, "newLibraryWithSource:options:error:", id, nsstr(fill_src), id, 0, id *, &err), f = lib ? M1(id, lib, "newFunctionWithName:", id, nsstr("k_fill")) : 0;
    if (f) fill.pso = M2(id, dev, "newComputePipelineStateWithFunction:error:", id, f, id *, &err);
    if (f) M0(void, f, "release");
    if (lib) M0(void, lib, "release");
    fill.q = M0(id, dev, "newCommandQueue"), fill.out = M2(id, dev, "newBufferWithLength:options:", NSUInteger, 16, NSUInteger, 0);
    if (!fill.pso) say_err("filler", err);
    pool_pop(p);
    return fill.pso && fill.q && fill.out;
}
static void *fill_main(void *x) {
    id a = 0, b = 0; /* the older one, the newer one */
    bool ok = fill_make();
    fill_made = ok;
    pthread_mutex_lock(&fill.mu);
    while (ok && !fill.off) {
        uint64_t beat = fill.beat; /* (read before the clock: a beat in between would look like one long ago) */
        if (fill_now() - beat > FILL_MS * 1000000ull) {
            pthread_cond_wait(&fill.cv, &fill.mu);
            continue;
        }
        pthread_mutex_unlock(&fill.mu);
        int how = fill_how;
        if (!a && (how == 3 || (how == 2 && fill_held))) {
            usleep(how == 3 ? 1000 : 100);
            pthread_mutex_lock(&fill.mu);
            continue;
        }
        if (!a) a = fill_piece();
        if (!b && !how) b = fill_piece();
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
    fill_on = on, fill_held = false;
    if (on) fill_beat();
}
