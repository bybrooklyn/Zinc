"""Settings: built-in defaults, then settings.ini on top."""
import configparser
import os

DEFAULTS = {
    "rates": {"court1": 1400, "court2": 1400, "court3": 1200, "studio": 2000, "default": 1500},
    "surcharge": {"evening_from": 17, "evening_percent": 25, "weekend_percent": 15},
    "discount": {"junior_percent": 30, "family_percent": 10},
    "rounding": {"step": 10},
    "cancel": {"hours": 24, "late_fee_percent": 50},
    "booking": {"max_advance_days": 60, "max_minutes": 180, "opens": 8, "closes": 22},
    "mail": {"sender": "desk@hall.example", "footer": "See you on court"},
}


def load(path=None):
    path = path or os.environ.get("HALL_SETTINGS", "settings.ini")
    cfg = {section: dict(values) for section, values in DEFAULTS.items()}
    parser = configparser.ConfigParser()
    parser.read(path)
    for section in parser.sections():
        target = cfg.setdefault(section, {})
        for key, value in parser.items(section):
            target[key] = int(value) if value.lstrip("-").isdigit() else value
    return cfg
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
