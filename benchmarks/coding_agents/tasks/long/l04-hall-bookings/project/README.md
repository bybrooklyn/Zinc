# Fernbank centre bookings

`python3 -m hall.cli` for the desk. `hall.pricing.price(venue, date, start, end, charity)` is what the invoice script calls, and
`hall.bookings.add(rows, venue, date, start, end, who, charity)` what the website calls: keep both as they are.
Data is in data/bookings.json (HALL_DB names another file). Logs from the live machine are copied into logs/ now and then.
A booking may run past midnight: 22:00 to 02:00 ends the next day.
Tests: `python3 -m unittest -q`
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
