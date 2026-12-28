/* The Neural Engine through Core ML (ane_hal.c). Apple only. */
#include <stdbool.h>
#include <stddef.h>

typedef struct zn_ane zn_ane;
/* A model of y = x w^T from model.mlmodel's bytes: n tokens, rows x cols weights, all fp16 in
 * IOSurfaces; with `share` (the same rows and cols) its w is this model's too. NULL (and why on
 * stderr) where this Mac or its Core ML cannot. */
zn_ane *zn_ane_open(const void *model, size_t len, int n, int rows, int cols, const zn_ane *share);
/* which: 0 x [n][cols], 1 and 2 the two weight surfaces [rows][cols] (one can be filled while the
 * other is read), 3 y [n][rows]; *stride: bytes from one row to the next. Locked for the processor
 * until zn_ane_unmap. */
void *zn_ane_map(zn_ane *a, int which, size_t *stride);
void zn_ane_unmap(zn_ane *a, int which);
/* y = x w^T with weight surface k (0 or 1); may be called from any one thread at a time */
bool zn_ane_run(zn_ane *a, int k);
