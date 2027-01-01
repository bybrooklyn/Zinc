# Hall bookings

    python3 report.py 2026-03-09      the list for the week, as we pin it up
    python3 -m unittest

Bookings are kept in bookings.csv. A line with `weekly` in the repeat column counts every week from its date on;
a single week can be struck out by adding a line with the same id, that week's date and the status `cancelled`.
An end that is earlier than the start means the booking runs past midnight (the youth lock-in, New Year, and so on).
The hall is open to members with a key at any hour.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
