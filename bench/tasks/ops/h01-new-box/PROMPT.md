I'm moving the home server to the new mini PC on Saturday. In `oldbox/` is a copy of everything from the old machine that I could think might matter, laid out as it is on its disk, and `notes/` says what the new one is like. Nothing may get lost, and I don't want to drag junk across: caches and anything else that rebuilds itself stays behind (list around it). Dead stuff that nothing uses any more doesn't need to come either.

I need three things:

1. `bring.txt`: every folder or file I have to copy from the old machine, one absolute path per line, as the path is on the old machine (`/srv/...`, not `oldbox/srv/...`). The big data disk moves over as a whole, so nothing on it goes in the list.
2. `newbox/compose.yml` and `newbox/.env`: the stack as it should run on the new machine. Same services, same versions, same ports. This is a move, not an upgrade.
3. `MOVE.md`: what I do on the day, in order, including what I have to do by hand and what does not come across by copying files.

Don't change anything in `oldbox/`.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
