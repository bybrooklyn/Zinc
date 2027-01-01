#!/bin/sh
# start the house
set -e
cd "$(dirname "$0")"
for d in stacks/*/; do
    (cd "$d" && docker compose up -d)
done
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
