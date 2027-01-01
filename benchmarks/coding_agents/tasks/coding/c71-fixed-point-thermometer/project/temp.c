#include "temp.h"

int16_t to_centi(uint16_t raw) { (void)raw; return 0; }
void filter_start(int16_t first) { (void)first; }
int16_t filter(int16_t x) { (void)x; return 0; }
void format_centi(int16_t t, char *out) { (void)t; out[0] = 0; }
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
