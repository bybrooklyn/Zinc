import csv

from levels_old import mean_by_month

with open("levels.csv", newline="") as f:
    for month, mean in mean_by_month(list(csv.DictReader(f))):
        print(month, f"{mean:.1f}")
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
