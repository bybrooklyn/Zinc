#ifndef HAL_H
#define HAL_H
#include <stdbool.h>
#include <stdint.h>

void hal_init(void);
uint32_t hal_millis(void);          /* since power on, wraps */
bool hal_button_raw(void);          /* true while the contact is closed; not filtered */
void hal_relay(bool unlocked);
void hal_led(bool on);
void hal_uart_write(const char *s); /* blocks until sent */

#endif
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
