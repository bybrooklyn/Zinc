#!/bin/sh
# copies the checkout to the server's release folder and restarts the service
set -eu
: "${DEPLOY_TOKEN:?no token}"
rsync -a --delete --exclude .git ./ deploy@rooms.example.com:/srv/roomdesk/current/
curl -fsS -X POST -H "Authorization: Bearer $DEPLOY_TOKEN" https://rooms.example.com:8443/restart
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
