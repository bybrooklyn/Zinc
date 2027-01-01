#ifndef RING_H
#define RING_H
#include <stdbool.h>
#include <stdint.h>

#define RING_SIZE 32

struct ring {
    volatile uint8_t head, tail;
    char buf[RING_SIZE];
};

void ring_put(struct ring *r, char c);
bool ring_get(struct ring *r, char *c);

#endif
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
