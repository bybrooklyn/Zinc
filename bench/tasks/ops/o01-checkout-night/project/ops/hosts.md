# The machines

| host  | does                               | notes |
|-------|------------------------------------|-------|
| edge1 | proxy in front of everything       | logs carry their offset |
| app1  | the shop (checkout, seat maps)     | keeps local time, UTC+1 in winter; log lines have no zone |
| db1   | PostgreSQL for shows, seats, orders| server time zone set to UTC |
| work1 | emails, reconciling payments       | logs epoch seconds |

Every request gets an id at the edge (`req=`). The app passes it on as a comment on its SQL.

The app holds at most 20 database connections; a statement may run for 8 s.

`data/payments.csv` is the export from the payment provider (their clocks, UTC).
`data/orders.csv` is the orders table this morning. An order is the only thing that gets somebody tickets.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
