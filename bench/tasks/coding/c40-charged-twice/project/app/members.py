import json
import os


def load(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def save(path, everyone):
    with open(path, "w", encoding="utf-8") as f:
        json.dump(everyone, f, indent=1)


class Ledger:
    """What we believe was paid."""

    def __init__(self, path=None):
        self.path = path
        self.entries = []
        if path and os.path.exists(path):
            self.entries = load(path)

    def add(self, member_id, cents, day, charge):
        self.entries.append({"member": member_id, "cents": cents, "day": day, "charge": charge})
        if self.path:
            save(self.path, self.entries)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
