#!/bin/sh
# tells the DNS provider when our address changes
TOKEN=$(cat /etc/home-secrets/dns-token)
NOW=$(curl -fs https://ip.example.net/plain) || exit 0
[ "$NOW" = "$(cat /var/tmp/last-ip 2>/dev/null)" ] && exit 0
curl -fs -X PATCH -H "Authorization: Bearer $TOKEN" -d "content=$NOW" https://dns.example.net/v1/records/home && echo "$NOW" > /var/tmp/last-ip
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
