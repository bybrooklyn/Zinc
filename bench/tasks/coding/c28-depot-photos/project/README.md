# depot

Delivery photos and damage notes, from the handhelds on the loading dock to the desk computer.

    handheld                         desk computer
    depot send  ---- one socket ---> depot intake ---> inbox/<batch>/...

The handhelds are not ours alone (drivers from other firms borrow them), so the desk side trusts nothing it is sent:
no name may lead out of the batch folder, nothing is written twice, the limits of depot.ini hold, and a batch that is
refused leaves nothing behind. Every accepted batch gets a listing.json with the size and SHA-256 of each file.

    python3 -m depot intake --socket /run/depot.sock --into inbox/b1 --ready /run/depot.ready
    python3 -m depot send --to /run/depot.sock  today/  notes.txt
    python3 -m depot report inbox            (the old monthly CSV, still used by accounts)

Folders arrive as they are on the handheld. Tests: python3 -m unittest

Old: resume of a broken upload was started (depot/resume.py) and never finished. Leave it for now.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
