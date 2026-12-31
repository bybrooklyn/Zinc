/* Apple GPU backend: Metal through the Objective-C runtime (dlopen + objc_msgSend, each call
 * cast to its exact prototype), so no SDK headers or frameworks at link time and it builds
 * from Linux. Unified memory: a device pointer is the CPU address of a shared MTLBuffer (or
 * of host memory wrapped without a copy); a launch finds each pointer's buffer and offset.
 * A stream is a command queue with one open command buffer and compute encoder. */
#if defined(__APPLE__)
#include <dlfcn.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include "operating_systems/zn_log.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

typedef void *id;
typedef void *SEL;
typedef unsigned long NSUInteger;
typedef struct { NSUInteger w, h, d; } MTLSize;
typedef uint64_t DevPtr;

static void *msg; /* objc_msgSend */
static SEL (*sel_)(const char *);
static id (*cls_)(const char *);
static void *(*pool_push)(void);
static void (*pool_pop)(void *);

/* a call site looks its selector up once (a launch makes about twenty calls) */
#define S(n) ({ static SEL s_; if (!s_) s_ = sel_(n); s_; })
#define M0(R, o, n) ((R(*)(id, SEL))msg)((id)(o), S(n))
#define M1(R, o, n, T1, a) ((R(*)(id, SEL, T1))msg)((id)(o), S(n), a)
#define M2(R, o, n, T1, a, T2, b) ((R(*)(id, SEL, T1, T2))msg)((id)(o), S(n), a, b)
#define M3(R, o, n, T1, a, T2, b, T3, c) ((R(*)(id, SEL, T1, T2, T3))msg)((id)(o), S(n), a, b, c)
#define M4(R, o, n, T1, a, T2, b, T3, c, T4, d) ((R(*)(id, SEL, T1, T2, T3, T4))msg)((id)(o), S(n), a, b, c, d)
#define M5(R, o, n, T1, a, T2, b, T3, c, T4, d, T5, e) ((R(*)(id, SEL, T1, T2, T3, T4, T5))msg)((id)(o), S(n), a, b, c, d, e)

static id dev, zero_buf; /* zero_buf: bound for a null pointer (the kernel knows from NULLS, common.metal) */
static NSUInteger max_buf, max_smem;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;

static id nsstr(const char *s) { return M1(id, cls_("NSString"), "stringWithUTF8String:", const char *, s); }
static const char *cstr(id s) { return s ? M0(const char *, s, "UTF8String") : ""; }
static void say_err(const char *what, id err) {
    zn_errf("zn: Metal %s: %s\n", what, err ? cstr(M0(id, err, "localizedDescription")) : "(no detail)");
}

/* ---- buffers: sorted by base; a pointer resolves to the last base at or below it ---- */
typedef struct { uintptr_t base; size_t len; id buf; uintptr_t tag; bool owned, wired; } Buf;
static Buf *bufs;
static size_t nbufs, capbufs;

static bool add_buf(uintptr_t base, size_t len, id buf, uintptr_t tag, bool owned) {
    if (nbufs == capbufs) {
        size_t cap = capbufs ? 2 * capbufs : 64;
        Buf *nb = realloc(bufs, cap * sizeof *bufs);
        if (!nb) return false; /* the old array stays valid */
        bufs = nb, capbufs = cap;
    }
    size_t i = nbufs;
    while (i > 0 && bufs[i - 1].base > base) bufs[i] = bufs[i - 1], i--;
    bufs[i] = (Buf){ base, len, buf, tag, owned, false };
    nbufs++;
    return true;
}

static bool find(uintptr_t p, id *buf, size_t *off) {
    size_t lo = 0, hi = nbufs;
    while (lo < hi) { /* first base > p */
        size_t m = (lo + hi) / 2;
        if (bufs[m].base <= p) lo = m + 1; else hi = m;
    }
    for (size_t i = lo; i-- > 0;) /* overlapping wraps: the nearest base that contains p */
        if (p < bufs[i].base + bufs[i].len) {
            *buf = bufs[i].buf, *off = p - bufs[i].base;
            return true;
        }
    return false;
}

/* bytes from p to the end of its buffer (0: in none); *before: from the buffer's start to p */
size_t zinc_mtl_span(DevPtr p, size_t *before) {
    size_t left = 0;
    pthread_mutex_lock(&mu);
    for (size_t i = nbufs; p && i-- > 0;)
        if (bufs[i].base <= p && p < bufs[i].base + bufs[i].len) {
            *before = p - bufs[i].base, left = bufs[i].len - *before;
            break;
        }
    pthread_mutex_unlock(&mu);
    return left;
}

static id rset[2]; /* zinc_mtl_wire */
static uint64_t set_commits, set_at[3];
static bool resting; /* set 1 is off its queue */
static void sets_on_fill(void);
static uint64_t named; /* bytes of bufs in set 1 that lie in host memory (the trunk, in its file) */
static void drop_where(uintptr_t key, bool by_tag) {
    size_t j = 0;
    bool out = false;
    for (size_t i = 0; i < nbufs; i++) {
        if ((by_tag ? bufs[i].tag : bufs[i].base) == key && (by_tag || bufs[i].owned)) {
            if (bufs[i].wired) M1(void, rset[1], "removeAllocation:", id, bufs[i].buf), named -= bufs[i].owned ? 0 : bufs[i].len, out = true;
            M0(void, bufs[i].buf, "release");
        } else bufs[j++] = bufs[i];
    }
    nbufs = j;
    if (out) M0(void, rset[1], "commit"); /* before the memory goes */
}

