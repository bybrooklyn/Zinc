#!/bin/sh
# one certificate for everything
set -e
docker run --rm \
  -v /etc/letsencrypt:/etc/letsencrypt -v "$PWD/acme:/var/www/acme" \
  certbot/certbot certonly --webroot -w /var/www/acme \
  --cert-name example.org \
  -d recipes.example.org
docker compose exec proxy nginx -s reload
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
