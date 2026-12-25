#!/bin/bash
# the sales of the week as bars
set -e
cd "$(dirname "$0")"
barline --width 30 week.csv
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