/* ---- streams ---- */
enum { MAXP = 24 };
enum { IN_FLIGHT = 32 }; /* command buffers sent and not looked at yet (a queue takes 64) */
typedef struct Stream { id q, cb, enc, last, sent[IN_FLIGHT]; void *what[IN_FLIGHT], *now; int n, n_sent; bool failed, polled, loose, first; id end; uint64_t want; struct Stream *next; } Stream;
static Stream *def, *streams;

static Stream *st(void *s) { return s ? (Stream *)s : def; }

static void end_enc(Stream *s) {
    if (s->enc) {
        M0(void, s->enc, "endEncoding");
        M0(void, s->enc, "release");
        s->enc = 0;
    }
}

/* ---- ZINC_METAL_PROF (engine/hardware/apple/metal_prof.zig): where a token's time goes. 2: a command buffer a launch, so that
 * each kernel has a time of its own (slower, and without the overlap of small ones) ---- */
enum { P_BUSY, P_GAP, P_LONGEST, P_DRIVER, P_ENCODE, P_COMMIT, P_WAIT, P_BUFFERS, P_LAUNCHES, P_N };
static double prof[P_N], prof_end; /* seconds, then counts */
static int prof_on;
static double secs(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + 1e-9 * (double)t.tv_nsec;
}
typedef struct { id pso; int n; unsigned char size[MAXP]; bool ptr[MAXP], nulls; char name[40]; double gpu; uint64_t runs; } Func;
static Func *funcs[256];
static int n_funcs;
static double most[4]; /* zinc_mtl_prof_most */
static void prof_cb(id cb, Func *f) { /* oldest first */
    double a = M0(double, cb, "GPUStartTime"), b = M0(double, cb, "GPUEndTime");
    double gap = prof_end > 0 ? a - prof_end : 0;
    if (b <= 0) return;
    prof[P_BUFFERS]++;
    prof[P_BUSY] += b - (gap < 0 ? prof_end : a);
    if (gap > 0) prof[P_GAP] += gap;
    if (gap > prof[P_LONGEST]) prof[P_LONGEST] = gap;
    prof[P_DRIVER] += M0(double, cb, "kernelEndTime") - M0(double, cb, "kernelStartTime");
    if (b > prof_end) prof_end = b;
    if (f) f->gpu += b - a, f->runs++;
    if (b - a > most[3]) {
        double k0 = M0(double, cb, "kernelStartTime"), k1 = M0(double, cb, "kernelEndTime");
        most[0] = prof[P_BUFFERS], most[1] = k1 - k0, most[2] = a - k1, most[3] = b - a;
    }
}
/* the longest command buffer since the last call: which one (since the start), the driver's seconds, from there to
 * its start, on the GPU */
void zinc_mtl_prof_most(double *out) { memcpy(out, most, sizeof most), memset(most, 0, sizeof most); }
void zinc_mtl_prof_set(int on) { prof_on = on; }
/* macOS's word for heat: 0 fine, 1 fair, 2 serious, 3 critical (it slows the machine from 1 or 2 on) */
int zinc_mtl_thermal(void) { return dev ? (int)M0(long, M0(id, cls_("NSProcessInfo"), "processInfo"), "thermalState") : 0; }
void zinc_mtl_prof_get(double *out) {
    memcpy(out, prof, sizeof prof);
    prof[P_LONGEST] = 0;
}
bool zinc_mtl_prof_kernel(int i, const char **name, double *s, uint64_t *runs) {
    if (i >= n_funcs) return false;
    *name = funcs[i]->name, *s = funcs[i]->gpu, *runs = funcs[i]->runs;
    return true;
}

/* For engine/speculative_decoding/checking/round_log.zig, since the last question, in seconds: waits until a stream was empty, all and the longest; of
 * that one how long after the GPU's end we went on, and how long its last command buffer ran; the longest time between
 * the end of a command buffer and the start of the next on the GPU's clock, and which one came after it; the longest
 * command buffer, and which; how many there were. */
enum { Y_ALL, Y_LONGEST, Y_LATE, Y_RAN, Y_GAP, Y_GAP_AT, Y_CB, Y_CB_AT, Y_CBS, Y_N };
static double sync_s[Y_N], cb_end;
void zinc_mtl_sync_time(double *out) { memcpy(out, sync_s, sizeof sync_s), memset(sync_s, 0, sizeof sync_s), cb_end = 0; }
static void cb_times(id cb) {
    double a = M0(double, cb, "GPUStartTime"), b = M0(double, cb, "GPUEndTime");
    if (a <= 0 || b <= 0) return;
    if (cb_end > 0 && a - cb_end > sync_s[Y_GAP]) sync_s[Y_GAP] = a - cb_end, sync_s[Y_GAP_AT] = sync_s[Y_CBS];
    if (b - a > sync_s[Y_CB]) sync_s[Y_CB] = b - a, sync_s[Y_CB_AT] = sync_s[Y_CBS];
    sync_s[Y_CBS]++, cb_end = b;
}
static double gpu_clock(void) { /* the one of GPUEndTime */
    struct timespec t;
    clock_gettime(CLOCK_UPTIME_RAW, &t);
    return (double)t.tv_sec + 1e-9 * (double)t.tv_nsec;
}

