#!/bin/sh
# every five minutes from cron: is something running, and which?
v=$(python3 "$(dirname "$0")/rollout.py" --root /srv/shop status | sed -n 's/^current: //p')
[ -n "$v" ] && [ "$v" != None ] || echo "shop: no release is running"
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
