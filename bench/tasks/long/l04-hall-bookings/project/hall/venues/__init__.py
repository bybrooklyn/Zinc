import importlib

IDS = (
    "main_hall",
    "annex",
    "studio_one",
    "studio_two",
    "kitchen",
    "library_room",
    "garden_room",
    "workshop",
    "dance_floor",
    "meeting_a",
    "meeting_b",
    "meeting_c",
    "attic",
    "cellar_bar",
    "music_room",
    "pottery_shed",
    "sports_hall",
    "squash_court",
    "courtyard",
    "foyer",
    "stage",
    "green_room",
    "youth_room",
    "quiet_room",
    "board_room",
    "loft",
    "boathouse",
    "pavilion",
    "chapel_room",
    "print_room",
)


def get(venue):
    if venue not in IDS:
        raise KeyError(f"no such room: {venue}")
    return importlib.import_module(f"{__name__}.{venue}")
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
