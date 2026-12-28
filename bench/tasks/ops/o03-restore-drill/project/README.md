# Studio

Members, bookings and invoices of a pottery studio. Python, no packages.

## The data folder

    app.db           the database (WAL mode; the desk program keeps it open all day)
    uploads/         photos of members' pieces, in whatever format their phones send
    invoices/        issued invoices; we have to keep them for years
    var/secret.key   phone numbers in the database are encrypted with it; there is no other copy
    cache/           thumbnails, rebuilt when missing

A restore has to give a working studio with nothing to be fetched from elsewhere.

## Backups

    python3 ops/backup.py --data DIR --dest BACKUPS [--date YYYY-MM-DD]
    python3 ops/restore.py --from BACKUPS/FILE --data DIR

`--date` is today unless given. Each run leaves one new backup file in BACKUPS. `ops/nightly.sh` runs it at night.

How long we keep them:

- every backup of the last 7 days, today included;
- for each of the last 4 calendar weeks (Monday to Sunday, this one included) the newest one;
- for each of the last 12 calendar months (this one included) the newest one;
- nothing else.

`restore.py` puts the data folder back to what it was. With a backup file that it cannot read completely it must
leave the folder as it is.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
