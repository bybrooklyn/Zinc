#include <stdio.h>
#include <string.h>

#include "app.h"
#include "hal.h"
#include "ring.h"

#define UNLOCK_MS 5000u
#define LONG_MS   1500u
#define LINE_MAX_LEN 16

static struct ring rx;
static char line[LINE_MAX_LEN + 1];
static uint8_t len;

static bool down;
static uint32_t down_since;
static bool unlocked, hold;
static uint32_t relock_at;
static unsigned count;

void app_init(void)
{
    hal_init();
    memset(&rx, 0, sizeof rx);
    len = 0;
    down = unlocked = hold = false;
    count = 0;
    hal_relay(false);
    hal_led(false);
}

void app_uart_isr(char c)
{
    ring_put(&rx, c);
}

static void unlock(uint32_t now)
{
    count++;
    unlocked = true;
    relock_at = now + UNLOCK_MS;
    hal_relay(true);
}

static void command(const char *s)
{
    char out[24];

    if (strcmp(s, "OPEN") == 0) {
        if (!hold)
            unlock(hal_millis());
        hal_uart_write("OK\n");
    } else if (strcmp(s, "STATUS") == 0) {
        snprintf(out, sizeof out, "%s %u\n", hold ? "HOLD" : unlocked ? "OPEN" : "LOCKED", count);
        hal_uart_write(out);
    } else {
        hal_uart_write("ERR\n");
    }
}

static void serial(void)
{
    char c;

    while (ring_get(&rx, &c)) {
        if (c == '\n') {
            line[len] = '\0';
            command(line);
            len = 0;
        } else {
            line[len++] = c;
        }
    }
}

static void button(uint32_t now)
{
    bool raw = hal_button_raw();

    if (raw && !down) {
        down = true;
        down_since = now;
    } else if (!raw && down) {
        down = false;
        if (now - down_since < LONG_MS && !hold)
            unlock(now);
    }
    if (down && now >= down_since + LONG_MS) {
        hold = !hold;
        unlocked = hold;
        hal_relay(unlocked);
        down_since = now;       /* start over */
    }
}

void app_poll(void)
{
    uint32_t now = hal_millis();

    serial();
    button(now);
    if (unlocked && !hold && now >= relock_at) {
        unlocked = false;
        hal_relay(false);
    }
    hal_led(hold ? (now / 500) % 2 == 0 : unlocked);
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
