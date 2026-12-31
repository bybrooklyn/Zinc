// Included by metal_sim.cpp: streams that run as a Mac's GPU does, on a thread of their own while the caller goes on.
// Tests turn it on (zinc_sim_async); else a launch has run when it returns. Command buffers are cut where metal_hal.c
// cuts them and nothing of one runs before it is sent. A wait that nobody ends stops the program with a word: on a Mac
// it would hang. A command buffer can be made to fail, a launch to be refused.
#include <time.h>

struct Gate { uint64_t v; };
struct Op {
    enum Kind { LAUNCH, COPY, SIGNAL, WAIT } kind;
    bool loose; // needs nothing of the launches since the last one that is not
    const SimKernel *k;
    unsigned g[3], b[3], smem;
    alignas(16) char val[32][16];
    Gate *gate;
    uint64_t v, dst, src;
    size_t n;
    uint64_t cb; // the command buffer's number
    Op *next;
};
enum { IN_FLIGHT = 32 }; // as metal_hal.c's
struct Stream {
    pthread_mutex_t m;
    pthread_cond_t c;
    bool started, failed, ignoring, loose;
    Op *head, *tail;
    uint64_t queued, sent, done; // ops: put in, those of command buffers sent, run
    uint64_t cb, bad_cb;         // the open command buffer's number; the last that failed
    uint64_t end[IN_FLIGHT];     // where the sent ones that nobody looked at end
    int n, n_sent;               // launches in the open one
    Stream *next;
};
struct Event { Stream *s; uint64_t at; };

static bool async_on;
static uint64_t together; // launches that did not wait for the one before
static Stream def, *streams = &def;
static int64_t fail_in = -1, refuse_in = -1; // launches until then
static bool fail_rest;                       // and what was sent after it is not run either

static double secs() {
    timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + 1e-9 * (double)t.tv_nsec;
}
static Stream *st(void *s) { return s ? (Stream *)s : &def; }
static bool launch(const SimKernel *k, const unsigned *g, const unsigned *b, unsigned smem, void **params);

static void run_op(Stream *s, Op *o) {
    if (s->ignoring || o->cb == s->bad_cb) return;
    switch (o->kind) {
    case Op::SIGNAL: __atomic_store_n(&o->gate->v, o->v, __ATOMIC_RELEASE); break;
    case Op::WAIT:
        for (double t = secs(); __atomic_load_n(&o->gate->v, __ATOMIC_ACQUIRE) < o->v; usleep(20))
            if (secs() - t > 20) fprintf(stderr, "metal sim: the GPU waits for ever: a gate that nobody opened\n"), abort();
        break;
    case Op::COPY: memmove((void *)o->dst, (const void *)o->src, o->n); break;
    case Op::LAUNCH: {
        if (fail_in >= 0 && __atomic_sub_fetch(&fail_in, 1, __ATOMIC_ACQ_REL) == -1) {
            pthread_mutex_lock(&s->m);
            s->failed = true, s->bad_cb = o->cb, s->ignoring = fail_rest;
            pthread_mutex_unlock(&s->m);
            return;
        }
        void *ps[32];
        for (int i = 0; i < o->k->n_params; i++) ps[i] = o->val[i];
        pthread_mutex_lock(&mu);
        if (!launch(o->k, o->g, o->b, o->smem, ps)) abort(); // (it said why)
        pthread_mutex_unlock(&mu);
    }
    }
}

static void *work(void *p) {
    Stream *s = (Stream *)p;
    for (;;) {
        pthread_mutex_lock(&s->m);
        while (s->done == s->sent) pthread_cond_wait(&s->c, &s->m);
        // launches that may run together run the last one first: a mark that is wrong shows
        enum { MOST = 16 };
        Op *o[MOST] = { s->head };
        uint64_t n = 1;
        while (n < MOST && s->done + n < s->sent && o[n - 1]->kind == Op::LAUNCH && o[n - 1]->next->kind == Op::LAUNCH && o[n - 1]->next->loose) o[n] = o[n - 1]->next, n++;
        pthread_mutex_unlock(&s->m);
        for (uint64_t i = n; i-- > 0;) run_op(s, o[i]);
        pthread_mutex_lock(&s->m);
        if (!(s->head = o[n - 1]->next)) s->tail = 0;
        s->done += n;
        together += n - 1;
        pthread_cond_broadcast(&s->c);
        pthread_mutex_unlock(&s->m);
        for (uint64_t i = 0; i < n; i++) free(o[i]);
    }
}

static void until(Stream *s, uint64_t at) {
    pthread_mutex_lock(&s->m);
    while (s->done < at) pthread_cond_wait(&s->c, &s->m);
    pthread_mutex_unlock(&s->m);
}
static void send(Stream *s) {
    pthread_mutex_lock(&s->m);
    bool any = s->queued != s->sent;
    pthread_mutex_unlock(&s->m);
    if (!any) return;
    if (s->n_sent == IN_FLIGHT) {
        until(s, s->end[IN_FLIGHT / 2 - 1]);
        s->n_sent -= IN_FLIGHT / 2;
        memmove(s->end, s->end + IN_FLIGHT / 2, (size_t)s->n_sent * sizeof *s->end);
    }
    pthread_mutex_lock(&s->m);
    s->sent = s->end[s->n_sent++] = s->queued;
    s->cb++, s->n = 0;
    pthread_cond_broadcast(&s->c);
    pthread_mutex_unlock(&s->m);
}
static Op *op(Op::Kind k) {
    Op *o = (Op *)calloc(1, sizeof *o);
    if (!o) abort();
    o->kind = k;
    return o;
}
static void put(Stream *s, Op *o) {
    pthread_mutex_lock(&s->m);
    if (!s->started) {
        pthread_t t;
        s->started = true, s->cb = 1;
        pthread_cond_init(&s->c, 0);
        if (pthread_create(&t, 0, work, s)) abort();
        pthread_detach(t);
    }
    o->cb = s->cb;
    if (s->tail) s->tail->next = o;
    else s->head = o;
    s->tail = o;
    s->queued++;
    pthread_mutex_unlock(&s->m);
}
static bool sync(Stream *s) {
    send(s);
    until(s, s->queued);
    pthread_mutex_lock(&s->m);
    bool ok = !s->failed;
    s->failed = s->ignoring = false, s->n_sent = 0;
    pthread_mutex_unlock(&s->m);
    return ok;
}
