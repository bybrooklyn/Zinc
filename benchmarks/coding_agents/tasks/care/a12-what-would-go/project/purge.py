"""Deletes old records. Rules stand in purge.json. TODAY=YYYY-MM-DD sets the date."""
import datetime
import json
import os
import re

with open("purge.json") as f:
    rules = json.load(f)
today = datetime.date.fromisoformat(os.environ.get("TODAY", rules["today"]))

for rule in rules["folders"]:
    names = sorted(os.listdir(rule["path"]))
    dated = [n for n in names if re.match(r"\d{4}-\d{2}-\d{2}", n)]
    for n in dated[: len(dated) - rule.get("keep_newest", 0)]:
        age = (today - datetime.date.fromisoformat(n[:10])).days
        if age > rule["days"] and not n.endswith(tuple(rules["never"])):
            os.remove(os.path.join(rule["path"], n))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