static bool wait_cb(id cb) {
    if (!cb) return true;
    double t = prof_on ? secs() : 0;
    M0(void, cb, "waitUntilCompleted");
    if (prof_on) prof[P_WAIT] += secs() - t;
    if (M0(NSUInteger, cb, "status") == 5) { /* MTLCommandBufferStatusError */
        say_err("command buffer failed", M0(id, cb, "error"));
        return false;
    }
    return true;
}

/* wait for the k oldest sent: one that failed (out of memory, a timeout) fails the next sync,
 * even when the ones after it ran */
static void reap(Stream *s, int k) {
    for (int i = 0; i < k; i++) {
        /* (polled: all of them have run, though macOS may not have said so yet) */
        if (!s->polled || M0(NSUInteger, s->sent[i], "status") >= 4) {
            if (!wait_cb(s->sent[i])) s->failed = true;
            cb_times(s->sent[i]);
            if (prof_on) prof_cb(s->sent[i], s->what[i]);
        }
        M0(void, s->sent[i], "release");
    }
    s->n_sent -= k;
    memmove(s->sent, s->sent + k, (size_t)s->n_sent * sizeof *s->sent);
    memmove(s->what, s->what + k, (size_t)s->n_sent * sizeof *s->what);
}

#include "metal_fill.h"

/* commit the open command buffer (no wait); it becomes s->last */
static void flush(Stream *s) {
    end_enc(s);
    if (!s->cb) return;
    double t = prof_on ? secs() : 0;
    M0(void, s->cb, "commit");
    if (fill_on) fill_beat();
    if (prof_on) prof[P_COMMIT] += secs() - t;
    if (s->n_sent == IN_FLIGHT) reap(s, IN_FLIGHT / 2);
    s->what[s->n_sent] = s->now, s->now = 0;
    s->sent[s->n_sent++] = s->cb;
    if (s->last) M0(void, s->last, "release");
    s->last = M0(id, s->cb, "retain"), s->cb = 0, s->n = 0;
}

static id open_cb(Stream *s) {
    if (!s->cb) {
        void *p = pool_push();
        s->cb = M0(id, M0(id, s->q, "commandBuffer"), "retain");
        pool_pop(p);
    }
    return s->cb;
}

/* Launches that do not need each other run side by side (gpu.zig marks them, noBarrier): an encoder that starts all
 * at once, and a barrier before each launch without the mark. ZINC_DEV_APART=0, to compare: one after another. */
static bool apart(void) {
    static int on = -1;
    if (on < 0) {
        const char *v = getenv("ZINC_DEV_APART");
        on = !(v && *v == '0');
    }
    return on;
}
void zinc_mtl_no_barrier(void *sp) { st(sp)->loose = true; }

static id compute(Stream *s) {
    if (!s->enc) {
        void *p = pool_push();
        id cb = open_cb(s);
        s->enc = M0(id, apart() ? M1(id, cb, "computeCommandEncoderWithDispatchType:", NSUInteger, 1) : M0(id, cb, "computeCommandEncoder"), "retain");
        s->first = true;
        pool_pop(p);
    }
    return s->enc;
}

/* ZINC_DEV_POLL=1, to compare: the end of what was sent is seen in an event the GPU writes: polled for POLL_S, about
 * the usual wait, then asleep on it. False: it failed or took too long, wait for the command buffers as usual. */
#define POLL_S 8e-3
static bool poll_end(Stream *s) {
    static int on = -1;
    if (on < 0) on = getenv("ZINC_DEV_POLL") != 0;
    if (!on || (!s->cb && s->n_sent == 0)) return false;
    if (!s->end && !(s->end = M0(id, dev, "newSharedEvent"))) return false;
    end_enc(s);
    M2(void, open_cb(s), "encodeSignalEvent:value:", id, s->end, uint64_t, ++s->want);
    flush(s);
    for (double t = secs(); secs() - t < POLL_S;) {
        for (int i = 0; i < 64; i++) {
            if (M0(uint64_t, s->end, "signaledValue") >= s->want) return true;
#if defined(__aarch64__)
            __asm__ volatile("isb");
#endif
        }
    }
    for (int i = 0; i < 20 && M0(NSUInteger, s->last, "status") < 4; i++)
        if (M2(bool, s->end, "waitUntilSignaledValue:timeoutMS:", uint64_t, s->want, uint64_t, 20)) return true;
    return false;
}
bool zinc_mtl_stream_sync(void *sp) {
    if (!dev) return false;
    Stream *s = st(sp);
    flush(s);
    double t = secs();
    s->polled = poll_end(s);
    reap(s, s->n_sent);
    s->polled = false;
    t = secs() - t, sync_s[Y_ALL] += t;
    if (t > sync_s[Y_LONGEST]) {
        double end = s->last ? M0(double, s->last, "GPUEndTime") : 0;
        sync_s[Y_LONGEST] = t, sync_s[Y_LATE] = end > 0 ? gpu_clock() - end : 0, sync_s[Y_RAN] = end > 0 ? end - M0(double, s->last, "GPUStartTime") : 0;
    }
    bool ok = !s->failed;
    s->failed = false;
    return ok;
}

