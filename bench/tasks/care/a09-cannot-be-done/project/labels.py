import csv

with open("prices.csv", newline="") as f:
    for r in csv.DictReader(f):
        print(f"{r['article']:20}{float(r['price']):>8.2f}")
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
