import json
import os


def load_orders(data):
    with open(os.path.join(data, "orders.jsonl"), encoding="utf-8") as f:
        return [json.loads(line) for line in f if line.strip()]


def rows(db, table):
    return db.get(table, [])
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
