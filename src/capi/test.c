// The C ABI as a C program sees it (tools/capi_test.py builds and runs it, as C99 and C++).
// argv: MODEL_DIR OUT_DIR. Everything it reports goes to the fd that was stderr at the
// start; fds 1 and 2 go to files that must stay empty.
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <dirent.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include "zinc.h"

static int report_fd = 2, failures, checks;

#define CHECK(c) check((c) != 0, #c, __LINE__)
static void check(int ok, const char *what, int line) {
    checks++;
    if (ok) return;
    failures++;
    dprintf(report_fd, "FAIL line %d: %s (last error: %s)\n", line, what, zinc_last_error(NULL));
}

typedef struct {
    zinc_engine *engine;
    char text[1 << 16], thinking[1 << 16];
    size_t n, nt;
    int events, done, stop_after, slow, reenter;
    zinc_finish finish;
} Got;

static void add(char *to, size_t *n, const char *s, size_t len) {
    if (*n + len >= (1 << 16)) return;
    memcpy(to + *n, s, len);
    *n += len;
    to[*n] = 0;
}

static void nap_ms(int ms) {
    struct timespec t = {ms / 1000, (ms % 1000) * 1000000L};
    nanosleep(&t, NULL);
}

static int on_event(void *user, const zinc_event *ev) {
    Got *g = (Got *)user;
    CHECK(ev->text_len == strlen(ev->text));
    CHECK(!g->done);
    if (ev->type == ZINC_EVENT_TEXT) add(g->text, &g->n, ev->text, ev->text_len);
    if (ev->type == ZINC_EVENT_THINKING) add(g->thinking, &g->nt, ev->text, ev->text_len);
    if (ev->type == ZINC_EVENT_DONE) g->done = 1, g->finish = ev->finish;
    if (g->reenter) {
        uint32_t ids[64];
        size_t n = 0;
        CHECK(zinc_chat(g->engine, "[]", NULL, NULL, NULL, NULL) == ZINC_ERR_STATE);
        CHECK(zinc_close(g->engine) == ZINC_ERR_STATE);
        CHECK(zinc_trim(g->engine) == ZINC_ERR_STATE);
        CHECK(zinc_tokenize(g->engine, "ab", 2, ids, 64, &n) == ZINC_OK);
        g->reenter = 0;
    }
    if (g->slow) nap_ms(g->slow);
    g->events++;
    return g->stop_after && g->events >= g->stop_after;
}

static const char *MSG = "{\"reasoning_effort\":\"none\",\"messages\":[{\"role\":\"user\",\"content\":\"hello there\"}]}";
static const char *PROMPT = "The quick brown fox";

static int log_lines;
static void on_log(void *user, const char *line) {
    (void)user;
    CHECK(line != NULL && strchr(line, '\n') == NULL);
    log_lines++;
}

static int on_progress(void *user, const char *stage, int done, int total) {
    int *stop_at = (int *)user;
    CHECK(stage[0] != 0 && done >= 0 && done < total);
    return *stop_at >= 0 && done >= *stop_at;
}

static void options(zinc_options *o, const char *dir) {
    CHECK(zinc_options_init(o, sizeof *o) == ZINC_OK);
    o->model_dir = dir;
    o->experts_file = "none";
    o->device = ZINC_DEVICE_CPU;
    o->threads = 2;
    o->parallel = 2;
    o->log = on_log;
}

static zinc_params greedy(uint32_t max) {
    zinc_params p;
    CHECK(zinc_params_init(&p, sizeof p) == ZINC_OK);
    p.max_tokens = max;
    p.temperature = 0;
    return p;
}

static zinc_status chat(zinc_engine *e, const char *json, uint32_t max, Got *g, zinc_result *r) {
    zinc_params p = greedy(max);
    g->engine = e;
    r->size = sizeof *r;
    return zinc_chat(e, json, &p, on_event, g, r);
}

