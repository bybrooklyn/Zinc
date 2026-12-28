#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "roster.h"

/* TODO: a hash table some day, this is fine for a club */

static char *copy_text(const char *s, size_t n)
{
    char *p = malloc(n);
    if (p) memcpy(p, s, n);
    return p;
}

void roster_init(Roster *r)
{
    memset(r, 0, sizeof *r);
}

static void member_free(Member *m)
{
    free(m->name);
    for (size_t i = 0; i < m->ntags; i++) free(m->tags[i]);
}

void roster_free(Roster *r)
{
    for (size_t i = 0; i < r->len; i++) member_free(&r->items[i]);
    free(r->items);
    roster_init(r);
}

static Member *find(Roster *r, const char *name)
{
    for (size_t i = 0; i < r->len; i++)
        if (strcmp(r->items[i].name, name) == 0) return &r->items[i];
    return NULL;
}

Member *roster_get(Roster *r, const char *name)
{
    Member *m = find(r, name);
    if (m) return m;
    if (r->len == r->cap) {
        size_t cap = r->cap ? r->cap * 2 : 4;
        Member *items = realloc(r->items, cap * sizeof *items);
        if (!items) return NULL;
        r->items = items;
        r->cap = cap;
    }
    m = &r->items[r->len];
    memset(m, 0, sizeof *m);
    m->name = copy_text(name, strlen(name));
    if (!m->name) return NULL;
    r->len++;
    return m;
}

int member_tag(Member *m, const char *tag)
{
    for (size_t i = 0; i < m->ntags; i++)
        if (strcmp(m->tags[i], tag) == 0) return 0;
    char **tags = realloc(m->tags, (m->ntags + 1) * sizeof *tags);
    if (!tags) return -1;
    m->tags = tags;
    m->tags[m->ntags] = copy_text(tag, strlen(tag) + 1);
    if (!m->tags[m->ntags]) return -1;
    m->ntags++;
    return 0;
}

int roster_line(Roster *r, const char *line)
{
    char name[32];
    const char *a = strchr(line, ';');
    if (!a || a == line) return -1;
    const char *b = strchr(a + 1, ';');
    if (!b) return -1;
    char *end;
    long minutes = strtol(a + 1, &end, 10);
    if (end != b || end == a + 1 || minutes < 0) return -1;
    size_t n = (size_t)(a - line);
    if (n > sizeof name) n = sizeof name;
    memcpy(name, line, n);
    name[n] = '\0';

    Member *m = roster_get(r, name);
    if (!m) return -1;
    m->minutes += minutes;

    char *tags = copy_text(b + 1, strlen(b + 1) + 1);
    if (!tags) return -1;
    for (char *t = strtok(tags, ","); t; t = strtok(NULL, ","))
        member_tag(m, t);
    free(tags);
    return 0;
}

int roster_load(Roster *r, const char *path)
{
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    char line[128];
    int bad = 0;
    while (fgets(line, sizeof line, f)) {
        line[strlen(line) - 1] = '\0';
        if (line[0] == '\0' || line[0] == '#') continue;
        if (roster_line(r, line) != 0) bad++;
    }
    fclose(f);
    return bad;
}

/* two spellings of one person */
void roster_merge(Roster *r, const char *from, const char *into)
{
    Member *src = find(r, from);
    if (!src) return;
    Member *dst = roster_get(r, into);
    if (!dst) return;
    dst->minutes += src->minutes;
    for (size_t i = 0; i < src->ntags; i++)
        member_tag(dst, src->tags[i]);
    member_free(src);
    size_t at = (size_t)(src - r->items);
    memmove(src, src + 1, (r->len - at) * sizeof *src);
    r->len--;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
