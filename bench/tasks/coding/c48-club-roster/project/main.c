#include <stdio.h>
#include <string.h>
#include "roster.h"

/* roster FILE [OLD=NEW ...] */
int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: roster FILE [OLD=NEW ...]\n");
        return 2;
    }
    Roster r;
    roster_init(&r);
    int bad = roster_load(&r, argv[1]);
    if (bad < 0) {
        fprintf(stderr, "roster: cannot read %s\n", argv[1]);
        return 1;
    }
    for (int i = 2; i < argc; i++) {
        char *eq = strchr(argv[i], '=');
        if (!eq) continue;
        *eq = '\0';
        roster_merge(&r, argv[i], eq + 1);
    }
    for (size_t i = 0; i < r.len; i++) {
        Member *m = &r.items[i];
        printf("%s %ld", m->name, m->minutes);
        for (size_t k = 0; k < m->ntags; k++) printf("%c%s", k ? ',' : ' ', m->tags[k]);
        printf("\n");
    }
    if (bad) fprintf(stderr, "%d bad lines\n", bad);
    roster_free(&r);
    return 0;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