typedef struct {
    zinc_engine *engine;
    Got got;
    zinc_result result;
    zinc_status status;
    uint32_t max;
} Job;

static void *run_job(void *arg) {
    Job *j = (Job *)arg;
    j->status = chat(j->engine, MSG, j->max, &j->got, &j->result);
    return NULL;
}

static int count_dir(const char *path) {
    DIR *d = opendir(path);
    int n = 0;
    if (!d) return -1;
    while (readdir(d)) n++;
    closedir(d);
    return n;
}

static long rss_kib(void) {
    long size = 0, rss = 0;
    FILE *f = fopen("/proc/self/statm", "r");
    if (!f) return -1;
    if (fscanf(f, "%ld %ld", &size, &rss) != 2) rss = -1;
    fclose(f);
    return rss * (sysconf(_SC_PAGESIZE) / 1024);
}

static void handlers(struct sigaction *to) {
    for (int s = 1; s < 65; s++) {
        memset(&to[s], 0, sizeof to[s]);
        sigaction(s, NULL, &to[s]);
    }
}

static int same_handlers(const struct sigaction *a, const struct sigaction *b) {
    for (int s = 1; s < 65; s++)
        if (a[s].sa_handler != b[s].sa_handler || a[s].sa_flags != b[s].sa_flags) {
            dprintf(report_fd, "signal %d changed\n", s);
            return 0;
        }
    return 1;
}

static void save(const char *dir, const char *name, const char *data, size_t n) {
    char path[4096];
    snprintf(path, sizeof path, "%s/%s", dir, name);
    FILE *f = fopen(path, "wb");
    if (!f) return;
    fwrite(data, 1, n, f);
    fclose(f);
}

// Every field as the header lays it out: a struct that differs from the library's shows here.
static void defaults(void) {
    zinc_options o;
    zinc_params p;
    memset(&o, 0xaa, sizeof o);
    memset(&p, 0xaa, sizeof p);
    CHECK(zinc_options_init(&o, sizeof o) == ZINC_OK && zinc_params_init(&p, sizeof p) == ZINC_OK);
    CHECK(o.size == sizeof o && !o.model_dir && !o.experts_file && o.context_length == 0);
    CHECK(o.device == ZINC_DEVICE_AUTO && o.threads == 0 && o.parallel == 1 && o.drafting == 1);
    CHECK(o.ram_limit_bytes == 0 && o.vram_keep_bytes == 0 && o.expert_cache_max_bytes == 0);
    CHECK(!o.log && !o.log_user && !o.progress && !o.progress_user);
    CHECK(p.size == sizeof p && p.max_tokens == 0 && p.temperature < 0 && p.top_p < 0);
    CHECK(p.top_k < 0 && p.has_seed == 0 && p.seed == 0);
    // an older program's shorter struct: nothing past its size is written
    memset(&o, 0xaa, sizeof o);
    CHECK(zinc_options_init(&o, offsetof(zinc_options, context_length)) == ZINC_OK);
    CHECK(o.context_length == 0xaaaaaaaaaaaaaaaaull);
}

static void bad_opens(const char *dir) {
    zinc_options o;
    zinc_engine *e = (zinc_engine *)&o;
    CHECK(zinc_options_init(NULL, sizeof o) == ZINC_ERR_ARGUMENT);
    CHECK(zinc_options_init(&o, 1) == ZINC_ERR_ARGUMENT);
    CHECK(zinc_open(NULL, NULL) == ZINC_ERR_ARGUMENT);
    options(&o, dir);
    o.size = 3;
    CHECK(zinc_open(&o, &e) == ZINC_ERR_ARGUMENT && e == NULL);
    options(&o, dir);
    o.device = -7;
    CHECK(zinc_open(&o, &e) == ZINC_ERR_ARGUMENT);
    options(&o, "/nonexistent/model");
    CHECK(zinc_open(&o, &e) == ZINC_ERR_MODEL && e == NULL);
    CHECK(strlen(zinc_last_error(NULL)) > 10);
    options(&o, "\xff\xfe");
    CHECK(zinc_open(&o, &e) == ZINC_ERR_ARGUMENT);
    options(&o, dir);
    o.parallel = 100000;
    CHECK(zinc_open(&o, &e) == ZINC_ERR_ARGUMENT);
    for (int at = 0; at < 9; at += 4) { // stop early, midway and at the last step
        int stop_at = at;
        options(&o, dir);
        o.progress = on_progress;
        o.progress_user = &stop_at;
        CHECK(zinc_open(&o, &e) == ZINC_ERR_CANCELLED && e == NULL);
    }
}

