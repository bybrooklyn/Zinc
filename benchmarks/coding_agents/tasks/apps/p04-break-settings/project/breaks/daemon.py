"""The background part. Reads the settings file again before every reminder."""
import json

from .defaults import DEFAULTS


def read_raw(path):
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _number(value, low, high, fallback):
    try:
        return max(low, min(high, int(value)))
    except (TypeError, ValueError):
        return fallback


def load(path):
    """The settings as the reminders use them."""
    raw = read_raw(path)
    cfg = {k: raw.get(k, v) for k, v in DEFAULTS.items()}
    if "every_minutes" not in raw and "interval" in raw:
        # version 1 kept seconds
        cfg["every_minutes"] = _number(raw["interval"], 0, 10**9, 1800) // 60
    cfg["every_minutes"] = _number(cfg["every_minutes"], 5, 240, DEFAULTS["every_minutes"])
    cfg["length_minutes"] = _number(cfg["length_minutes"], 1, 60, DEFAULTS["length_minutes"])
    cfg["volume"] = _number(cfg["volume"], 0, 100, DEFAULTS["volume"])
    cfg["sound"] = bool(cfg["sound"])
    cfg["quiet_days"] = list(cfg["quiet_days"])
    return cfg


def snooze(path, until):
    raw = read_raw(path)
    raw["snooze_until"] = until
    with open(path, "w", encoding="utf-8") as f:
        json.dump(raw, f, indent=1)


def due(cfg, day, minutes_since_break, snoozed=False):
    if snoozed or day in cfg["quiet_days"]:
        return False
    return minutes_since_break >= cfg["every_minutes"]
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
