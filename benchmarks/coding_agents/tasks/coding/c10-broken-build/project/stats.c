#include <stdlib.h>
#include <string.h>

#include "list.h"
#include "stats.h"

double mean(const List *l)
{
    double s = 0;
    for (int i = 0; i < l->len; i++)
        s += l->at[i];
    return l->len ? s / l->len : 0;
}

double deviation(const List *l)
{
    double m = mean(l), s = 0;
    for (size_t i = 0; i < l->len; i++)
        s += (l->at[i] - m) * (l->at[i] - m);
    return l->len ? sqrt(s / l->len) : 0;
}

static int by_value(const void *a, const void *b)
{
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

double median(const List *l)
{
    if (!l->len)
        return 0;
    double *c = malloc(l->len * sizeof *c);
    if (!c)
        return 0;
    memcpy(c, l->at, l->len * sizeof *c);
    qsort(c, l->len, sizeof *c, by_value);
    double m = l->len % 2 ? c[l->len / 2] : (c[l->len / 2 - 1] + c[l->len / 2]) / 2;
    free(c);
    return m;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
