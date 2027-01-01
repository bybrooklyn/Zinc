"""Attic: what it costs and what is in it. The agreed prices are in docs/tariffs.md."""

NAME = "Attic"
CAPACITY = 65
HOURLY = 2400            # pence for an hour
EVENING_FROM = "19:00"
EVENING_EXTRA = 500      # pence on top, per hour from EVENING_FROM
WEEKEND_EXTRA = 200      # pence on top, per hour on Saturday and Sunday

FEATURES = (
    "step-free entrance",
    "stacking chairs",
    "piano",
    "whiteboard",
    "blackout blinds",
    "PA system",
)

NOTES = (
    "Please stack chairs no higher than six.",
    "The fire door must never be wedged open.",
    "The radiator under the window sticks in cold weather.",
    "Bins go out on the evening before collection.",
)

OPENS, SHUTS = "07:00", "23:59"


def has(feature):
    return feature.lower() in (f.lower() for f in FEATURES)


def fits(people):
    """Whether so many people may be in here."""
    return 0 < people <= CAPACITY


def describe():
    """The text for the website and the printed leaflet."""
    lines = [f"{NAME} (up to {CAPACITY} people)"]
    if FEATURES:
        lines.append("Has: " + ", ".join(FEATURES) + ".")
    lines.append(f"Open {OPENS} to {SHUTS}.")
    return "\n".join(lines)


def open_at(clock):
    """Whether the room is open at "14:30"; the website greys out the other times."""
    return OPENS <= clock < SHUTS


def leaflet_row():
    """One row of the printed price leaflet, in pounds."""
    pounds = lambda pence: f"{pence // 100}.{pence % 100:02d}"
    return [NAME, str(CAPACITY), pounds(HOURLY), pounds(EVENING_EXTRA), pounds(WEEKEND_EXTRA)]


def suits(people, wanted=()):
    """For the "find me a room" box on the website."""
    return fits(people) and all(has(w) for w in wanted)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
