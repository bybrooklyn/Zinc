# Clubhouse door panel

    src/app.c        what the panel does; app_poll() runs in the main loop, app_uart_isr() on every received byte
    src/ring.c       the receive buffer between the two
    src/hal.h        everything the code asks of the board
    src/hal_board.c  the real board (built by the flash script on the club laptop, not here)
    test/            a pretend board and the tests: make test
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
