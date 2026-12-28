#!/bin/sh
# end of day: price the day's parcels and keep the slip
cd "$(dirname "$0")"
mkdir -p slips
bin/postrate < data/today.txt > "slips/$(date +%F).txt"
cat "slips/$(date +%F).txt"
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
