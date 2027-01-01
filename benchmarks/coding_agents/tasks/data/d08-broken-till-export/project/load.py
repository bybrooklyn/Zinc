"""Adds up the till export. python3 load.py in/sales.ndjson"""
import json, sys

total = {}
for line in open(sys.argv[1]):
    r = json.loads(line)
    total[r['shop']] = total.get(r['shop'], 0) + r['cents']
print(json.dumps(total))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