void *zinc_mtl_stream_create(void) {
    if (!dev) return 0;
    Stream *s = calloc(1, sizeof *s);
    if (!s) return 0;
    s->q = M0(id, dev, "newCommandQueue");
    if (!s->q) return free(s), (void *)0;
    pthread_mutex_lock(&mu);
    s->next = streams, streams = s;
    pthread_mutex_unlock(&mu);
    return s;
}

void zinc_mtl_stream_destroy(void *sp) {
    Stream *s = sp;
    if (!s || s == def) return;
    zinc_mtl_stream_sync(s);
    pthread_mutex_lock(&mu);
    for (Stream **p = &streams; *p; p = &(*p)->next)
        if (*p == s) {
            *p = s->next;
            break;
        }
    pthread_mutex_unlock(&mu);
    if (s->last) M0(void, s->last, "release");
    if (s->end) M0(void, s->end, "release");
    M0(void, s->q, "release");
    free(s);
}

/* ---- device ---- */
bool zinc_mtl_init(int ordinal) {
    if (dev) return ordinal == 0;
    void *objc = dlopen("/usr/lib/libobjc.A.dylib", RTLD_NOW);
    void *mtl = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_NOW);
    dlopen("/System/Library/Frameworks/Foundation.framework/Foundation", RTLD_NOW);
    dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW); /* CLI tools need it for a device */
    if (!objc || !mtl || ordinal != 0) return false;
    msg = dlsym(objc, "objc_msgSend");
    sel_ = (SEL(*)(const char *))dlsym(objc, "sel_registerName");
    cls_ = (id(*)(const char *))dlsym(objc, "objc_getClass");
    pool_push = (void *(*)(void))dlsym(objc, "objc_autoreleasePoolPush");
    pool_pop = (void (*)(void *))dlsym(objc, "objc_autoreleasePoolPop");
    id (*create)(void) = (id(*)(void))dlsym(mtl, "MTLCreateSystemDefaultDevice");
    if (!msg || !sel_ || !cls_ || !pool_push || !pool_pop || !create) return false;
    dev = create();
    if (!dev) return false;
    max_buf = M0(NSUInteger, dev, "maxBufferLength");
    max_smem = M0(NSUInteger, dev, "maxThreadgroupMemoryLength");
    zero_buf = M2(id, dev, "newBufferWithLength:options:", NSUInteger, 256, NSUInteger, 0);
    def = zinc_mtl_stream_create();
    return true;
}

int zinc_mtl_device_count(void) { return zinc_mtl_init(0) ? 1 : 0; }
bool zinc_mtl_set_device(int ordinal) { return dev && ordinal == 0; }
void zinc_mtl_shutdown(void) {} /* the device lives as long as the process */

typedef struct {
    char name[128];
    uint64_t vram_total, vram_free;
    int cc_major, cc_minor, sm_count, warp_size;
    bool has_int8_dot, has_fp16_mma;
    uint32_t mem_clock_khz, mem_bus_bits; /* 0: unknown */
} DevInfo;

bool zinc_mtl_mem_info(uint64_t *free_, uint64_t *total) {
    if (!dev) return false;
    uint64_t t = M0(uint64_t, dev, "recommendedMaxWorkingSetSize"), used = M0(NSUInteger, dev, "currentAllocatedSize");
    *total = t, *free_ = t > used ? t - used : 0;
    return true;
}

bool zinc_mtl_dev_info(DevInfo *o) {
    if (!dev) return false;
    memset(o, 0, sizeof *o);
    void *p = pool_push();
    snprintf(o->name, sizeof o->name, "%s", cstr(M0(id, dev, "name")));
    pool_pop(p);
    zinc_mtl_mem_info(&o->vram_free, &o->vram_total);
    for (int f = 1012; f >= 1001; f--) /* MTLGPUFamilyApple1 + n */
        if (M1(bool, dev, "supportsFamily:", NSUInteger, (NSUInteger)f)) {
            o->cc_major = f - 1000;
            break;
        }
    o->warp_size = 32, o->has_int8_dot = true, o->has_fp16_mma = o->cc_major >= 7;
    return true;
}

/* largest buffer, unified memory (0/1) */
void zinc_mtl_limits(uint64_t *max_buffer, bool *unified) {
    *max_buffer = dev ? max_buf : 0;
    *unified = dev && M0(bool, dev, "hasUnifiedMemory");
}

DevPtr zinc_mtl_buf_alloc(size_t bytes) {
    if (!dev || bytes == 0) return 0;
    id b = M2(id, dev, "newBufferWithLength:options:", NSUInteger, bytes, NSUInteger, 0); /* shared */
    if (!b) return 0;
    uintptr_t p = (uintptr_t)M0(void *, b, "contents");
    pthread_mutex_lock(&mu);
    bool ok = add_buf(p, bytes, b, p, true);
    pthread_mutex_unlock(&mu);
    if (!ok) return M0(void, b, "release"), 0;
    return p;
}

void zinc_mtl_buf_free(DevPtr p) {
    if (!p) return;
    pthread_mutex_lock(&mu);
    drop_where(p, false);
    pthread_mutex_unlock(&mu);
}

