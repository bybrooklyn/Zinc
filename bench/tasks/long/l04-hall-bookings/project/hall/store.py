import json
import os


def path():
    return os.environ.get("HALL_DB") or os.path.join(os.path.dirname(os.path.dirname(__file__)), "data", "bookings.json")


def load(where=None):
    where = where or path()
    if not os.path.exists(where):
        return []
    with open(where) as f:
        return json.load(f)


def save(rows, where=None):
    where = where or path()
    os.makedirs(os.path.dirname(where) or ".", exist_ok=True)
    with open(where + ".new", "w") as f:
        json.dump(rows, f, indent=0)
    os.replace(where + ".new", where)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
