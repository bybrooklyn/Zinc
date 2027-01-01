#include <string.h>

#include "app.h"
#include "hal.h"
#include "hal_fake.h"

uint32_t fake_now;
bool fake_button, fake_relay, fake_led;
char fake_sent[256];

void hal_init(void) { }
uint32_t hal_millis(void) { return fake_now; }
bool hal_button_raw(void) { return fake_button; }
void hal_relay(bool on) { fake_relay = on; }
void hal_led(bool on) { fake_led = on; }
void hal_uart_write(const char *s) { strncat(fake_sent, s, sizeof fake_sent - strlen(fake_sent) - 1); }

void fake_run(uint32_t ms)
{
    while (ms--) {
        fake_now++;
        app_poll();
    }
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
