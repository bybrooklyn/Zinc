# Putting a new version on the server

    python3 ops/rollout.py --root /srv/shop deploy VERSION
    python3 ops/rollout.py --root /srv/shop rollback
    python3 ops/rollout.py --root /srv/shop status

## What is under the root

    incoming/VERSION/     what the build machine delivers: the code, check.py, migrations/
    releases/VERSION/     releases that have been deployed
    current               link to the release that is running; the service starts `current/server.py`
    data/app.db           the database, shared by all releases
    state/                what the script remembers

## What the script promises

- `current` always points to a complete release, also while the script runs and when it is cut off at any
  moment (the machine has lost power twice this year).
- A `deploy` that was cut off is finished by running the same command again. No tidying by hand.
- Deploying the version that is running already changes nothing.
- `rollback` goes back to the release that ran before the current one. Running it a second time changes
  nothing more.
- `migrations/NNN_name.sql` are applied in the order of their numbers, each once, each wholly or not at all. The
  table `schema_version(n)` holds the numbers that are done. They only add things, so an older release runs on a
  newer database and `rollback` leaves the database alone.
- After the switch, `check.py` of the new release is run (with `APP_DB` set to the database). If it fails, the
  release from before runs again and the script exits with 1.
- Three releases are kept, the ones deployed last. The running one and the one `rollback` goes to are never
  removed.
- Only one rollout at a time: a second one refuses at once.

`status` prints `current: VERSION` and `previous: VERSION`; `ops/monitor.sh` reads that.

To try it: copy `example/` somewhere and use it as the root.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
