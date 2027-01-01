"""The rules around making and changing a booking."""
from . import clock, policy, pricing, store


class Refused(Exception):
    pass


def check_times(cfg, start, minutes):
    rules = cfg["booking"]
    hour = clock.parse(start).hour
    if minutes <= 0 or minutes > rules["max_minutes"]:
        raise Refused("that length cannot be booked")
    if hour < rules["opens"] or clock.parse(clock.end_of(start, minutes)).hour >= rules["closes"]:
        raise Refused("the hall is closed then")


def book(db, cfg, court, member, start, minutes):
    person = store.member(db, member) if member else None
    kind = person["kind"] if person else "guest"
    check_times(cfg, start, minutes)
    end = clock.end_of(start, minutes)
    if store.slot_taken(db, court, start, end):
        raise Refused("that slot is taken")
    return store.add_booking(db, court, member, kind, start, end, pricing.price(cfg, court, kind, start, minutes))


def cancel(db, cfg, number, now):
    row = store.booking(db, number)
    if not row or row["state"] != "booked":
        raise Refused("no such booking")
    fee = policy.late_fee(cfg, row, now)
    store.cancel_booking(db, number, fee)
    return fee


def move(db, cfg, number, start):
    row = store.booking(db, number)
    if not row or row["state"] != "booked":
        raise Refused("no such booking")
    minutes = int((clock.parse(row["end"]) - clock.parse(row["start"])).total_seconds() // 60)
    check_times(cfg, start, minutes)
    end = clock.end_of(start, minutes)
    if store.slot_taken(db, row["court"], start, end, ignore=number):
        raise Refused("that slot is taken")
    store.move_booking(db, number, start, end)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
