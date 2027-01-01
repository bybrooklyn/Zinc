"""The product list. The office edits products.csv by hand during the day."""
import csv
import os


def lookup(data, code):
    """The product with this code, or None."""
    found = None
    with open(os.path.join(data, "products.csv"), newline="", encoding="utf-8") as f:
        for row in csv.DictReader(f):
            if row["code"] == code:
                found = row
    return found
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