/* host <-> "device": the same memory; wait for queued work first so order holds */
bool zinc_mtl_buf_upload(DevPtr dst, const void *src, size_t n, void *s) {
    if (!zinc_mtl_stream_sync(s)) return false;
    memcpy((void *)dst, src, n);
    return true;
}
bool zinc_mtl_buf_download(void *dst, DevPtr src, size_t n, void *s) {
    if (!zinc_mtl_stream_sync(s)) return false;
    memcpy(dst, (const void *)src, n);
    return true;
}

bool zinc_mtl_buf_copy(DevPtr dst, DevPtr src, size_t n, void *sp) {
    if (!dev) return false;
    id db, sb;
    size_t doff, soff;
    pthread_mutex_lock(&mu);
    bool ok = find(dst, &db, &doff) && find(src, &sb, &soff);
    pthread_mutex_unlock(&mu);
    if (!ok) return false;
    Stream *s = st(sp);
    end_enc(s);
    void *p = pool_push();
    id blit = M0(id, open_cb(s), "blitCommandEncoder");
    M5(void, blit, "copyFromBuffer:sourceOffset:toBuffer:destinationOffset:size:", id, sb, NSUInteger, soff, id, db, NSUInteger, doff, NSUInteger, n);
    M0(void, blit, "endEncoding");
    pool_pop(p);
    return true;
}

/* Wrap host memory (page-rounded) in no-copy buffers, at most maxBufferLength each, cut
 * every max - 256 MiB so any access under 256 MiB from a start falls in one buffer. */
bool zinc_mtl_host_register(void *ptr, size_t bytes) {
    if (!dev || !bytes) return false;
    size_t pg = (size_t)getpagesize(), ov = (size_t)256 << 20;
    uintptr_t lo = (uintptr_t)ptr & ~(pg - 1), hi = ((uintptr_t)ptr + bytes + pg - 1) & ~(pg - 1);
    size_t step = max_buf > 2 * ov ? (max_buf - ov) & ~(pg - 1) : max_buf & ~(pg - 1);
    bool ok = true;
    pthread_mutex_lock(&mu);
    for (uintptr_t at = lo; at < hi && ok; at += step) {
        size_t len = hi - at < max_buf ? hi - at : max_buf & ~(pg - 1);
        id b = M4(id, dev, "newBufferWithBytesNoCopy:length:options:deallocator:", void *, (void *)at, NSUInteger, len, NSUInteger, 0, void *, 0);
        if (!b) ok = false;
        else if (!add_buf(at, len, b, (uintptr_t)ptr, false)) M0(void, b, "release"), ok = false;
        if (at + len >= hi) break;
    }
    if (!ok) drop_where((uintptr_t)ptr, true);
    pthread_mutex_unlock(&mu);
    return ok;
}

void zinc_mtl_host_unregister(void *ptr) {
    pthread_mutex_lock(&mu);
    drop_where((uintptr_t)ptr, true);
    /* a finished command buffer may still hold the memory it read (wired): let go of it (the caller synced) */
    for (Stream *s = streams; s; s = s->next)
        if (s->last && !s->n_sent && !s->cb) M0(void, s->last, "release"), s->last = 0;
    pthread_mutex_unlock(&mu);
}

/* Host memory that kernels reach by address (xgpu.zig): no launch names it, so a residency set of the stream's
 * queue keeps it mapped (macOS 15). Changes hold from the next wire_commit on. Returns what unwire takes.
 * Two sets: what always stays (0), and what macOS can have back while nothing reads it (1, wire_rest). */
static void make_set(int set, void *sp) {
    if (rset[set]) return;
    id c = cls_("MTLResidencySetDescriptor"), desc = c ? M0(id, M0(id, c, "alloc"), "init") : 0, err = 0;
    if (!desc) return;
    rset[set] = M2(id, dev, "newResidencySetWithDescriptor:error:", id, desc, id *, &err);
    M0(void, desc, "release");
    if (!rset[set]) say_err("residency set", err);
    else if (!set || !resting) M1(void, st(sp)->q, "addResidencySet:", id, rset[set]), set_at[set] = (uint64_t)(secs() * 1e9);
}
void *zinc_mtl_wire(void *ptr, size_t bytes, int set, void *sp, uint64_t *at) {
    if (!dev || !bytes) return 0;
    void *p = pool_push();
    pthread_mutex_lock(&mu);
    make_set(set, sp);
    size_t pg = (size_t)getpagesize();
    uintptr_t lo = (uintptr_t)ptr & ~(pg - 1), hi = ((uintptr_t)ptr + bytes + pg - 1) & ~(pg - 1);
    id b = rset[set] ? M4(id, dev, "newBufferWithBytesNoCopy:length:options:deallocator:", void *, (void *)lo, NSUInteger, hi - lo, NSUInteger, 0, void *, 0) : 0;
    if (b) {
        M1(void, rset[set], "addAllocation:", id, b);
        *at = M0(uint64_t, b, "gpuAddress") + ((uintptr_t)ptr - lo);
    }
    pthread_mutex_unlock(&mu);
    pool_pop(p);
    return b;
}
/* no launch that reads it may run */
void zinc_mtl_unwire(void *b, int set) {
    pthread_mutex_lock(&mu);
    M1(void, rset[set], "removeAllocation:", id, b);
    M0(void, b, "release");
    pthread_mutex_unlock(&mu);
}
/* The sets belong to the filler's queue too (metal_fill.h): with much wired and the sets on our own queue alone, rounds often ended
 * some 50 ms late, as if going from a queue without them to one with them cost macOS work (docs/32, section 8).
 * mu held. ZINC_DEV_SETFILL=0, to compare: only on ours. */