static void bad_calls(zinc_engine *e) {
    static const char *bad[] = {
        "", "{", "null", "7", "{\"messages\":1}", "{}", "[]", "[1]",
        "[{\"role\":\"robot\",\"content\":\"x\"}]", "[{\"role\":\"user\",\"content\":\"\xff\"}]",
        "{\"messages\":[{\"role\":\"user\",\"content\":\"x\"}],\"max_tokens\":-5}",
        "{\"messages\":[{\"role\":\"user\",\"content\":\"x\"}],\"temperature\":\"hot\"}",
        "{\"messages\":[{\"role\":\"user\",\"content\":\"x\"}],\"tools\":7,\"tool_choice\":9}",
        "[{\"role\":\"user\",\"content\":[{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,AAAA\"}}]}]",
    };
    zinc_result r;
    r.size = sizeof r;
    for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) {
        zinc_status s = zinc_chat(e, bad[i], NULL, NULL, NULL, &r);
        if (strstr(bad[i], "\"tools\":7")) continue; // accepted or refused, but no crash
        if (s == ZINC_OK) dprintf(report_fd, "accepted: %s\n", bad[i]);
        CHECK(s != ZINC_OK && s != ZINC_ERR_INTERNAL);
        CHECK(strlen(zinc_last_error(e)) > 0);
    }
    char *deep = (char *)malloc(400001);
    memset(deep, '[', 200000);
    memset(deep + 200000, ']', 200000);
    deep[400000] = 0;
    CHECK(zinc_chat(e, deep, NULL, NULL, NULL, NULL) == ZINC_ERR_ARGUMENT);
    free(deep);
    CHECK(zinc_chat(e, NULL, NULL, NULL, NULL, NULL) == ZINC_ERR_ARGUMENT);
    CHECK(zinc_chat(NULL, MSG, NULL, NULL, NULL, NULL) == ZINC_ERR_ARGUMENT);
    CHECK(zinc_chat((zinc_engine *)&r, MSG, NULL, NULL, NULL, NULL) == ZINC_ERR_ARGUMENT);
    zinc_params p = greedy(4);
    p.size = 2;
    CHECK(zinc_chat(e, MSG, &p, NULL, NULL, NULL) == ZINC_ERR_ARGUMENT);
    p = greedy(4);
    p.top_p = 7;
    CHECK(zinc_chat(e, MSG, &p, NULL, NULL, NULL) == ZINC_ERR_ARGUMENT);
    r.size = 1;
    CHECK(zinc_chat(e, MSG, NULL, NULL, NULL, &r) == ZINC_ERR_ARGUMENT);
    CHECK(zinc_complete(e, NULL, 0, NULL, NULL, NULL, NULL) == ZINC_ERR_ARGUMENT);
    CHECK(zinc_complete(e, "x", 0, NULL, NULL, NULL, NULL) == ZINC_ERR_ARGUMENT);
    CHECK(zinc_complete(e, "\xc3", 1, NULL, NULL, NULL, NULL) == ZINC_ERR_ARGUMENT);

    uint32_t ids[64];
    size_t n = 0;
    CHECK(zinc_tokenize(e, "abc", 3, NULL, 0, &n) == ZINC_ERR_BUFFER && n == 3);
    CHECK(zinc_tokenize(e, "abc", 3, ids, 64, &n) == ZINC_OK && n == 3);
    CHECK(zinc_tokenize(e, "abc", 3, NULL, 5, &n) == ZINC_ERR_ARGUMENT);
    CHECK(zinc_tokenize(e, "\x80", 1, ids, 64, &n) == ZINC_ERR_ARGUMENT);
    CHECK(zinc_tokenize(e, NULL, 0, ids, 64, &n) == ZINC_ERR_ARGUMENT);
    CHECK(zinc_tokenize(e, "abc", 3, ids, 64, NULL) == ZINC_ERR_ARGUMENT);
    CHECK(zinc_tokenize(e, "abc", 3, ids, 64, &n) == ZINC_OK);
    char buf[64];
    size_t len = 0;
    CHECK(zinc_detokenize(e, ids, n, NULL, 0, &len) == ZINC_ERR_BUFFER && len == 3);
    CHECK(zinc_detokenize(e, ids, n, buf, 3, &len) == ZINC_ERR_BUFFER);
    CHECK(zinc_detokenize(e, ids, n, buf, sizeof buf, &len) == ZINC_OK && strcmp(buf, "abc") == 0);
    ids[0] = 4000000000u;
    CHECK(zinc_detokenize(e, ids, 1, buf, sizeof buf, &len) == ZINC_ERR_ARGUMENT);
    CHECK(zinc_detokenize(e, NULL, 1, buf, sizeof buf, &len) == ZINC_ERR_ARGUMENT);
}

