# Parcel lockers

`bun server.ts` serves on PORT (8080). DATA_DIR (default `data`) holds `parcels.json` and `labels/`.

- `GET /health`                 the monitoring asks every few seconds
- `POST /parcels`               `{"locker": "A3", "name": "Sam"}`
- `GET /parcels?locker=A3`      all, or the ones of one locker
- `GET /parcels/7`
- `GET /labels/A3.txt`          a printed label

Tests: `bun test`. `start({ port, dir })` is what the tests use; `port: 0` means any free port.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
