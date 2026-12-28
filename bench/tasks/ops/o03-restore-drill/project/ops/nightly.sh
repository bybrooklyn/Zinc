#!/bin/sh
# from cron at 02:10
cd "$(dirname "$0")/.."
python3 ops/backup.py --data /srv/studio/data --dest /mnt/backup/studio >> /var/log/studio-backup.log 2>&1
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
