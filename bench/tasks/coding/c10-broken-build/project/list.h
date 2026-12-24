/* A growing list of numbers. */
typedef struct {
    double *at;
    size_t len, room;
} List;

int list_add(List *l, double v); /* 0, or -1 without memory */
void list_free(List *l);
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
