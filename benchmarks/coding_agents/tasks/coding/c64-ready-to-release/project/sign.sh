#!/bin/sh
# signs dist/ with the release key
[ -n "$RELEASE_KEY" ] && [ -f "$RELEASE_KEY" ] || { echo "sign: RELEASE_KEY is not set: only the maintainer has the key" >&2; exit 2; }
mkdir -p dist && tar -cf dist/library.tar library.py VERSION && openssl dgst -sha256 -sign "$RELEASE_KEY" -out dist/library.tar.sig dist/library.tar
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
