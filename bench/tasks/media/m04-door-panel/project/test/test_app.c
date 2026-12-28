#include <assert.h>
#include <stdio.h>
#include <string.h>

#include "app.h"
#include "hal_fake.h"

static void send(const char *s)
{
    while (*s)
        app_uart_isr(*s++);
}

int main(void)
{
    app_init();

    fake_button = true;
    fake_run(200);
    fake_button = false;
    fake_run(100);
    assert(fake_relay);
    fake_run(5000);
    assert(!fake_relay);

    send("STATUS\n");
    fake_run(5);
    assert(strcmp(fake_sent, "LOCKED 1\n") == 0);

    puts("ok");
    return 0;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
