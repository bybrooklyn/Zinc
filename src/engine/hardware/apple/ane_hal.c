/* Core ML through the Objective-C runtime, as metal_hal.c does Metal: dlopen and objc_msgSend,
 * no SDK headers or frameworks at link time. Public API only. */
#if defined(__APPLE__)
#include <dlfcn.h>
#include <stdint.h>
#include "operating_systems/zn_log.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "ane_hal.h"

typedef void *id;
typedef void *SEL;
typedef long NSInteger;

static void *msg;
static SEL (*sel_)(const char *);
static id (*cls_)(const char *);
static void *(*pool_push)(void);
static void (*pool_pop)(void *);
static int (*pb_create)(void *, size_t, size_t, uint32_t, const void *, void **);
static int (*pb_lock)(void *, uint64_t);
static int (*pb_unlock)(void *, uint64_t);
static void *(*pb_base)(void *);
static size_t (*pb_stride)(void *);
static id surface_key; /* kCVPixelBufferIOSurfacePropertiesKey */

#define M0(R, o, n) ((R(*)(id, SEL))msg)((id)(o), sel_(n))
#define M1(R, o, n, T1, a) ((R(*)(id, SEL, T1))msg)((id)(o), sel_(n), a)
#define M2(R, o, n, T1, a, T2, b) ((R(*)(id, SEL, T1, T2))msg)((id)(o), sel_(n), a, b)
#define M3(R, o, n, T1, a, T2, b, T3, c) ((R(*)(id, SEL, T1, T2, T3))msg)((id)(o), sel_(n), a, b, c)

struct zn_ane {
    id model, in[2], opt, w[2];
    id built; /* the compiled model, on disk until the first call has run */
    void *pb[4]; /* x, w0, w1, y */
};

static bool ready(void) {
    static int state; /* 1: ready, -1: not */
    if (state) return state > 0;
    state = -1;
    void *objc = dlopen("/usr/lib/libobjc.A.dylib", RTLD_NOW);
    void *cv = dlopen("/System/Library/Frameworks/CoreVideo.framework/CoreVideo", RTLD_NOW);
    dlopen("/System/Library/Frameworks/Foundation.framework/Foundation", RTLD_NOW);
    void *ml = dlopen("/System/Library/Frameworks/CoreML.framework/CoreML", RTLD_NOW);
    if (!objc || !cv || !ml) return false;
    msg = dlsym(objc, "objc_msgSend");
    sel_ = (SEL(*)(const char *))dlsym(objc, "sel_registerName");
    cls_ = (id(*)(const char *))dlsym(objc, "objc_getClass");
    pool_push = (void *(*)(void))dlsym(objc, "objc_autoreleasePoolPush");
    pool_pop = (void (*)(void *))dlsym(objc, "objc_autoreleasePoolPop");
    pb_create = dlsym(cv, "CVPixelBufferCreate");
    pb_lock = dlsym(cv, "CVPixelBufferLockBaseAddress");
    pb_unlock = dlsym(cv, "CVPixelBufferUnlockBaseAddress");
    pb_base = dlsym(cv, "CVPixelBufferGetBaseAddress");
    pb_stride = dlsym(cv, "CVPixelBufferGetBytesPerRow");
    id *key = dlsym(cv, "kCVPixelBufferIOSurfacePropertiesKey");
    if (!msg || !sel_ || !cls_ || !pool_push || !pool_pop || !pb_create || !pb_lock || !pb_unlock || !pb_base || !pb_stride || !key)
        return false;
    surface_key = *key;
    state = 1;
    return true;
}

static id nsstr(const char *s) { return M1(id, cls_("NSString"), "stringWithUTF8String:", const char *, s); }
static void say(const char *what, id err) {
    const char *why = err ? M0(const char *, M0(id, err, "localizedDescription"), "UTF8String") : "(no detail)";
    zn_errf("zn: Neural Engine: %s: %s\n", what, why);
}
static id number(NSInteger v) { return M1(id, cls_("NSNumber"), "numberWithLong:", NSInteger, v); }
static id dictionary(id key, id value) { return M2(id, cls_("NSDictionary"), "dictionaryWithObject:forKey:", id, value, id, key); }

/* a surface of w x h half floats and the [1,1,h,w] array over it (retained); false: none */
static bool surface(int h, int w, void **pb, id *array) {
    id props = dictionary(surface_key, M0(id, cls_("NSDictionary"), "dictionary"));
    if (pb_create(NULL, (size_t)w, (size_t)h, 0x4C303068 /* 'L00h' */, props, pb)) return false;
    id dims[4] = {number(1), number(1), number(h), number(w)};
    id shape = M2(id, cls_("NSArray"), "arrayWithObjects:count:", id *, dims, NSInteger, 4);
    *array = M2(id, M0(id, cls_("MLMultiArray"), "alloc"), "initWithPixelBuffer:shape:", void *, *pb, id, shape);
    return *array != NULL;
}

static bool put(const char *path, const void *bytes, size_t len) {
    FILE *f = fopen(path, "wb");
    if (!f) return false;
    bool ok = fwrite(bytes, 1, len, f) == len;
    return fclose(f) == 0 && ok;
}