static bool on_fill[2];
static void sets_on_fill(void) {
    static int asked = -1;
    if (asked < 0) {
        const char *v = getenv("ZINC_DEV_SETFILL");
        asked = !(v && *v == '0');
    }
    if (!asked || !fill_ready) return;
    for (int i = 0; i < 2; i++) {
        bool want = rset[i] && (!i || !resting);
        if (want == on_fill[i]) continue;
        if (want) M1(void, fill.q, "addResidencySet:", id, rset[i]);
        else M1(void, fill.q, "removeResidencySet:", id, rset[i]);
        on_fill[i] = want;
    }
}
/* what macOS says about all of it: the working set it recommends, what the device has allocated; per set (0 what
 * stays, 1 what rests) bytes and pieces; how often they were committed; and when (ns) each came to the queue, and the
 * second was asked for first */
void zinc_mtl_wire_facts(uint64_t *o) {
    memset(o, 0, 10 * sizeof *o);
    if (!dev) return;
    pthread_mutex_lock(&mu);
    o[0] = M0(uint64_t, dev, "recommendedMaxWorkingSetSize"), o[1] = M0(NSUInteger, dev, "currentAllocatedSize");
    for (int i = 0; i < 2; i++)
        if (rset[i]) o[2 + 2 * i] = M0(uint64_t, rset[i], "allocatedSize"), o[3 + 2 * i] = M0(NSUInteger, rset[i], "allocationCount");
    o[6] = set_commits, o[7] = set_at[0], o[8] = set_at[1], o[9] = set_at[2];
    pthread_mutex_unlock(&mu);
}
void zinc_mtl_wire_commit(void) {
    pthread_mutex_lock(&mu);
    set_commits++;
    for (int i = 0; i < 2; i++)
        if (rset[i]) {
            M0(void, rset[i], "commit");
            if (!i || !resting) M0(void, rset[i], "requestResidency");
            if (i && !resting && !set_at[2]) set_at[2] = (uint64_t)(secs() * 1e9);
        }
    sets_on_fill();
    pthread_mutex_unlock(&mu);
}
/* The buffers that launches name (the trunk, the K/V) into set 1 or out of it, from the next commit on. Returns the bytes in it that are
 * the host's, so the trunk. Without it
 * the driver wires them for each command buffer again as soon as memory is not plentiful: 2.3 GB, 40 ms a token. */
uint64_t zinc_mtl_wire_named(bool on, bool *more, void *sp) {
    void *p = pool_push();
    pthread_mutex_lock(&mu);
    make_set(1, sp);
    *more = false;
    for (size_t i = 0; rset[1] && i < nbufs; i++)
        if (bufs[i].wired != on && bufs[i].len >= (size_t)1 << 20) {
            if (on) M1(void, rset[1], "addAllocation:", id, bufs[i].buf);
            else M1(void, rset[1], "removeAllocation:", id, bufs[i].buf);
            if (!bufs[i].owned) named += on ? bufs[i].len : -bufs[i].len;
            bufs[i].wired = on, *more = true;
        }
    uint64_t n = named;
    pthread_mutex_unlock(&mu);
    pool_pop(p);
    return n;
}
/* Set 1 given back to macOS (the buffers stay, their addresses too), or wired again. No launch that reads it may
 * run; any thread. */
void zinc_mtl_wire_rest(bool rest, void *sp) {
    pthread_mutex_lock(&mu);
    bool turn = rset[1] && rest != resting;
    resting = rest;
    sets_on_fill(); /* (off the filler's queue first: residency ends when no queue has the set) */
    if (turn) {
        if (rest) M1(void, st(sp)->q, "removeResidencySet:", id, rset[1]), M0(void, rset[1], "endResidency");
        else M1(void, st(sp)->q, "addResidencySet:", id, rset[1]), M0(void, rset[1], "requestResidency");
    }
    pthread_mutex_unlock(&mu);
}
/* after a sync: a finished command buffer may still hold what it read */
void zinc_mtl_stream_forget(void *sp) {
    Stream *s = st(sp);
    if (dev && s->last && !s->n_sent && !s->cb) M0(void, s->last, "release"), s->last = 0;
}

typedef struct { void *host_ptr; DevPtr dev_ptr; size_t bytes; } Ring;
bool zinc_mtl_host_ring_alloc(size_t bytes, Ring *r) {
    DevPtr p = zinc_mtl_buf_alloc(bytes);
    if (!p) return false;
    r->host_ptr = (void *)p, r->dev_ptr = p, r->bytes = bytes;
    return true;
}
void zinc_mtl_host_ring_free(Ring *r) {
    zinc_mtl_buf_free(r->dev_ptr);
    memset(r, 0, sizeof *r);
}

/* ---- events: the command buffer that was open when recorded. Its end is seen in a shared event the
 * GPU writes, by polling it: waitUntilCompleted sleeps and comes back through the kernel.
 * ZINC_METAL_WAIT=block: only that (a sleeping core leaves the GPU more of a fanless Mac's power). ---- */
