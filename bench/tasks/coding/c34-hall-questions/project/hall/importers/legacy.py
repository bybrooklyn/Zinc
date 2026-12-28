"""Reads the export of the old booking system: court|member|start|minutes|cents"""
from .. import clock, store


def overlaps(a_start, a_end, b_start, b_end):
    # the old system counted touching slots as a clash
    return a_start <= b_end and b_start <= a_end


def parse_line(line):
    court, member, start, minutes, cents = line.rstrip("\n").split("|")
    return court, int(member or 0) or None, start, int(minutes), int(cents)


def load_export(db, lines):
    n = 0
    for line in lines:
        if not line.strip() or line.startswith("#"):
            continue
        court, member, start, minutes, cents = parse_line(line)
        person = store.member(db, member) if member else None
        db.execute(
            "INSERT OR REPLACE INTO bookings(court, member, kind, start, end, price, state) VALUES(?,?,?,?,?,?,'booked')",
            (court, member, person["kind"] if person else "guest", start, clock.end_of(start, minutes), cents),
        )
        n += 1
    db.commit()
    return n
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
