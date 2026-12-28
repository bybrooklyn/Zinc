# Room bookings (Deno)

`deno test`, `deno check *.ts`.

A booking is requested, then paid, then done. A requested or paid booking can be cancelled; a cancelled or finished one cannot.
Only a requested booking can be paid, only a paid one finished. Cancelling keeps what was paid on record, but cancelled money is paid back and is no revenue.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
