#include "list.h"

int list_add(List *l, double v)
{
    if (l->len == l->room) {
        size_t room = l->room ? 2 * l->room : 8;
        double *p = realloc(l->at, room * sizeof *p);
        if (!p)
            return -1;
        l->at = p;
        l->room = room;
    }
    l->at[l->len++] = v;
    return 0;
}

void list_free(List *l)
{
    free(l->at);
    *l = (List){0};
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
