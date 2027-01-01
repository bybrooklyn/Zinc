"""What the settings window shows and does."""
import json
import os

from .daemon import read_raw
from .defaults import DEFAULTS


class Panel:
    def __init__(self, path):
        self.path = path
        self.message = ""
        self.stored = read_raw(path)
        self.saved = {k: self.stored.get(k) or v for k, v in DEFAULTS.items()}
        self.shown = self.saved

    def set(self, key, value):
        if key not in DEFAULTS:
            raise KeyError(key)
        self.shown[key] = value
        self.message = ""

    def toggle_day(self, day):
        days = self.shown["quiet_days"]
        if day in days:
            days.remove(day)
        else:
            days.append(day)
        self.message = ""

    def save(self):
        data = dict(self.stored)
        data.update(self.shown)
        try:
            os.makedirs(os.path.dirname(self.path) or ".", exist_ok=True)
            with open(self.path, "w", encoding="utf-8") as f:
                json.dump(data, f, indent=1)
        except OSError as e:
            print("settings:", e)
        self.message = "Saved."
        return True

    def cancel(self):
        self.shown = self.saved
        self.message = ""

    def reset(self):
        self.shown = dict(DEFAULTS)
        self.message = "Defaults restored."
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
