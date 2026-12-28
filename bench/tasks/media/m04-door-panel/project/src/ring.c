#include "ring.h"

/* one writer (the interrupt), one reader (the main loop) */
void ring_put(struct ring *r, char c)
{
    r->buf[r->head] = c;
    r->head = (uint8_t)((r->head + 1) % RING_SIZE);
}

bool ring_get(struct ring *r, char *c)
{
    if (r->head == r->tail)
        return false;
    *c = r->buf[r->tail];
    r->tail = (uint8_t)((r->tail + 1) % RING_SIZE);
    return true;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