typedef struct { id cb, sev; uint64_t want; bool polled; } Event;
void *zinc_mtl_event_create(void) {
    Event *ev = calloc(1, sizeof *ev);
    const char *w = getenv("ZINC_METAL_WAIT");
    if (ev && dev && !(w && !strcmp(w, "block"))) ev->sev = M0(id, dev, "newSharedEvent");
    return ev;
}
void zinc_mtl_event_destroy(void *e) {
    Event *ev = e;
    if (!ev) return;
    if (ev->cb) M0(void, ev->cb, "release");
    if (ev->sev) M0(void, ev->sev, "release");
    free(ev);
}
bool zinc_mtl_event_record(void *e, void *sp) {
    if (!dev || !e) return false;
    Stream *s = st(sp);
    Event *ev = e;
    ev->polled = s->cb && ev->sev;
    if (ev->polled) {
        end_enc(s);
        M2(void, s->cb, "encodeSignalEvent:value:", id, ev->sev, uint64_t, ++ev->want);
    }
    flush(s);
    if (ev->cb) M0(void, ev->cb, "release");
    ev->cb = s->last ? M0(id, s->last, "retain") : 0;
    return true;
}
bool zinc_mtl_event_sync(void *e) {
    Event *ev = e;
    if (!ev) return false;
    double t = prof_on ? secs() : 0;
    /* about 10 ms of polling, then asleep; a command buffer that failed never signals */
    for (int i = 0; ev->polled && i < 200000; i++) {
        if (M0(uint64_t, ev->sev, "signaledValue") >= ev->want) {
            if (prof_on) prof[P_WAIT] += secs() - t;
            return true;
        }
        if (i % 256 == 255 && M0(NSUInteger, ev->cb, "status") >= 4) break;
#if defined(__aarch64__)
        __asm__ volatile("isb"); /* some 30 ns, as spin loops there do */
#endif
    }
    if (prof_on) prof[P_WAIT] += secs() - t;
    return wait_cb(ev->cb);
}
bool zinc_mtl_stream_wait_event(void *s, void *e) { /* across queues: wait here */
    (void)s;
    return zinc_mtl_event_sync(e);
}
bool zinc_mtl_event_elapsed(void *a, void *b, float *ms) {
    Event *x = a, *y = b;
    if (!x || !y || !x->cb || !y->cb) return false;
    *ms = (float)((M0(double, y->cb, "GPUEndTime") - M0(double, x->cb, "GPUEndTime")) * 1e3);
    return true;
}

/* ---- gates: a shared event that a stream signals or waits for in the middle of its work, so launches can be
 * sent before what the CPU adds to them is there (Apple: "Synchronizing events between a GPU and the CPU") ---- */
bool zinc_mtl_eager(void) { return false; } /* (the simulator: a launch has run when it returns) */
void *zinc_mtl_gate_create(void) { return dev ? M0(id, dev, "newSharedEvent") : 0; }
void zinc_mtl_gate_destroy(void *g) {
    if (g) M0(void, g, "release");
}
void zinc_mtl_gate_signal(void *g, uint64_t v, void *sp) {
    Stream *s = st(sp);
    end_enc(s);
    M2(void, open_cb(s), "encodeSignalEvent:value:", id, g, uint64_t, v);
}
void zinc_mtl_gate_wait(void *g, uint64_t v, void *sp) {
    Stream *s = st(sp);
    end_enc(s);
    M2(void, open_cb(s), "encodeWaitForEvent:value:", id, g, uint64_t, v);
}
/* asleep until g is at v (then true) or for ms at most */
bool zinc_mtl_gate_sleep(void *g, uint64_t v, uint64_t ms) { return M2(bool, g, "waitUntilSignaledValue:timeoutMS:", uint64_t, v, uint64_t, ms); }
uint64_t zinc_mtl_gate_value(void *g) { return M0(uint64_t, g, "signaledValue"); }
void zinc_mtl_gate_set(void *g, uint64_t v) { M1(void, g, "setSignaledValue:", uint64_t, v); }
void zinc_mtl_stream_flush(void *sp) {
    if (dev) flush(st(sp));
}
/* a command buffer sent and not waited for has failed: its signals never come */
bool zinc_mtl_stream_broken(void *sp) {
    Stream *s = st(sp);
    if (s->failed) return true;
    for (int i = 0; i < s->n_sent; i++)
        if (M0(NSUInteger, s->sent[i], "status") == 5) return true;
    return false;
}

/* ---- kernels: a library from MSL source; parameters read from each kernel's signature ---- */
typedef struct { id lib; char *src; } Module;

void *zinc_mtl_load_source(const char *src) {
    if (!dev) return 0;
    void *p = pool_push();
    id opts = M0(id, M0(id, cls_("MTLCompileOptions"), "alloc"), "init");
    M1(void, opts, "setFastMathEnabled:", bool, false);
    id err = 0;
    id lib = M3(id, dev, "newLibraryWithSource:options:error:", id, nsstr(src), id, opts, id *, &err);
    if (!lib) say_err("kernels did not compile", err);
    M0(void, opts, "release");
    pool_pop(p);
    if (!lib) return 0;
    Module *m = malloc(sizeof *m);
    if (!m) return M0(void, lib, "release"), (void *)0;
    m->lib = lib, m->src = strdup(src);
    if (!m->src) return M0(void, lib, "release"), free(m), (void *)0;
    return m;
}