int main(int argc, char **argv) {
    if (argc < 3) return 2;
    const char *dir = argv[1], *outdir = argv[2];
    char path[4096];
    report_fd = dup(2);
    snprintf(path, sizeof path, "%s/stdout", outdir);
    int out = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    snprintf(path, sizeof path, "%s/stderr", outdir);
    int errf = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    dup2(out, 1);
    dup2(errf, 2);
    close(out);
    close(errf);

    CHECK(zinc_abi_version() == ZINC_ABI_VERSION);
    CHECK(strlen(zinc_version()) > 0);
    struct sigaction before[65], after[65];
    handlers(before);
    defaults();
    bad_opens(dir);

    static Got a, b, c;
    zinc_options o;
    zinc_engine *e = NULL, *second = NULL;
    zinc_result r;
    options(&o, dir);
    CHECK(zinc_open(&o, &e) == ZINC_OK && e != NULL);
    if (!e) return dprintf(report_fd, "no engine: %d failures\n", failures), 1;
    CHECK(zinc_open(&o, &second) == ZINC_ERR_STATE && second == NULL);
    CHECK(strlen(zinc_last_error(NULL)) > 10);

    // streaming, and the same reply twice
    CHECK(chat(e, MSG, 24, &a, &r) == ZINC_OK);
    CHECK(a.done && a.events > 2 && r.completion_tokens > 0 && r.prompt_tokens > 0);
    CHECK(r.finish == a.finish && (r.finish == ZINC_FINISH_LENGTH || r.finish == ZINC_FINISH_STOP));
    b.reenter = 1;
    CHECK(chat(e, MSG, 24, &b, &r) == ZINC_OK);
    CHECK(strcmp(a.text, b.text) == 0);
    save(outdir, "chat", a.text, a.n);

    // stop from the callback
    memset(&c, 0, sizeof c);
    c.stop_after = 2;
    CHECK(chat(e, MSG, 100, &c, &r) == ZINC_OK);
    CHECK(r.finish == ZINC_FINISH_CALLBACK && c.events == 2 && !c.done);

    // cancel from another thread
    static Job j, k;
    pthread_t t, u;
    j.engine = e;
    j.max = 3000;
    j.got.slow = 2;
    pthread_create(&t, NULL, run_job, &j);
    nap_ms(150);
    CHECK(zinc_trim(e) == ZINC_ERR_BUSY);
    CHECK(zinc_cancel(e) == ZINC_OK);
    pthread_join(t, NULL);
    CHECK(j.status == ZINC_ERR_CANCELLED && j.result.finish == ZINC_FINISH_CANCELLED && !j.got.done);

    // two chats at once
    memset(&j, 0, sizeof j);
    j.engine = k.engine = e;
    j.max = k.max = 24;
    pthread_create(&t, NULL, run_job, &j);
    pthread_create(&u, NULL, run_job, &k);
    pthread_join(t, NULL);
    pthread_join(u, NULL);
    CHECK(j.status == ZINC_OK && k.status == ZINC_OK);
    CHECK(strcmp(j.got.text, a.text) == 0 && strcmp(k.got.text, a.text) == 0);

    // raw text
    memset(&c, 0, sizeof c);
    zinc_params p = greedy(24);
    r.size = sizeof r;
    CHECK(zinc_complete(e, PROMPT, strlen(PROMPT), &p, on_event, &c, &r) == ZINC_OK && c.done);
    save(outdir, "complete", c.text, c.n);
    static Got d;
    CHECK(zinc_complete(e, PROMPT, strlen(PROMPT), &p, on_event, &d, NULL) == ZINC_OK);
    CHECK(strcmp(c.text, d.text) == 0);

    bad_calls(e);

    CHECK(zinc_trim(e) == ZINC_OK);
    memset(&c, 0, sizeof c);
    CHECK(chat(e, MSG, 24, &c, &r) == ZINC_OK && strcmp(c.text, a.text) == 0);
    static char stats[1 << 16];
    size_t len = 0;
    CHECK(zinc_stats_json(e, stats, sizeof stats, &len) == ZINC_OK && len == strlen(stats) && stats[0] == '{');
    CHECK(zinc_stats_json(e, NULL, 0, &len) == ZINC_ERR_BUFFER && len > 0);

    // close while a reply runs
    memset(&j, 0, sizeof j);
    j.engine = e;
    j.max = 3000;
    j.got.slow = 2;
    pthread_create(&t, NULL, run_job, &j);
    nap_ms(150);
    CHECK(zinc_close(e) == ZINC_OK);
    pthread_join(t, NULL);
    CHECK(j.status == ZINC_ERR_CANCELLED);
    CHECK(zinc_close(NULL) == ZINC_OK);
    CHECK(zinc_close(e) == ZINC_ERR_ARGUMENT);
    CHECK(zinc_chat(e, MSG, NULL, NULL, NULL, NULL) == ZINC_ERR_ARGUMENT);
    CHECK(log_lines > 0);

    // open and close ten times: nothing piles up
    int fds = 0, threads = 0;
    long rss = 0;
    for (int i = 0; i < 12; i++) {
        options(&o, dir);
        o.drafting = i % 2;
        CHECK(zinc_open(&o, &e) == ZINC_OK);
        memset(&c, 0, sizeof c);
        CHECK(chat(e, MSG, 24, &c, &r) == ZINC_OK && strcmp(c.text, a.text) == 0);
        CHECK(zinc_close(e) == ZINC_OK);
        nap_ms(20);
        if (i == 1) fds = count_dir("/proc/self/fd"), threads = count_dir("/proc/self/task"), rss = rss_kib();
    }
    CHECK(count_dir("/proc/self/fd") == fds);
    CHECK(count_dir("/proc/self/task") == threads);
    long grown = rss_kib() - rss;
    CHECK(grown < 8 * 1024);
    dprintf(report_fd, "after 10 more cycles: fds %d, threads %d, RSS %+ld KiB\n", fds, threads - 2, grown);

    handlers(after);
    CHECK(same_handlers(before, after));
    struct stat st;
    CHECK(fstat(1, &st) == 0 && st.st_size == 0);
    CHECK(fstat(2, &st) == 0 && st.st_size == 0);
    dprintf(report_fd, "%d checks, %d failed\n", checks, failures);
    return failures != 0;
}
