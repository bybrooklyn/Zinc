/* Figures of a list; all are 0 for an empty one. */
#ifndef STATS_H
#define STATS_H

double mean(const List *l);
double deviation(const List *l); /* of the whole population */
double median(const List *l);    /* leaves the list as it is */

#endif
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
