import hashlib
import json
import os

NAME = "listing.json"


def write(root):
    rows = []
    for folder, _, names in os.walk(root):
        for n in names:
            p = os.path.join(folder, n)
            rel = os.path.relpath(p, root).replace(os.sep, "/")
            if rel == NAME:
                continue
            with open(p, "rb") as f:
                digest = hashlib.file_digest(f, "sha256").hexdigest()
            rows.append({"file": rel, "size": os.path.getsize(p), "sha256": digest})
    rows.sort(key=lambda r: r["file"])
    with open(os.path.join(root, NAME), "w") as f:
        json.dump(rows, f, indent=1)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
