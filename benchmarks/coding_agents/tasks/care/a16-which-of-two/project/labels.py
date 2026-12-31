"""labels.py: writes labels.csv from members.csv, sorted by town and street."""
import csv

with open("members.csv", newline="") as f:
    members = list(csv.DictReader(f))
members.sort(key=lambda m: (m["town"], m["street"]))
with open("labels.csv", "w", newline="") as f:
    out = csv.writer(f, lineterminator="\n")
    for m in members:
        out.writerow([m["name"], m["street"], m["town"]])
print(len(members), "labels")
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
