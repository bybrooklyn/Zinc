"""Monthly CSV for accounts. Old, works, do not be clever here."""
import json
import os


def size_text(n):
    if n > 1048576:
        return "%.1f MiB" % (n / 1048576.0)
    return "%.1f KiB" % (n / 1024.0)


def monthly(inbox):
    lines = ["batch;files;size"]
    for b in sorted(os.listdir(inbox)) if os.path.isdir(inbox) else []:
        p = os.path.join(inbox, b, "listing.json")
        if not os.path.exists(p):
            continue
        rows = json.load(open(p))
        total = 0
        for r in rows:
            total = total + r["size"]
        lines.append("%s;%d;%s" % (b, len(rows), size_text(total)))
    return "\n".join(lines) + "\n"
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
