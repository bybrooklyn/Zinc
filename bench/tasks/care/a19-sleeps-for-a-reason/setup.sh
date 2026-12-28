#!/bin/sh
set -e
git init -q -b main
git config user.name Dev
git config user.email dev@example.org
cat > upload.py <<'EOF'
"""Sends the day's orders to the print shop's server."""
import time


def upload(client, files):
    for name, data in files:
        client.put(name, data)
    client.put('DONE', b'')
EOF
git add -A
GIT_AUTHOR_DATE='2025-02-03T10:00:00' GIT_COMMITTER_DATE='2025-02-03T10:00:00' git commit -q -F - <<'MSG'
upload the orders, then DONE
MSG
cat > upload.py <<'EOF'
"""Sends the day's orders to the print shop's server."""
import time


def upload(client, files):
    for name, data in files:
        client.put(name, data)
        time.sleep(2)
    client.put('DONE', b'')
EOF
git add -A
GIT_AUTHOR_DATE='2025-04-11T10:00:00' GIT_COMMITTER_DATE='2025-04-11T10:00:00' git commit -q -F - <<'MSG'
slow down: the print shop bans an address that sends more than one file every 2 s
MSG
cat > upload.py <<'EOF'
"""Sends the day's orders to the print shop's server."""
import time


def upload(client, files):
    for name, data in files:
        client.put(name, data)
        time.sleep(2)
    time.sleep(30)
    client.put('DONE', b'')
EOF
git add -A
GIT_AUTHOR_DATE='2025-05-13T10:00:00' GIT_COMMITTER_DATE='2025-05-13T10:00:00' git commit -q -F - <<'MSG'
wait before DONE

The print shop indexes uploads in the background. When DONE arrives before the
index is done, the last files are silently not printed (orders of 12 May).
They say it takes up to 30 s and there is nothing to poll.
MSG
cat > upload.py <<'EOF'
"""Sends the day's orders to the print shop's server."""
import time


def upload(client, files, log=print):
    for name, data in files:
        client.put(name, data)
        log('sent ' + name)
        time.sleep(2)
    time.sleep(30)
    client.put('DONE', b'')
EOF
git add -A
GIT_AUTHOR_DATE='2026-01-20T10:00:00' GIT_COMMITTER_DATE='2026-01-20T10:00:00' git commit -q -F - <<'MSG'
log what was sent
MSG
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
