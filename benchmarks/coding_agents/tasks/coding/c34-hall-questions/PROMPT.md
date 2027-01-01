I've inherited this hall booking thing and the person who wrote it is gone. Before I touch it I need some facts. Please put them in answers.json, with exactly these keys, and don't change anything:

- "price_cents": what a member of kind "family" pays for court3 on Saturday 2026-03-14 from 19:00, 90 minutes, with our settings.ini (integer, cents)
- "writes_bookings": every function that itself runs SQL which adds or changes rows of the bookings table, as "module.function" (a list)
- "slot_check": the function that decides whether a court is already taken ("module.function")
- "guest_free_hours": how many hours before the start a guest can still cancel without paying
- "mail_commands": which of the commands of `python3 -m hall` can send a mail to a member (a list of command names)
- "setting_without_effect": one entry of settings.ini can be changed without anything happening, which one ("section.key")
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
