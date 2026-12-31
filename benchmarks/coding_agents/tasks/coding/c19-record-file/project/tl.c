#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* See SPEC.md. */

int main(int argc, char **argv)
{
    if (argc != 2 || (strcmp(argv[1], "dump") && strcmp(argv[1], "pack"))) {
        fprintf(stderr, "usage: tl dump | tl pack\n");
        return 2;
    }
    fprintf(stderr, "tl: not written yet\n");
    return 2;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
