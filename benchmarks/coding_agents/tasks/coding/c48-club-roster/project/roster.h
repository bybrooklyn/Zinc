#ifndef ROSTER_H
#define ROSTER_H
#include <stddef.h>

typedef struct {
    char *name;
    char **tags;
    size_t ntags;
    long minutes;
} Member;

typedef struct {
    Member *items;
    size_t len, cap;
} Roster;

void roster_init(Roster *r);
void roster_free(Roster *r);
/* The member of that name, added when new. NULL only without memory. The pointer is good until the next roster_get. */
Member *roster_get(Roster *r, const char *name);
int member_tag(Member *m, const char *tag);

/* One line: name;minutes;tag,tag,...   Returns 0, or -1 for a line that does not fit (nothing is changed then). */
int roster_line(Roster *r, const char *line);
/* All lines of a file. Returns the number of bad lines, or -1 when the file cannot be read. */
int roster_load(Roster *r, const char *path);
void roster_merge(Roster *r, const char *from, const char *into);

#endif
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
