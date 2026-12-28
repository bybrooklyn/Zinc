"""Music Room: what it costs and what is in it. The agreed prices are in docs/tariffs.md."""

NAME = "Music Room"
CAPACITY = 69
HOURLY = 1200            # pence for an hour
EVENING_FROM = "18:00"
EVENING_EXTRA = 300      # pence on top, per hour from EVENING_FROM
WEEKEND_EXTRA = 0      # pence on top, per hour on Saturday and Sunday

FEATURES = (
    "PA system",
    "step-free entrance",
    "piano",
    "projector",
    "blackout blinds",
    "stacking chairs",
)

NOTES = (
    "The radiator under the window sticks in cold weather.",
    "The floor was refinished two summers ago; no outdoor shoes.",
    "Bins go out on the evening before collection.",
    "Keys are kept at the desk and signed out by name.",
)

OPENS, SHUTS = "08:00", "22:00"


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
