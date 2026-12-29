"""Sends the weekly mail."""
from dates import week_start


def subject(day):
    return f"News, week of {week_start(day)}"


def body(items):
    return "\n".join(f"- {i}" for i in items)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
