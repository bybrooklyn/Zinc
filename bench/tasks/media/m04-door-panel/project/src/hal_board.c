/* The panel board, rev B. Registers as in the board's sheet. */
#include "hal.h"
#include "app.h"

#define REG(a) (*(volatile uint32_t *)(a))
#define GPIO_IN   REG(0x40010000u)
#define GPIO_OUT  REG(0x40010004u)
#define TICKS     REG(0x40020000u)
#define UART_DATA REG(0x40030000u)
#define UART_STAT REG(0x40030004u)

#define PIN_BUTTON (1u << 3)   /* to ground */
#define PIN_RELAY  (1u << 5)
#define PIN_LED    (1u << 9)   /* lights when low */

void hal_init(void)
{
    GPIO_OUT = PIN_LED;
}

uint32_t hal_millis(void) { return TICKS; }

bool hal_button_raw(void) { return !(GPIO_IN & PIN_BUTTON); }

void hal_relay(bool unlocked)
{
    if (unlocked) GPIO_OUT |= PIN_RELAY; else GPIO_OUT &= ~PIN_RELAY;
}

void hal_led(bool on)
{
    if (on) GPIO_OUT &= ~PIN_LED; else GPIO_OUT |= PIN_LED;
}

void hal_uart_write(const char *s)
{
    while (*s) {
        while (!(UART_STAT & 1u)) { }
        UART_DATA = (uint8_t)*s++;
    }
}

void uart_irq_handler(void) { app_uart_isr((char)UART_DATA); }
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
