#!/bin/sh
# goes back to the release before this one
set -eu
cd "$(dirname "$0")/../srv/releases"
prev=$(cat PREVIOUS)
[ -d "$prev" ] || { echo "no such release: $prev" >&2; exit 1; }
ln -sfn "$prev" current
echo "now running $prev"
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
