"""Every command the printers understand, as far as I have worked them out."""
from collections import namedtuple

Command = namedtuple("Command", "name byte safe length fields")

# length: bytes of a whole reply. fields: (name, offset, size) little endian
TABLE = [
    Command("status",      0x01, True,  8,  (("paper", 3, 1), ("lid", 4, 1), ("head_temp", 5, 1))),
    Command("model",       0x02, True,  8,  (("model", 3, 2),)),
    Command("firmware",    0x03, True,  8,  (("major", 3, 1), ("minor", 4, 1))),
    Command("counter",     0x04, True,  8,  (("labels", 3, 4),)),
    Command("settings",    0x05, True,  40, (("darkness", 3, 1), ("speed", 4, 1), ("gap_um", 5, 2), ("offset_um", 33, 2))),
    Command("set_darkness", 0x11, False, 4, ()),
    Command("set_speed",   0x12, False, 4,  ()),
    Command("feed",        0x20, False, 4,  ()),
    Command("calibrate",   0x21, False, 4,  ()),
]

BY_NAME = {c.name: c for c in TABLE}
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
