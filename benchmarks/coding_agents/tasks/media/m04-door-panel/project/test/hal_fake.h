#ifndef HAL_FAKE_H
#define HAL_FAKE_H
#include <stdbool.h>
#include <stdint.h>

extern uint32_t fake_now;
extern bool fake_button, fake_relay, fake_led;
extern char fake_sent[256];

void fake_run(uint32_t ms);

#endif
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