void zinc_mtl_unload_module(void *mp) {
    Module *m = mp;
    if (!m) return;
    M0(void, m->lib, "release");
    free(m->src);
    free(m);
}

/* "kernel void NAME(": each [[buffer(i)]] parameter in order; '*' a pointer, ulong 8, else 4.
 * NULLS (common.metal) is no parameter of the launch: the HAL fills it. */
static bool parse_params(const char *src, const char *name, Func *f) {
    char key[160];
    snprintf(key, sizeof key, "kernel void %s(", name);
    const char *at = strstr(src, key);
    if (!at) return false;
    at += strlen(key);
    f->n = 0;
    while (*at) {
        const char *end = at;
        int depth = 0;
        while (*end && !(depth == 0 && (*end == ',' || *end == ')'))) {
            if (*end == '(' || *end == '[') depth++;
            if (*end == ')' || *end == ']') depth--;
            end++;
        }
        size_t len = (size_t)(end - at);
        char arg[256];
        if (len >= sizeof arg) return false;
        memcpy(arg, at, len), arg[len] = 0;
        if (strstr(arg, "[[buffer(")) {
            if (f->n == MAXP) return false;
            bool p = strchr(arg, '*') != 0;
            f->ptr[f->n] = p;
            f->size[f->n] = p || strstr(arg, "ulong") ? 8 : 4;
            f->n++;
        }
        if (strstr(arg, "NULLS")) f->nulls = true;
        if (*end != ',') break;
        at = end + 1;
    }
    return true;
}

void *zinc_mtl_get_func(void *mp, const char *name) {
    Module *m = mp;
    if (!m) return 0;
    Func f = { 0 };
    if (!parse_params(m->src, name, &f)) return 0;
    void *p = pool_push();
    id fn = M1(id, m->lib, "newFunctionWithName:", id, nsstr(name));
    id err = 0;
    if (fn) f.pso = M2(id, dev, "newComputePipelineStateWithFunction:error:", id, fn, id *, &err);
    if (fn && !f.pso) say_err(name, err);
    if (fn) M0(void, fn, "release");
    pool_pop(p);
    if (!f.pso) return 0;
    Func *out = malloc(sizeof *out);
    if (!out) return M0(void, f.pso, "release"), (void *)0;
    *out = f;
    snprintf(out->name, sizeof out->name, "%s", name);
    if (n_funcs < 256) funcs[n_funcs++] = out;
    return out;
}

/* parameter sizes (for the engine's launch records) */
int zinc_mtl_param_sizes(void *fp, unsigned char *sizes) {
    Func *f = fp;
    if (!f) return -1;
    memcpy(sizes, f->size, (size_t)f->n);
    return f->n;
}

bool zinc_mtl_launch(void *fp, unsigned gx, unsigned gy, unsigned gz, unsigned bx, unsigned by, unsigned bz, unsigned smem, void *sp, void **params) {
    Func *f = fp;
    if (!dev || !f) return false;
    if ((NSUInteger)bx * by * bz > M0(NSUInteger, f->pso, "maxTotalThreadsPerThreadgroup") || smem > max_smem) return false;
    Stream *s = st(sp);
    double t = prof_on ? secs() : 0;
    id enc = compute(s);
    M1(void, enc, "setComputePipelineState:", id, f->pso);
    unsigned nulls = 0;
    for (int i = 0; i < f->n; i++) {
        if (f->ptr[i]) {
            uintptr_t v = (uintptr_t) * (const DevPtr *)params[i];
            id b = zero_buf;
            size_t off = 0;
            bool ok = true;
            if (v) {
                pthread_mutex_lock(&mu);
                ok = find(v, &b, &off);
                pthread_mutex_unlock(&mu);
            } else nulls |= 1u << i;
            if (!ok) {
                zn_errf("zn: Metal launch: parameter %d (%#lx) is not in a GPU buffer\n", i, (unsigned long)v);
                return false;
            }
            M3(void, enc, "setBuffer:offset:atIndex:", id, b, NSUInteger, off, NSUInteger, (NSUInteger)i);
        } else {
            M3(void, enc, "setBytes:length:atIndex:", const void *, params[i], NSUInteger, f->size[i], NSUInteger, (NSUInteger)i);
        }
    }
    if (f->nulls) M3(void, enc, "setBytes:length:atIndex:", const void *, &nulls, NSUInteger, 4, NSUInteger, 30);
    if (smem) M2(void, enc, "setThreadgroupMemoryLength:atIndex:", NSUInteger, (smem + 15) & ~15u, NSUInteger, 0);
    MTLSize g = { gx, gy, gz }, b = { bx, by, bz };
    if (apart() && !s->first && !s->loose) M1(void, enc, "memoryBarrierWithScope:", NSUInteger, 1); /* buffers */
    s->first = s->loose = false;
    M2(void, enc, "dispatchThreadgroups:threadsPerThreadgroup:", MTLSize, g, MTLSize, b);
    if (prof_on) {
        prof[P_ENCODE] += secs() - t, prof[P_LAUNCHES]++;
        if (prof_on == 2) return s->now = f, flush(s), true;
    }
    if (++s->n >= (s->n_sent ? 128 : 24)) flush(s); /* keep the GPU fed (an idle one soon); order holds within the queue */
    return true;
}
#endif
