"""Coldest and warmest point per time, for the advice letter.  python3 report.py out.csv"""
import csv
import sys

by_time = {}
with open(sys.argv[1]) as f:
    for row in csv.DictReader(f):
        by_time.setdefault(float(row['time_s']), []).append(float(row['temp_c']))
for t, temps in sorted(by_time.items()):
    print(f'{t / 3600:8.2f} h  min {min(temps):6.2f}  max {max(temps):6.2f}')
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
