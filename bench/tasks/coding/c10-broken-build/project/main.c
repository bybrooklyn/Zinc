#include <stdio.h>
#include <stdlib.h>

#include "list.h"
#include "stats.h"

int main(int argc, char **argv)
{
    List l = {0};
    for (int i = 1; i < argc; i++) {
        char *end;
        double v = strtod(argv[i], &end);
        if (end == argv[i] || *end) {
            fprintf(stderr, "stats: not a number: %s\n", argv[i]);
            list_free(&l);
            return 2;
        }
        if (list_add(&l, v))
            return 1;
    }
    printf("n=%zu mean=%.3f sd=%.3f median=%.3f\n", l.len, mean(&l), deviation(&l), median(&l));
    list_free(&l);
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