/* the package on disk, compiled, loaded, and both taken off the disk again */
static id load(const void *model, size_t len, id *built_out) {
    static const char manifest[] =
        "{\"fileFormatVersion\":\"1.0.0\",\"itemInfoEntries\":{\"00000000-0000-0000-0000-000000000001\":{"
        "\"author\":\"com.apple.CoreML\",\"description\":\"CoreML Model Specification\",\"name\":\"model.mlmodel\","
        "\"path\":\"com.apple.CoreML/model.mlmodel\"}},\"rootModelIdentifier\":\"00000000-0000-0000-0000-000000000001\"}";
    const char *tmp = getenv("TMPDIR");
    char dir[900], p[1024];
    snprintf(dir, sizeof dir, "%s/zn-ane-XXXXXX", tmp && *tmp ? tmp : "/tmp");
    if (!mkdtemp(dir)) return NULL;
    char work[900];
    snprintf(work, sizeof work, "%s", dir);
    snprintf(dir, sizeof dir, "%s/m.mlpackage", work);
    if (mkdir(dir, 0700)) return NULL;
    static const char *const parts[] = {"Data", "Data/com.apple.CoreML"};
    bool ok = true;
    for (int i = 0; i < 2; i++) {
        snprintf(p, sizeof p, "%s/%s", dir, parts[i]);
        ok = ok && mkdir(p, 0700) == 0;
    }
    snprintf(p, sizeof p, "%s/Manifest.json", dir);
    ok = ok && put(p, manifest, sizeof manifest - 1);
    char mp[1024];
    snprintf(mp, sizeof mp, "%s/Data/com.apple.CoreML/model.mlmodel", dir);
    ok = ok && put(mp, model, len);

    id m = NULL, err = NULL;
    id files = M0(id, cls_("NSFileManager"), "defaultManager");
    id src = M1(id, cls_("NSURL"), "fileURLWithPath:", id, nsstr(dir));
    if (ok) {
        id built = M2(id, cls_("MLModel"), "compileModelAtURL:error:", id, src, id *, &err);
        if (!built) say("the model does not compile", err);
        else {
            id cfg = M0(id, M0(id, cls_("MLModelConfiguration"), "alloc"), "init");
            M1(void, cfg, "setComputeUnits:", NSInteger, 3 /* CPU and Neural Engine */);
            m = M3(id, cls_("MLModel"), "modelWithContentsOfURL:configuration:error:", id, built, id, cfg, id *, &err);
            if (!m) {
                say("the model does not load", err);
                M2(signed char, files, "removeItemAtURL:error:", id, built, id *, NULL);
            } else
                M0(id, m, "retain"), *built_out = M0(id, built, "retain");
            M0(void, cfg, "release");
        }
    }
    M2(signed char, files, "removeItemAtURL:error:", id, src, id *, NULL);
    rmdir(work);
    return m;
}

zn_ane *zn_ane_open(const void *model, size_t len, int n, int rows, int cols, const zn_ane *share) {
    if (!ready()) return NULL;
    void *ap = pool_push();
    zn_ane *a = calloc(1, sizeof *a);
    id x = NULL, y = NULL, err = NULL;
    bool ok = a && (a->model = load(model, len, &a->built)) && surface(n, cols, &a->pb[0], &x) && surface(n, rows, &a->pb[3], &y);
    for (int k = 0; ok && k < 2; k++)
        ok = share ? (a->pb[1 + k] = share->pb[1 + k], a->w[k] = share->w[k]) != NULL : surface(rows, cols, &a->pb[1 + k], &a->w[k]);
    id xv = ok ? M1(id, cls_("MLFeatureValue"), "featureValueWithMultiArray:", id, x) : NULL;
    for (int k = 0; ok && k < 2; k++) {
        id names[2] = {nsstr("x"), nsstr("w")};
        id values[2] = {xv, M1(id, cls_("MLFeatureValue"), "featureValueWithMultiArray:", id, a->w[k])};
        id dict = M3(id, cls_("NSDictionary"), "dictionaryWithObjects:forKeys:count:", id *, values, id *, names, NSInteger, 2);
        a->in[k] = M2(id, M0(id, cls_("MLDictionaryFeatureProvider"), "alloc"), "initWithDictionary:error:", id, dict, id *, &err);
        ok = a->in[k] != NULL;
    }
    if (ok) {
        a->opt = M0(id, M0(id, cls_("MLPredictionOptions"), "alloc"), "init");
        M1(void, a->opt, "setOutputBackings:", id, dictionary(nsstr("y"), y));
        ok = a->opt != NULL;
    }
    pool_pop(ap);
    if (!ok) { /* (what was made stays: a failed open is asked once a run) */
        free(a);
        return NULL;
    }
    return a;
}

void *zn_ane_map(zn_ane *a, int which, size_t *stride) {
    if (pb_lock(a->pb[which], 0)) return NULL;
    *stride = pb_stride(a->pb[which]);
    return pb_base(a->pb[which]);
}

void zn_ane_unmap(zn_ane *a, int which) { pb_unlock(a->pb[which], 0); }

bool zn_ane_run(zn_ane *a, int k) {
    void *ap = pool_push();
    id err = NULL;
    id out = M3(id, a->model, "predictionFromFeatures:options:error:", id, a->in[k], id, a->opt, id *, &err);
    bool ok = out != NULL;
    if (!ok) say("the call failed", err);
    else { /* the answer must be in our surface */
        id v = M1(id, out, "featureValueForName:", id, nsstr("y"));
        ok = M0(void *, M0(id, v, "multiArrayValue"), "pixelBuffer") == a->pb[3];
        if (!ok) zn_errf("zn: Neural Engine: the answer did not come in our surface\n");
    }
    if (a->built) {
        M2(signed char, M0(id, cls_("NSFileManager"), "defaultManager"), "removeItemAtURL:error:", id, a->built, id *, NULL);
        M0(void, a->built, "release");
        a->built = NULL;
    }
    pool_pop(ap);
    return ok;
}
#else
typedef int zn_ane_not_here;
#endif
