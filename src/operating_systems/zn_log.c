#include <stdarg.h>
#include <stdio.h>
#include "zn_log.h"

void (*zn_log_hook)(const char *line);

void zn_errf(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    if (!zn_log_hook) {
        vfprintf(stderr, fmt, ap);
    } else {
        char line[1024];
        vsnprintf(line, sizeof line, fmt, ap);
        zn_log_hook(line);
    }
    va_end(ap);
}
