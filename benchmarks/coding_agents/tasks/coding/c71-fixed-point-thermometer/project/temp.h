#include <stdint.h>

/* The thermometer's chip: no floating point unit, 2 KiB of RAM, int is 16 bits there.
   A reading is raw ADC counts 0..4095. Temperature in hundredths of a degree C is
       t = raw * 16500 / 4095 - 4000           (so -40.00 .. 125.00)
   rounded to the nearest hundredth. */
int16_t to_centi(uint16_t raw);

/* Exponential smoothing with factor 1/16: y += (x - y) / 16, kept exact enough that a steady
   input is reached to within one hundredth, from above and from below. Call filter_start first. */
void filter_start(int16_t first);
int16_t filter(int16_t x);

/* Writes t as text, e.g. -5 -> "-0.05", 2150 -> "21.50". out has room for 8 bytes. */
void format_centi(int16_t t, char *out);
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
