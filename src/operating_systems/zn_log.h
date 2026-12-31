// The C files' stderr: the embedding program's log when there is one (zn_log.c).
#pragma once
extern void (*zn_log_hook)(const char *line);
void zn_errf(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
