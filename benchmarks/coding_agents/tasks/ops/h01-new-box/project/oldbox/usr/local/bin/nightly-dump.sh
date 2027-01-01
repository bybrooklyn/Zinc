#!/bin/sh
# dumps the databases, then sends them and the documents away
set -e
. /root/.backup.env
D=/var/tmp/dumps
mkdir -p "$D"
docker compose -f /srv/docker/compose.yml exec -T paperless-db pg_dumpall -U paperless > "$D/paperless.sql"
docker compose -f /srv/docker/compose.yml exec -T immich-db pg_dumpall -U immich > "$D/immich.sql"
restic backup "$D" /home/sam/Documents/paperless /srv/immich-upload /srv/family
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
